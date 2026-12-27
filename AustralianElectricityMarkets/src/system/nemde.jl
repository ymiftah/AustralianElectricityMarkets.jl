"""
    table_requirements(::NEMDEConfiguration) -> Vector{Symbol}

Returns the NEMWEB table symbols required to build a NEMDE system, extending
`table_requirements(RegionalNetworkConfiguration())` with dispatch prices, FCAS requirements,
generic constraints, interconnector losses, MNSP offers, and interconnector metered flows.

# Returns
A `Vector{Symbol}` of NEMWEB table names.
"""
function table_requirements(::NEMDEConfiguration)
    return [
        table_requirements(RegionalNetworkConfiguration())...,
        :DISPATCHPRICE,
        # Both generations of the dispatch FCAS requirement table: DISPATCH_FCAS_REQ covers up
        # to the 2025-05 archive month, DISPATCH_FCAS_REQ_CONSTRAINT from 2025-06 on. A cache
        # holding only one still builds - readers union whichever are present.
        :DISPATCH_FCAS_REQ,
        :DISPATCH_FCAS_REQ_CONSTRAINT,
        :DISPATCHCONSTRAINT,
        :GENCONDATA,
        :SPDCONNECTIONPOINTCONSTRAINT,
        :SPDREGIONCONSTRAINT,
        :SPDINTERCONNECTORCONSTRAINT,
        :LOSSMODEL, :LOSSFACTORMODEL, :MNSP_INTERCONNECTOR, :MNSP_DAYOFFER,
        :MNSP_BIDOFFERPERIOD, :DISPATCH_MNSPBIDTRK, :DISPATCHINTERCONNECTORRES,
    ]
end


"""
    nem_system(db, ::NEMDEConfiguration; date_range, intervention = 0,
        interval_flow_limits = false, time_series_in_memory = true, time_series_directory = nothing)

Builds a NEMDE `PowerSystems.System` over `date_range` populated with demand, energy and FCAS bids,
unit conditions, generic constraints, interconnector losses, MNSP offers, and derived NEMDE inputs.
Units registered during `date_range` are included for the full range with zero availability outside
their registration; missing required inputs throw an `ArgumentError`.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open `StepRange{DateTime}` of five-minute interval-ending stamps with at least
  two stamps; its dispatch intervals (`date_range[1:(end - 1)]`) must fall within one trading day
  and one financial year.
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).
- `interval_flow_limits`: when `true`, attaches published diagnostic interval flow limits; defaults
  to `false`.
- `time_series_in_memory`: store time series in memory when `true`.
- `time_series_directory`: optional directory for file-backed time series.

# Returns
A populated `PSY.System`.
"""
function nem_system(
        db, ::NEMDEConfiguration; date_range::StepRange{DateTime}, intervention::Integer = 0,
        interval_flow_limits::Bool = false, time_series_in_memory::Bool = true,
        time_series_directory::Union{Nothing, AbstractString} = nothing,
    )
    # 1. Validate the inputs
    _check_nemde_range(date_range)
    resolution = DISPATCH_INTERVAL

    # 2. Check the required tables are cached
    _check_required_tables_cached(db)

    # 3. Base network: every unit registered during the range
    storage = isnothing(time_series_directory) ? NamedTuple() : (; time_series_directory)
    sys, units = nem_network(db; date_range, time_series_in_memory, storage...)
    # A 1-interval system pads its SingleTimeSeries to two points for InfrastructureSystems; mark it.
    length(date_range) == 2 && (_system_ext(sys)[_NEMDE_SINGLE_INTERVAL_KEY] = true)

    # 4. Units, bids and services
    offers = read_offers(db, date_range)
    # One interval before date_range for initial fast-start state; slice for in-range coverage checks.
    conditions = read_unit_conditions(db, (first(date_range) - resolution):resolution:last(date_range); intervention)
    in_range_conditions = subset(conditions, :SETTLEMENTDATE => ByRow(>=(first(date_range))); view = true)
    demand = _nemde_energy_bids_with_coverage(
        sys, db, date_range, units, offers, in_range_conditions;
        intervention, resolution,
    )
    # Batch all fresh single-time-series writes in one SQLite/HDF5 transaction; keep
    # `_set_nemde_forecasts!` outside because `transform_single_time_series!` opens its own.
    PSY.begin_time_series_update(sys) do
        _set_market_bids!(sys, offers, date_range; resolution)
        _set_unit_conditions!(sys, conditions, date_range)
        fixed_loads = @chain offers begin
            subset(:BIDTYPE => ByRow(==(BidType.ENERGY)), :FIXEDLOAD => ByRow(x -> !ismissing(x) && x > 0))
            select(:INTERVAL_DATETIME, :DUID, :DIRECTION, :FIXEDLOAD)
        end
        _add_nem_constraints!(sys, db, date_range; intervention, fixed_loads)
        _, unmodelled = attach_interconnector_losses!(sys, db; as_of = first(date_range))
        isempty(unmodelled) || throw(
            ArgumentError(
                "interconnectors without a loss model would run lossless: $(join(sort!(collect(keys(unmodelled))), ", ")); " *
                    "check their LOSSMODEL breakpoints, then repopulate with populate(...; force_new = true)",
            ),
        )

        # 5. Time series
        set_demand!(sys, demand, date_range; resolution)
        attach_mnsp_offers!(sys, db, date_range; intervention)
        interval_flow_limits && attach_interconnector_flow_limits!(sys, db, date_range; intervention)

        # 6. Derive the NEMDE single time series
        _set_nemde_single_time_series!(sys)
    end
    _set_nemde_forecasts!(sys)
    _set_nemde_availability!(sys)
    _check_nemde_inputs(sys)
    return sys
end


# Checks that `date_range` steps by five minutes over at least two stamps, and that its dispatch intervals
# (the half-open range `date_range[1:(end - 1)]`) fall in one trading day, ending 04:00, and one financial year.
function _check_nemde_range(date_range::StepRange{DateTime})
    step(date_range) == DISPATCH_INTERVAL || throw(
        ArgumentError("NEMDEConfiguration: the date range must step by 5 minutes, got $date_range."),
    )
    length(date_range) >= 2 || throw(
        ArgumentError("NEMDEConfiguration: the date range needs at least two stamps, got $date_range."),
    )
    intervals = date_range[1:(end - 1)]
    trading_day(stamp) = Date(stamp - Hour(4) - DISPATCH_INTERVAL)
    trading_day(first(intervals)) == trading_day(last(intervals)) || throw(
        ArgumentError("NEMDEConfiguration: the dispatch intervals of $date_range span more than one trading day."),
    )
    _financial_year_start(first(intervals)) ==
        _financial_year_start(last(intervals)) || throw(
        ArgumentError("NEMDEConfiguration: the dispatch intervals of $date_range span more than one financial year."),
    )
    return
end


# Checks that every required table of `NEMDEConfiguration` has a cached partition, and that at least
# one of the two FCAS requirement tables does. Does not check the date range. AEMO publishes the MNSP offer
# tables only while an MNSP is in service, so `attach_mnsp_offers!` checks those.
function _check_required_tables_cached(db)
    fcas_requirements = (:DISPATCH_FCAS_REQ, :DISPATCH_FCAS_REQ_CONSTRAINT)
    mnsp_offers = (:MNSP_DAYOFFER, :MNSP_BIDOFFERPERIOD, :DISPATCH_MNSPBIDTRK)
    for table in table_requirements(NEMDEConfiguration())
        table in fcas_requirements && continue
        table in mnsp_offers && continue
        _require_cached(db, table)
    end
    any(table -> _table_is_cached(db, table), fcas_requirements) || throw(
        ArgumentError("NEMDEConfiguration needs DISPATCH_FCAS_REQ or DISPATCH_FCAS_REQ_CONSTRAINT cached."),
    )
    return
end


# The `DIRECTION`s `device` must offer energy on ([`energy_offer_sides`](@ref)), given the offered
# `(DUID, DIRECTION)` keys of `coverage`.
_required_bid_directions(device, coverage) = string.(energy_offer_sides(device))
# A wholesale demand response unit bids GEN only; every other scheduled load, including one with no
# period offer at all, is required on LOAD.
function _required_bid_directions(device::PSY.ControllableLoad, coverage)
    haskey(coverage, (get_name(device), "GEN")) && return ("GEN",)
    return string.(energy_offer_sides(device))
end


"""
    _nemde_energy_bids_with_coverage(sys, db, date_range, units, offers, dispatch; intervention = 0, resolution = DISPATCH_INTERVAL)

Reads regional demand over `date_range` and verifies that regional demand and energy offers cover
every required interval for `sys`. Throws an `ArgumentError` on missing demand or incomplete energy
offers.

# Arguments
- `sys`: the `PSY.System` whose scheduled and semi-scheduled units are checked.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps.
- `units`: unit table over `date_range` (from [`nem_network`](@ref)).
- `offers`: offer rows over `date_range` (from [`read_offers`](@ref)).
- `dispatch`: `DISPATCHLOAD` rows over `date_range`.
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).
- `resolution`: dispatch interval spacing; defaults to [`DISPATCH_INTERVAL`](@ref).

# Returns
The regional demand `DataFrame` over `date_range`.
"""
function _nemde_energy_bids_with_coverage(sys, db, date_range, units, offers, dispatch; intervention::Integer = 0, resolution = DISPATCH_INTERVAL)
    bids = subset(offers, :BIDTYPE => ByRow(==(BidType.ENERGY)); view = true)
    demand = Readers.read_demand_with_conditions(
        db, date_range; resolution, intervention, conditions = dispatch,
    )
    _check_nemde_energy_bid_coverage(sys, bids, dispatch, units, demand, date_range)
    return demand
end


function _check_nemde_energy_bid_coverage(sys, bids, dispatch, units, demand, date_range)
    demand_stamps = Set(zip(demand.REGIONID, demand.SETTLEMENTDATE))
    grid = _dispatch_grid(date_range)
    missing_demand = [(region, t) for region in sort!(unique(units.REGIONID)), t in grid if !((region, t) in demand_stamps)]
    isempty(missing_demand) || throw(
        ArgumentError(
            "missing regional demand inputs: $(join(string.(first(missing_demand, 5)), ", ")); " *
                "repopulate DISPATCHREGIONSUM with populate(...; force_new = true)",
        ),
    )
    required_names = Set(bids.DUID)
    availability, initial_mw = dispatch.AVAILABILITY, dispatch.INITIALMW
    for (i, duid) in enumerate(dispatch.DUID)
        available = !ismissing(availability[i]) && availability[i] > 0
        metered = !ismissing(initial_mw[i]) && !iszero(initial_mw[i])
        (available || metered) && push!(required_names, duid)
    end
    required = Dict{String, Tuple{Vararg{String}}}()
    registrations = Dict{String, NEMRegistration}()
    coverage = Dict{Tuple{String, String}, Set{DateTime}}()
    for (duid, direction, t) in zip(bids.DUID, bids.DIRECTION, bids.INTERVAL_DATETIME)
        push!(get!(coverage, (duid, direction), Set{DateTime}()), t)
    end
    for device in _bidding_devices(sys)
        name = get_name(device)
        name in required_names || continue
        registration = get_registration(device)
        is_non_scheduled(device) && continue
        required[name] = _required_bid_directions(device, coverage)
        registrations[name] = registration
    end
    for (duid, direction, maxavail, t) in zip(bids.DUID, bids.DIRECTION, bids.MAXAVAIL, bids.INTERVAL_DATETIME)
        direction in get(required, duid, ()) || continue
        maxavail isa Real && isfinite(maxavail) && maxavail >= 0 || throw(
            ArgumentError(
                "incomplete energy bid MAXAVAIL for $duid $direction at $t; " *
                    "repopulate BIDPEROFFER_D with populate(...; force_new = true)",
            ),
        )
    end
    for name in sort!(collect(keys(required))), direction in required[name]
        expected = filter(t -> _is_registered(registrations[name], t), grid)
        missing_intervals = setdiff(expected, get(coverage, (name, direction), Set{DateTime}()))
        isempty(missing_intervals) || throw(
            ArgumentError(
                "incomplete energy bid inputs for $name $direction: missing $(length(missing_intervals)) intervals, " *
                    "including $(first(missing_intervals)); repopulate BIDPEROFFER_D with populate(...; force_new = true)",
            ),
        )
    end
    return
end
