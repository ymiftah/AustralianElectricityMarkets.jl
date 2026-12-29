"""
    _offer_curves(present, prices, avail, load::Bool) -> Vector{PiecewiseStepData}

Builds one `PiecewiseStepData` per dispatch interval from equal-length tuples of price and
availability band vectors, reversing band order when `load` is `true`. Intervals with
`!present[k]` receive a zero-width curve using the first present row's prices.
"""
function _offer_curves(present, prices, avail, load::Bool)
    n = length(prices)
    length(avail) == n || throw(DimensionMismatch("$n price bands but $(length(avail)) availability bands"))
    order = load ? (n:-1:1) : (1:n)
    reference = findfirst(present)
    curves = Vector{PiecewiseStepData}(undef, length(present))
    shared, shared_row = Float64[], 0
    zero_bp = zeros(Float64, n + 1)
    shared_bp, shared_bp_row = zero_bp, 0
    for k in eachindex(present)
        row = present[k] ? k : reference
        if shared_row == 0 || !_same_prices(prices, row, shared_row)
            shared, shared_row = Float64[prices[i][row] for i in order], row
        end
        breakpoints = if !present[k]
            zero_bp
        elseif shared_bp_row != 0 && _same_prices(avail, k, shared_bp_row)
            shared_bp
        else
            bp = zeros(Float64, n + 1)
            for (j, i) in enumerate(order)
                bp[j + 1] = bp[j] + avail[i][k]
            end
            shared_bp, shared_bp_row = bp, k
            bp
        end
        curves[k] = PiecewiseStepData(breakpoints, shared)
    end
    return curves
end

# Whether rows `a` and `b` of the band `prices` columns hold the same prices.
function _same_prices(prices, a::Int, b::Int)
    for column in prices
        isequal(column[a], column[b]) || return false
    end
    return true
end


# Throws `ArgumentError` if `offers` repeats a stamp of a `(DUID, BIDTYPE, DIRECTION)` or has one outside `grid`.
function _check_stamps_on_grid(offers::AbstractDataFrame, grid)
    duplicate = findfirst(nonunique(offers, [:DUID, :BIDTYPE, :DIRECTION, :INTERVAL_DATETIME]))
    isnothing(duplicate) || throw(
        ArgumentError(
            "offers for $(offers.DUID[duplicate]) $(offers.BIDTYPE[duplicate]) $(offers.DIRECTION[duplicate]) " *
                "have a duplicate INTERVAL_DATETIME at $(offers.INTERVAL_DATETIME[duplicate])",
        ),
    )
    outside = findfirst(!in(Set(grid)), offers.INTERVAL_DATETIME)
    isnothing(outside) || throw(
        ArgumentError(
            "offers for $(offers.DUID[outside]) have INTERVAL_DATETIME outside the dispatch grid, e.g. $(offers.INTERVAL_DATETIME[outside])",
        ),
    )
    return
end

# Attaches `values` as the series `name` on `device`, or removes a stale series of that name when
# `values` is `nothing`. Returns the key of the series, or `nothing`.
function _bid_field!(sys::PSY.System, device::PSY.Component, name::AbstractString, values, timestamps, resolution)
    if isnothing(values)
        remove_single_series!(sys, device, name)
        return nothing
    end
    return replace_single_series!(sys, device, single_series(name, timestamps, values, resolution))
end


# `offers` with a `HAS_ROW` column, `true` on every row, sharing the columns of `offers`.
_with_has_row(offers::AbstractDataFrame) = insertcols(offers, :HAS_ROW => true; copycols = false)

# The rows of one bid (with `HAS_ROW`, in time order, every stamp on `grid` and none repeated) on `grid`: the
# rows themselves when the bid covers every stamp, else a join onto `grid` with `HAS_ROW` false and the offer
# columns missing at the stamps the bid has no row.
function _bid_on_grid(rows::AbstractDataFrame, grid)
    nrow(rows) == length(grid) && issorted(rows.INTERVAL_DATETIME) && return rows
    return @chain DataFrame(INTERVAL_DATETIME = grid) begin
        leftjoin(rows; on = :INTERVAL_DATETIME, order = :left)
        transform!(:HAS_ROW => ByRow(isequal(true)) => :HAS_ROW)
    end
end

# The offer curve of each row of `on_grid`, one bid on the dispatch grid (see [`_offer_curves`](@ref)).
function _curves_on_grid(on_grid::AbstractDataFrame, direction::BidDirection)
    prices = Tuple(on_grid[!, c] for c in PRICE_BAND_COLUMNS)
    avail = Tuple(on_grid[!, c] for c in BAND_AVAIL_COLUMNS)
    return _offer_curves(on_grid.HAS_ROW, prices, avail, direction == BidDirection.LOAD)
end

# Whether every row of `rows` holds NULL in `column`, or zero where `zero_is_null` (a fixed load of 0 is none).
function _all_null(rows, column::Symbol; zero_is_null::Bool = false)
    return all(rows[!, column]) do x
        ismissing(x) || (zero_is_null && iszero(x))
    end
end


"""
    _write_energy_bid!(sys, device, direction, on_grid, timestamps, resolution, offer_cost) -> NEMEnergyBid

Writes the energy bid series of `device` in `direction` from grid-aligned offer rows `on_grid` and
records the resulting [`NEMEnergyBid`](@ref) in `offer_cost`. Optional fields that are `missing` on
every present row are stored as `nothing` (`fixed_load` also when all zero); missing intervals are
zero-filled except `fixed_load`, which uses `NaN`. Throws an `ArgumentError` if any present
`MAXAVAIL` is missing or non-finite.
"""
function _write_energy_bid!(sys::PSY.System, device::PSY.Component, direction::BidDirection, on_grid, timestamps, resolution, offer_cost)
    name = get_name(device)
    rows = view(on_grid, on_grid.HAS_ROW, :)
    bad = findfirst(x -> ismissing(x) || !isfinite(x), rows.MAXAVAIL)
    isnothing(bad) || throw(
        ArgumentError(
            "set_market_bids!: $name has no finite MAXAVAIL at $(rows.INTERVAL_DATETIME[bad]); " *
                "repopulate BIDPEROFFER_D with populate(...; force_new = true)",
        ),
    )
    zero_filled(column::Symbol) = Float64.(coalesce.(on_grid[!, column], 0.0))
    field(f::Symbol) = bid_series_name(BidType.ENERGY, f, direction)
    series(f::Symbol, values) = _bid_field!(sys, device, field(f), values, timestamps, resolution)
    all_null(column::Symbol; zero_is_null::Bool = false) = _all_null(rows, column; zero_is_null)
    fast_start = if all_null(:T1) && all_null(:T2) && all_null(:T3) && all_null(:T4)
        nothing
    else
        collect(zip((zero_filled(c) for c in (:T1, :T2, :T3, :T4))...))
    end
    bid = NEMEnergyBid(;
        direction,
        offer_curves = series(:offer_curves, _curves_on_grid(on_grid, direction)),
        max_avail = series(:max_avail, zero_filled(:MAXAVAIL)),
        roc_up = series(:roc_up, zero_filled(:ROCUP)),
        roc_down = series(:roc_down, zero_filled(:ROCDOWN)),
        fixed_load = series(:fixed_load, all_null(:FIXEDLOAD; zero_is_null = true) ? nothing : Float64.(coalesce.(on_grid.FIXEDLOAD, NaN))),
        minimum_load = series(:minimum_load, all_null(:MINIMUMLOAD) ? nothing : zero_filled(:MINIMUMLOAD)),
        fast_start_profile = series(:fast_start_profile, fast_start),
    )
    _set_energy_bid!(offer_cost, bid)
    return bid
end


# The FCAS trapezium of one row, in MW, validated as [`FCASTrapezium`](@ref) is.
function _fcas_trapezium_points(row)
    points = FCASTrapeziumPoints(
        (
            _require_fcas_float(row, :ENABLEMENTMIN),
            _require_fcas_float(row, :LOWBREAKPOINT),
            _require_fcas_float(row, :HIGHBREAKPOINT),
            _require_fcas_float(row, :ENABLEMENTMAX),
        )
    )
    _validate_fcas_trapezium(
        FCASTrapezium(;
            enablement_min = points.enablement_min, low_breakpoint = points.low_breakpoint,
            high_breakpoint = points.high_breakpoint, enablement_max = points.enablement_max,
            max_avail = _require_fcas_float(row, :MAXAVAIL),
        ),
        () -> begin
            interval = hasproperty(row, :INTERVAL_DATETIME) ? " at $(row.INTERVAL_DATETIME)" : ""
            return "BIDPEROFFER_D DUID $(row.DUID) ($(row.DIRECTION))$interval"
        end,
    )
    return points
end


function _build_trapeziums(present, duids, directions, stamps, emins, lbps, hbps, emaxs, maxavails)
    n = length(present)
    out = Vector{NTuple{4, Float64}}(undef, n)
    for i in 1:n
        if !present[i]
            out[i] = (0.0, 0.0, 0.0, 0.0)
        else
            row = (
                DUID = duids[i], DIRECTION = directions[i], INTERVAL_DATETIME = stamps[i],
                ENABLEMENTMIN = emins[i], LOWBREAKPOINT = lbps[i], HIGHBREAKPOINT = hbps[i],
                ENABLEMENTMAX = emaxs[i], MAXAVAIL = maxavails[i],
            )
            out[i] = Tuple(_fcas_trapezium_points(row))
        end
    end
    return out
end

# The validated trapezium points of each row of `on_grid`, zero where there is no row. The first row with a
# missing or out-of-order trapezium throws the error of [`_fcas_trapezium_points`](@ref).
function _trapezium_on_grid(on_grid::AbstractDataFrame)
    return _build_trapeziums(
        on_grid.HAS_ROW, on_grid.DUID, on_grid.DIRECTION, on_grid.INTERVAL_DATETIME,
        on_grid.ENABLEMENTMIN, on_grid.LOWBREAKPOINT, on_grid.HIGHBREAKPOINT,
        on_grid.ENABLEMENTMAX, on_grid.MAXAVAIL,
    )
end


"""
    _write_fcas_bid!(sys, device, service, direction, on_grid, timestamps, resolution) -> NEMFCASBid

Writes the FCAS bid series of `device` for `service` in `direction` from grid-aligned offer rows
`on_grid` and records the resulting [`NEMFCASBid`](@ref) in `device`'s [`NEMOfferCost`](@ref).
Intervals without a row receive a zero-width curve, zero `MAXAVAIL`, and zero trapezium; throws an
`ArgumentError` on an invalid trapezium.
"""
function _write_fcas_bid!(sys::PSY.System, device::PSY.Component, service::BidType, direction::BidDirection, on_grid, timestamps, resolution)
    cost = nem_offer_cost(device)
    isnothing(cost) && throw(
        ArgumentError(
            "set_market_bids!: $(get_name(device)) has no NEM unit data; build it with nem_system",
        ),
    )
    field(f::Symbol) = bid_series_name(service, f, direction)
    series(f::Symbol, values) = _bid_field!(sys, device, field(f), values, timestamps, resolution)
    bid = NEMFCASBid(;
        service, direction,
        offer_curves = series(:offer_curves, _curves_on_grid(on_grid, direction)),
        max_avail = series(:max_avail, Float64.(coalesce.(on_grid.MAXAVAIL, 0.0))),
        trapezium = series(:trapezium, _trapezium_on_grid(on_grid)),
    )
    _set_fcas_bid!(cost, bid)
    return bid
end


"""
    _check_registered_bids(device, registration, direction, rows, grid)

Throws `ArgumentError` naming `device` and `direction` when the device is registered at a stamp of
`grid` (its `registration`, see [`NEMRegistration`](@ref)) and has no row in `rows`.
"""
function _check_registered_bids(device, registration, direction::BidDirection, rows, grid)
    name = get_name(device)
    stamps = Set(rows.INTERVAL_DATETIME)
    missing_stamps = [t for t in grid if _is_registered(registration, t) && !(t in stamps)]
    isempty(missing_stamps) || throw(
        ArgumentError(
            "set_market_bids!: $name $(string(direction)) has no energy offer at $(first(missing_stamps)) while registered; " *
                "repopulate BIDPEROFFER_D with populate(...; force_new = true)",
        ),
    )
    return
end


# Writes the energy bids of `device`, every direction present in `groups` (the rows of one unit by
# `(DUID, BIDTYPE, DIRECTION)`). Returns `false` and sets the device unavailable when a side of
# `energy_offer_sides(device)` has no rows.
function _bid_device_energy!(sys, device, groups, grid, resolution)
    name = get_name(device)
    required = _bid_direction.(energy_offer_sides(device))
    rows_of(direction::BidDirection) = get(groups, (name, BidType.ENERGY, string(direction)), nothing)
    on_grid_of(direction::BidDirection) = _bid_on_grid(rows_of(direction), grid)
    if any(d -> isnothing(rows_of(d)), required)
        set_available!(device, false)
        return false
    end
    unit = nem_unit_data(device)
    isnothing(unit) && throw(
        ArgumentError("set_market_bids!: $name has no NEM unit data; build it with nem_system"),
    )
    set_available!(device, true)
    registration = _require_unit_data(unit.registration, "registration", device)
    for direction in required
        _check_registered_bids(device, registration, direction, rows_of(direction), grid)
    end
    for direction in (BidDirection.GEN, BidDirection.LOAD)
        isnothing(rows_of(direction)) && continue
        _write_energy_bid!(sys, device, direction, on_grid_of(direction), grid, resolution, unit.offer)
    end
    return true
end


"""
    set_market_bids!(sys, db, date_range; markets = NEM_MARKETS, resolution = Minute(5)) -> NamedTuple

Attaches market bids over `date_range` to `sys` and updates unit availability: [`NEMOfferCost`](@ref)
energy and FCAS bids (plus [`add_fcas_services!`](@ref)) on systems with [`NEMUnitData`](@ref), or
loss-referred energy `MarketBidCost` curves on systems without [`NEMUnitData`](@ref). There, a battery
registered as separate generator and load units takes the offers and loss factor of its load unit on the
load side. Units missing a required energy direction are set unavailable, and repeat calls replace
existing bid series and bids for the same direction and service.

# Arguments
- `sys`: the `PowerSystems.System` (with or without [`NEMUnitData`](@ref)).
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `markets`: `BidType` values to read on NEMDE systems; defaults to [`NEM_MARKETS`](@ref).
- `resolution`: series spacing; defaults to five minutes.

# Returns
A `NamedTuple` `(; added, excluded)` with the FCAS services created and devices excluded by
[`add_fcas_services!`](@ref) (both empty on systems without [`NEMUnitData`](@ref)).
"""
function set_market_bids!(
        sys, db, date_range;
        markets = NEM_MARKETS, resolution::Dates.Period = Minute(5),
    )
    if !any(has_nem_unit_data, get_components(Device, sys))
        offers = read_offers(db, date_range; markets = (BidType.ENERGY,))
        factors = read_loss_factors(db, date_range)
        return _set_regional_market_bids!(sys, offers, factors, date_range; resolution)
    end
    return _set_market_bids!(sys, read_offers(db, date_range; markets), date_range; markets, resolution)
end


# The energy offer curve of each stamp of `on_grid` (one bid in `direction` on the dispatch grid), with its prices
# divided by `loss_factor` and its quantity capped at the stamp's `MAXAVAIL` (zero where there is no row).
function _referred_curves_on_grid(on_grid, direction::BidDirection, loss_factor::Float64)
    max_avail = Float64.(coalesce.(on_grid.MAXAVAIL, 0.0))
    return map(_curves_on_grid(on_grid, direction), max_avail) do curve, cap
        return PiecewiseStepData(min.(get_x_coords(curve), cap), get_y_coords(curve) ./ loss_factor)
    end
end


"""
    _set_regional_market_bids!(sys, offers, factors, date_range; resolution = DISPATCH_INTERVAL) -> NamedTuple

Attaches loss-referred energy `MarketBidCost` curves from `offers` and `factors` to bidding units in
a system without [`NEMUnitData`](@ref), marking units without a required direction unavailable.
Throws an `ArgumentError` if a bidding unit has no loss factor.

# Returns
`(; added = String[], excluded = Dict{String, Vector{String}}())`.
"""
function _set_regional_market_bids!(sys::PSY.System, offers::DataFrame, factors::DataFrame, date_range; resolution::Dates.Period = DISPATCH_INTERVAL)
    grid = _dispatch_grid(date_range, resolution)
    offers = @chain offers begin
        subset(:BIDTYPE => ByRow(==(BidType.ENERGY)))
        _aggregate_offers(resolution, date_range)
        _with_has_row
    end
    _check_stamps_on_grid(offers, grid)
    groups = groupby(offers, [:DUID, :DIRECTION])
    loss_factor = Dict(String(r.DUID) => (gen = Float64(r.GEN_LOSS_FACTOR), load = Float64(r.LOAD_LOSS_FACTOR)) for r in eachrow(factors))
    unbid = String[]
    for device in _bidding_devices(sys)
        is_non_scheduled_load(device) && continue
        name = get_name(device)
        required = _bid_direction.(energy_offer_sides(device))
        duids = [direction == BidDirection.LOAD ? get(get_ext(device), "load_duid", name) : name for direction in required]
        rows = [get(groups, (duid, string(direction)), nothing) for (duid, direction) in zip(duids, required)]
        if any(isnothing, rows)
            set_available!(device, false)
            push!(unbid, name)
            continue
        end
        for duid in duids
            haskey(loss_factor, duid) || throw(
                ArgumentError("set_market_bids!: $duid has no DUDETAILSUMMARY loss factor over $date_range"),
            )
        end
        set_available!(device, true)
        set_operation_cost!(
            device,
            MarketBidCost(; no_load_cost = 0.0, start_up = (hot = 0.0, warm = 0.0, cold = 0.0), shut_down = 0.0),
        )
        for (direction, direction_rows, duid) in zip(required, rows, duids)
            gen = direction == BidDirection.GEN
            curves = _referred_curves_on_grid(
                _bid_on_grid(direction_rows, grid), direction, gen ? loss_factor[duid].gen : loss_factor[duid].load,
            )
            prefix = gen ? "incremental" : "decremental"
            initial = gen ? zeros(length(grid)) : first.(get_y_coords.(curves))
            for series_name in ("$(prefix)_variable_cost", "$(prefix)_initial_input")
                remove_single_series!(sys, device, series_name)
            end
            cost_series = single_series("$(prefix)_variable_cost", grid, curves, resolution)
            initial_series = single_series("$(prefix)_initial_input", grid, initial, resolution)
            if gen
                set_incremental_variable_cost!(sys, device, cost_series, UnitSystem.NATURAL_UNITS)
                set_incremental_initial_input!(sys, device, initial_series)
            else
                set_decremental_variable_cost!(sys, device, cost_series, UnitSystem.NATURAL_UNITS)
                set_decremental_initial_input!(sys, device, initial_series)
            end
        end
    end
    isempty(unbid) || @warn "set_market_bids!: $(length(unbid)) unit(s) have no bid data for a required direction; setting to unavailable: $(join(unbid, ", "))"
    return (; added = String[], excluded = Dict{String, Vector{String}}())
end

# Stores the bids of `offers`, the [`read_offers`](@ref) rows of `date_range`, as [`set_market_bids!`](@ref)
# does.
function _set_market_bids!(sys, offers::DataFrame, date_range; markets = NEM_MARKETS, resolution::Dates.Period = DISPATCH_INTERVAL)
    grid = _dispatch_grid(date_range, resolution)
    devices = collect(Device, _bidding_devices(sys))
    device_by_name = Dict{String, Device}(get_name(d) => d for d in devices)
    offers = @chain offers begin
        _aggregate_offers(resolution, date_range)
        _with_has_row
        subset(:DUID => ByRow(d -> haskey(device_by_name, d)); view = true)
    end
    _check_stamps_on_grid(offers, grid)

    groups = groupby(offers, [:DUID, :BIDTYPE, :DIRECTION])
    energy_rows(name, direction) = get(groups, (name, BidType.ENERGY, string(direction)), nothing)

    fcas_types = filter(in(markets), FCAS_BID_TYPES)
    fcas_only = Set{String}()
    for (key, rows) in pairs(groups)
        service = key.BIDTYPE
        service in fcas_types || continue
        device = device_by_name[key.DUID]
        direction = BidDirection(key.DIRECTION)
        _write_fcas_bid!(sys, device, service, direction, _bid_on_grid(rows, grid), grid, resolution)
        # A non-scheduled one-sided unit offering FCAS on its energy side is available for FCAS only.
        sides = energy_offer_sides(device)
        if is_non_scheduled(device) && is_commissioned(device) && length(sides) == 1 &&
                direction == _bid_direction(only(sides))
            push!(fcas_only, get_name(device))
        end
    end
    for device in devices
        is_non_scheduled(device) && set_available!(device, get_name(device) in fcas_only)
    end
    # Services must exist before energy availability is set, so a unit unavailable for energy keeps them.
    added, excluded = add_fcas_services!(sys; bid_types = fcas_types)

    unbid = String[]
    gen_bid_loads = String[]
    for device in devices
        is_non_scheduled(device) && continue
        _bid_device_energy!(sys, device, groups, grid, resolution) && continue
        bids_gen = device isa ControllableLoad && !isnothing(energy_rows(get_name(device), BidDirection.GEN))
        push!(bids_gen ? gen_bid_loads : unbid, get_name(device))
    end

    # A non-scheduled unit has no energy bid; its energy availability is held at zero MW on the bid grid.
    for device in devices
        is_non_scheduled(device) && get_available(device) || continue
        side = _bid_direction(only(energy_offer_sides(device)))
        _bid_field!(sys, device, bid_series_name(BidType.ENERGY, :max_avail, side), zeros(length(grid)), grid, resolution)
    end

    isempty(gen_bid_loads) || @warn "set_market_bids!: $(length(gen_bid_loads)) scheduled load(s) bid GEN, not LOAD (wholesale demand response); setting to unavailable: $(join(gen_bid_loads, ", ")). Repopulate DUDETAILSUMMARY with populate(...; force_new = true) so DISPATCHSUBTYPE builds them as generators."
    isempty(unbid) || @warn "set_market_bids!: $(length(unbid)) unit(s) have no bid data for a required direction; setting to unavailable: $(join(unbid, ", "))"

    return (; added, excluded)
end
