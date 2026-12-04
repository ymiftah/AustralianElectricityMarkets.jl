# Shared toy `System` fixture: a two-unit `5_bus_hydro_ed_sys` under `NEMDispatch`, used by
# `nem_dispatch_toy.jl` and `fcas_market.jl`.

using HiGHS
using PowerSimulations
using PowerSystemCaseBuilder
import PowerSimulations as PSI
import PowerSystems as PSY

const PSB = PowerSystemCaseBuilder

const TOY_START = DateTime(2025, 1, 1)
const TOY_RESOLUTION = Minute(5)
const TOY_TOLERANCE = 1.0e-6

# The registration of a toy unit: open over every toy date, scheduled unless `schedule_type` says otherwise.
function _toy_registration(; schedule_type = ScheduleType.SCHEDULED, gen_loss_factor = 1.0, load_loss_factor = 1.0)
    return NEMRegistration(;
        schedule_type, gen_loss_factor, load_loss_factor,
        registered_from = DateTime(2000, 1, 1), registered_until = DateTime(2999, 12, 31),
    )
end

# Holds `values`, natural units, as the series of a toy unit's telemetry or observed-state `field`, and
# rebuilds the struct to hold its key; other fields keep their values or take the defaults.
function set_toy_unit_field!(sys, device, stamps, field::Symbol, values)
    observed = field in (:initial_mw, :dispatch_mode, :dispatch_mode_time)
    names = observed ? AustralianElectricityMarkets.NEM_OBSERVED_SERIES : AustralianElectricityMarkets.NEM_TELEMETRY_SERIES
    name = getproperty(names, field)
    AustralianElectricityMarkets.replace_single_series!(
        sys, device, AustralianElectricityMarkets.single_series(name, stamps[1], values, TOY_RESOLUTION),
    )
    fields = merge(
        observed ? _toy_observed_fields(device) : _toy_telemetry_fields(device),
        NamedTuple{(field,)}((_series_key(device, name),)),
    )
    if observed
        AustralianElectricityMarkets.set_observed_state!(device, AustralianElectricityMarkets.NEMObservedState(; fields...))
    else
        AustralianElectricityMarkets.set_telemetry!(device, AustralianElectricityMarkets.NEMTelemetry(; fields...))
    end
    return
end

# Removes a toy unit's UIGF series and its telemetry key.
function clear_toy_uigf!(sys, device)
    name = AustralianElectricityMarkets.NEM_TELEMETRY_SERIES.uigf
    PSY.has_time_series(device, PSY.DeterministicSingleTimeSeries, name) &&
        PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries, device, name)
    AustralianElectricityMarkets.remove_single_series!(sys, device, name)
    AustralianElectricityMarkets.set_telemetry!(device, AustralianElectricityMarkets.NEMTelemetry(; merge(_toy_telemetry_fields(device), (uigf = nothing,))...))
    return
end

function _toy_telemetry_fields(device)
    current = _toy_unit_field(device, :telemetry)
    isnothing(current) && return (
        agc_status = true, uigf = nothing, ramp_up_limit = NaN, ramp_down_limit = NaN,
        raise_reg_enablement = (NaN, NaN), lower_reg_enablement = (NaN, NaN),
        raise_reg_max_avail = NaN, lower_reg_max_avail = NaN,
    )
    return NamedTuple{fieldnames(AustralianElectricityMarkets.NEMTelemetry)}(Tuple(getfield(current, f) for f in fieldnames(AustralianElectricityMarkets.NEMTelemetry)))
end

# Turns a toy unit's NaN telemetry statics into NaN series: AEM key-backs every DISPATCHLOAD limit,
# and a NaN static cannot be written to the System JSON a simulation store holds.
function _key_toy_telemetry_limits!(sys, stamps, device)
    current = _toy_unit_field(device, :telemetry)
    isnothing(current) && return
    for field in (
            :ramp_up_limit, :ramp_down_limit, :raise_reg_max_avail, :lower_reg_max_avail,
            :raise_reg_enablement, :lower_reg_enablement,
        )
        value = getfield(current, field)
        value isa Union{Real, Tuple} || continue
        _has_nan(value) || continue
        values = value isa Tuple ? fill(value, length(stamps)) : fill(Float64(value), length(stamps))
        set_toy_unit_field!(sys, device, stamps, field, values)
    end
    return
end

_has_nan(value::Real) = isnan(value)
_has_nan(value::Tuple) = any(isnan, value)

function _toy_observed_fields(device)
    current = _toy_unit_field(device, :observed_state)
    isnothing(current) && return (initial_mw = 0.0, dispatch_mode = 0, dispatch_mode_time = 0.0)
    return (initial_mw = current.initial_mw, dispatch_mode = current.dispatch_mode, dispatch_mode_time = current.dispatch_mode_time)
end

# The two `5_bus_hydro_ed_sys` units the toy keeps; both sit on bus1.
const TOY_CHEAP = "Alta"
const TOY_EXPENSIVE = "Park City"
const TOY_BATTERY = "batt1"
const TOY_LOAD_SERVICE_ONLY = "sched_load"

# A unit's offer and dispatch limits, in MW, MW/min and $/MWh. `bands` is a vector of
# `(MW, price)` pairs in offer order. `roc_up`/`roc_down` are the bid `ROCUP`/`ROCDOWN`, MW/min,
# `NaN` (no bid ramp) by default.
function toy_unit(capacity, bands; initial, ramp_up, ramp_down = 100.0, availability = capacity, roc_up = NaN, roc_down = NaN)
    return (; capacity, bands, initial, ramp_up, ramp_down, availability, roc_up, roc_down)
end

# One value per stamp: a scalar repeats, a vector gives one value per stamp.
function _toy_values(x::Real, n)
    return fill(Float64(x), n)
end
function _toy_values(x::AbstractVector{<:Real}, n)
    length(x) == n || error("expected $n per-stamp values, got $(length(x))")
    return Float64.(x)
end
# Offer curves per stamp from `(MW, price)` bands: one band list for all stamps, or one list per stamp.
function _toy_offer(bands)
    return PSY.PiecewiseStepData([0.0; cumsum(first.(bands))], last.(bands))
end
function _toy_offers(bands, n)
    first(bands) isa Tuple && return fill(_toy_offer(bands), n)
    length(bands) == n || error("expected $n per-stamp band lists, got $(length(bands))")
    return [_toy_offer(b) for b in bands]
end

# A battery's one-band GEN/LOAD offers and dispatch limits, in MW, MW/min (net) and $/MWh.
# `initial` is `INITIALMW` (net MW, negative when charging). `gen_avail`/`load_avail` are the
# per-direction energy bid `MAXAVAIL`, defaulting to the offer band width. Fields except the
# capacities and prices take a scalar or one value per stamp.
function toy_battery(
        gen_capacity, gen_price, load_capacity, load_price;
        initial, ramp_up, ramp_down = 100.0, gen_avail = gen_capacity, load_avail = load_capacity,
        roc_up = NaN, roc_down = NaN,
    )
    return (;
        gen_capacity, gen_price, load_capacity, load_price, initial, ramp_up, ramp_down,
        gen_avail, load_avail, roc_up, roc_down,
    )
end

# A scheduled load's one-band decremental offer and dispatch limits, in MW, MW/min and $/MWh.
# `initial` is `INITIALMW` (consumed MW, positive); `availability` is the load-side `MAXAVAIL`.
function toy_load(capacity, price; initial, ramp_up, ramp_down = 100.0, availability = capacity, roc_up = NaN, roc_down = NaN)
    return (; capacity, price, initial, ramp_up, ramp_down, availability, roc_up, roc_down)
end

# The telemetry or observed state of a toy unit, `nothing` while unset.
function _toy_unit_field(device, field::Symbol)
    unit = AustralianElectricityMarkets.nem_unit_data(device)
    return isnothing(unit) ? nothing : getfield(unit, field)
end

# A `ThermalStandard` named `name` on the bus of `stock`, a `5_bus_hydro_ed_sys` thermal unit it replaces
# in `sys`. Limits are placeholders the caller sets in natural units once the unit is in `sys`.
function _toy_thermal(sys, stock, name)
    gen = ThermalStandard(;
        name, available = true, status = true, bus = PSY.get_bus(stock), active_power = 0.0,
        reactive_power = 0.0, rating = 1.0, active_power_limits = (min = 0.0, max = 1.0),
        reactive_power_limits = nothing, ramp_limits = nothing,
        operation_cost = ThermalGenerationCost(nothing), base_power = PSY.get_base_power(stock),
        time_limits = nothing, must_run = false, prime_mover_type = PSY.get_prime_mover_type(stock),
        fuel = PSY.get_fuel(stock),
    )
    PSY.remove_component!(sys, stock)
    PSY.add_component!(sys, gen)
    AustralianElectricityMarkets.attach_nem_unit_data!(sys, gen)
    return gen
end

# `5_bus_hydro_ed_sys` reduced to one area, the load on bus4 and the given `ThermalStandard`
# units, each carrying its bid stack and the four dispatch-limit series over two 5-minute
# intervals. `batteries` is a vector of `name => toy_battery(...)` pairs, each built as a
# `EnergyReservoirStorage` on bus1 with a generous static rating (never the binding limit),
# an incremental/decremental offer curve, and the ramp/initial/energy-availability series.
# `mutate!(sys, stamps)`, when given, runs just before the fixture's
# `transform_single_time_series!`, so it can attach raw two-timestamp series of its own.
# Unit fields except `capacity`, and `load_mw`, take a scalar or one value per stamp;
# `horizon` is the transform horizon and `start` the first of the two stamps. With `tie_break_scales` (default), the tie-break scales are attached after `mutate!`. `interchange` (a `toy_interchange`) keeps area 2 and joins it to
# area 1 through `TOY_INTERCHANGE`, whose loss demand coefficients are attached after `mutate!`.
function nem_toy_system(
        units, load_mw; batteries = Pair{String, Any}[], loads = Pair{String, Any}[], mutate! = nothing,
        horizon = 2 * TOY_RESOLUTION, interchange = nothing, tie_break_scales = true,
        start = TOY_START,
    )
    sys = PSB.build_system(PSISystems, "5_bus_hydro_ed_sys")
    PSY.clear_time_series!(sys)
    PSY.set_units_base_system!(sys, "NATURAL_UNITS")

    if isnothing(interchange)
        area = PSY.get_component(PSY.Area, sys, "1")
        foreach(bus -> PSY.set_area!(bus, area), PSY.get_components(PSY.ACBus, sys))
        PSY.remove_component!(sys, PSY.get_component(PSY.Area, sys, "2"))
    end
    for T in (PSY.ThermalStandard, PSY.HydroDispatch, PSY.HydroTurbine, PSY.PowerLoad)
        foreach(c -> PSY.set_available!(c, false), PSY.get_components(T, sys))
    end

    base_power = PSY.get_base_power(sys)
    stamps = [start, start + TOY_RESOLUTION]
    function add_series!(component, name, value; multiplier = nothing)
        PSY.add_time_series!(
            sys, component,
            PSY.SingleTimeSeries(;
                name,
                data = PSY.TimeSeries.TimeArray(stamps, _toy_values(value, length(stamps))),
                scaling_factor_multiplier = multiplier,
            ),
        )
        return
    end

    for (name, unit) in units
        gen = _toy_thermal(sys, PSY.get_component(PSY.ThermalStandard, sys, name), name)
        PSY.set_active_power_limits!(gen, (min = 0.0, max = unit.capacity))
        _toy_energy_bid!(
            sys, gen, AustralianElectricityMarkets.BidDirection.GEN, stamps,
            _toy_offers(unit.bands, length(stamps)), _toy_values(unit.availability, length(stamps));
            roc_up = unit.roc_up, roc_down = unit.roc_down,
        )
        add_series!(
            gen, "max_active_power", unit.availability ./ unit.capacity;
            multiplier = PSY.get_max_active_power,
        )
        set_toy_unit_field!(sys, gen, stamps, :initial_mw, _toy_values(unit.initial, length(stamps)))
        set_toy_unit_field!(sys, gen, stamps, :ramp_up_limit, _toy_values(unit.ramp_up, length(stamps)) .* 60)
        set_toy_unit_field!(sys, gen, stamps, :ramp_down_limit, _toy_values(unit.ramp_down, length(stamps)) .* 60)
        set_registration!(gen, _toy_registration())
    end

    load = PSY.get_component(PSY.PowerLoad, sys, "bus4")
    PSY.set_available!(load, true)
    peak = maximum(load_mw)
    PSY.set_max_active_power!(load, peak)
    PSY.set_active_power!(load, first(load_mw))
    add_series!(load, "max_active_power", peak > 0 ? load_mw ./ peak : 1.0; multiplier = PSY.get_max_active_power)

    bus1 = PSY.get_component(PSY.ACBus, sys, "bus1")
    for (name, bat) in batteries
        battery = EnergyReservoirStorage(;
            name = name, available = true, bus = bus1, prime_mover_type = PSY.PrimeMovers.BA,
            storage_technology_type = PSY.StorageTech.LIB, storage_capacity = 1.0,
            storage_level_limits = (min = 0.0, max = 1.0), initial_storage_capacity_level = 0.5,
            rating = 1.0, active_power = first(bat.initial) / base_power,
            input_active_power_limits = (min = 0.0, max = 1.0e4),
            output_active_power_limits = (min = 0.0, max = 1.0e4),
            efficiency = (in = 1.0, out = 1.0), reactive_power = 0.0,
            reactive_power_limits = (min = -1.0, max = 1.0), base_power = base_power,
        )
        PSY.add_component!(sys, battery)
        AustralianElectricityMarkets.attach_nem_unit_data!(sys, battery)

        PSY.set_available!(battery, true)
        gen_offer = PSY.PiecewiseStepData([0.0, bat.gen_capacity], [bat.gen_price])
        _toy_energy_bid!(
            sys, battery, AustralianElectricityMarkets.BidDirection.GEN, stamps,
            fill(gen_offer, length(stamps)), _toy_values(bat.gen_avail, length(stamps));
            roc_up = bat.roc_up, roc_down = bat.roc_down,
        )
        load_offer = PSY.PiecewiseStepData([0.0, bat.load_capacity], [bat.load_price])
        _toy_energy_bid!(
            sys, battery, AustralianElectricityMarkets.BidDirection.LOAD, stamps,
            fill(load_offer, length(stamps)), _toy_values(bat.load_avail, length(stamps));
            roc_up = bat.roc_up, roc_down = bat.roc_down,
        )

        set_toy_unit_field!(sys, battery, stamps, :initial_mw, _toy_values(bat.initial, length(stamps)))
        set_toy_unit_field!(sys, battery, stamps, :ramp_up_limit, _toy_values(bat.ramp_up, length(stamps)) .* 60)
        set_toy_unit_field!(sys, battery, stamps, :ramp_down_limit, _toy_values(bat.ramp_down, length(stamps)) .* 60)
    end

    # Scheduled loads (`InterruptiblePowerLoad`) on bus1, priced on their decremental offer only.
    for (name, ld) in loads
        scheduled = InterruptiblePowerLoad(;
            name = name, available = true, bus = bus1, active_power = ld.initial / base_power,
            reactive_power = 0.0, max_active_power = ld.capacity / base_power,
            max_reactive_power = 0.0, base_power = base_power,
            operation_cost = LoadCost(; variable = CostCurve(LinearCurve(0.0)), fixed = 0.0),
        )
        PSY.add_component!(sys, scheduled)
        AustralianElectricityMarkets.attach_nem_unit_data!(sys, scheduled)
        offer = PSY.PiecewiseStepData([0.0, ld.capacity], [ld.price])
        _toy_energy_bid!(
            sys, scheduled, AustralianElectricityMarkets.BidDirection.LOAD, stamps,
            fill(offer, length(stamps)), _toy_values(ld.availability, length(stamps));
            roc_up = ld.roc_up, roc_down = ld.roc_down,
        )
        add_series!(
            scheduled, "max_active_power", ld.availability / ld.capacity;
            multiplier = PSY.get_max_active_power,
        )
        set_toy_unit_field!(sys, scheduled, stamps, :initial_mw, _toy_values(ld.initial, length(stamps)))
        set_toy_unit_field!(sys, scheduled, stamps, :ramp_up_limit, _toy_values(ld.ramp_up, length(stamps)) .* 60)
        set_toy_unit_field!(sys, scheduled, stamps, :ramp_down_limit, _toy_values(ld.ramp_down, length(stamps)) .* 60)
        set_registration!(scheduled, _toy_registration())
    end

    isnothing(interchange) || add_toy_interchange!(sys, stamps, interchange)
    isnothing(mutate!) || mutate!(sys, stamps)
    for T in (ThermalStandard, HydroDispatch, RenewableDispatch, EnergyReservoirStorage, InterruptiblePowerLoad)
        foreach(device -> _key_toy_telemetry_limits!(sys, stamps, device), filter(AustralianElectricityMarkets.has_nem_unit_data, collect(PSY.get_components(T, sys))))
    end
    _extend_toy_series!(sys)
    # The NEMDE inputs first: the dispatch parameters and FCAS offers read the series they write.
    AustralianElectricityMarkets._set_nemde_inputs!(sys)
    tie_break_scales || _strip_toy_tie_breaks!(sys)

    # One window per `horizon`.
    PSY.transform_single_time_series!(sys, horizon, TOY_RESOLUTION)
    return sys
end

# Repeats the last point of every raw series one step on: `nem_system` series carry one point beyond the
# last simulated step, so the dispatch intervals of the toy equal its steps.
function _extend_toy_series!(sys::PSY.System)
    for component in PSY.get_components(PSY.Component, sys), key in collect(PSY.get_time_series_keys(component))
        key isa PSY.IS.StaticTimeSeriesKey || continue
        name = PSY.IS.get_name(key)
        ts = PSY.get_time_series(PSY.SingleTimeSeries, component, name)
        data = PSY.get_data(ts)
        stamps = collect(PSY.TimeSeries.timestamp(data))
        values = collect(PSY.TimeSeries.values(data))
        extended = PSY.SingleTimeSeries(;
            name, resolution = PSY.get_resolution(ts),
            data = PSY.TimeSeries.TimeArray([stamps; stamps[end] + TOY_RESOLUTION], [values; values[end:end]]),
            scaling_factor_multiplier = PSY.IS.get_scaling_factor_multiplier(ts),
        )
        AustralianElectricityMarkets.replace_single_series!(sys, component, extended)
    end
    return sys
end

# Removes the tie-break scales and the EnergyTieBreak service that the NEMDE input stage wrote, for a fixture
# built without tie-break scales.
function _strip_toy_tie_breaks!(sys::PSY.System)
    for device in PSY.get_components(PSY.StaticInjection, sys), key in collect(PSY.get_time_series_keys(device))
        name = PSY.IS.get_name(key)
        startswith(name, "tie_break_scale_") || continue
        PSY.has_time_series(device, PSY.DeterministicSingleTimeSeries, name) &&
            PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries, device, name)
        AustralianElectricityMarkets.remove_single_series!(sys, device, name)
    end
    service = PSY.get_component(EnergyTieBreak, sys, TIE_BREAK_SERVICE_NAME)
    isnothing(service) || PSY.remove_component!(sys, service)
    return sys
end

# `interchange` for `nem_toy_system`: area 2 (bus2, bus3) keeps its own load `load_mw` on bus3 and is
# joined to area 1 by `TOY_INTERCHANGE` (1000 MW each way) with a loss model of `breakpoints` (MW),
# zero loss constant, `loss_flow_coefficient` (1/MW), `demand_coefficient` (1/MW) on area 2's
# demand and from-area loss `share`. `mnsp`, when given, is `(forward, reverse)`, each
# `(max_avail_mw, [(band_mw, price), ...])` for all stamps or one such tuple per stamp, with unit
# link loss factors.
function toy_interchange(;
        load_mw, demand_coefficient = 0.0, share = 1.0, breakpoints = [-1000.0, 0.0, 1000.0],
        loss_flow_coefficient = 0.0, loss_constant = 1.0, mnsp = nothing,
        mnsp_tlfs = ((1.0, 1.0), (1.0, 1.0)),
    )
    return (; load_mw, demand_coefficient, share, breakpoints, loss_flow_coefficient, loss_constant, mnsp, mnsp_tlfs)
end
const TOY_INTERCHANGE = "IC1"
function add_toy_interchange!(sys, stamps, ic)
    base_power = PSY.get_base_power(sys)
    load = PSY.get_component(PSY.PowerLoad, sys, "bus3")
    PSY.set_available!(load, true)
    peak = maximum(ic.load_mw)
    PSY.set_max_active_power!(load, peak)
    PSY.set_active_power!(load, first(ic.load_mw))
    PSY.add_time_series!(
        sys, load,
        PSY.SingleTimeSeries(;
            name = "max_active_power", data = PSY.TimeSeries.TimeArray(stamps, _toy_values(ic.load_mw ./ peak, length(stamps))),
            scaling_factor_multiplier = PSY.get_max_active_power,
        ),
    )
    # Each area's loss demand is its load, as `set_demand!` attaches it.
    for name in ("bus3", "bus4")
        demand = PSY.get_time_series(PSY.SingleTimeSeries, PSY.get_component(PSY.PowerLoad, sys, name), "max_active_power")
        PSY.add_time_series!(
            sys, PSY.get_component(PSY.PowerLoad, sys, name),
            PSY.SingleTimeSeries(; name = "loss_demand", data = PSY.get_data(demand), scaling_factor_multiplier = PSY.get_max_active_power),
        )
    end
    area1, area2 = PSY.get_component(PSY.Area, sys, "1"), PSY.get_component(PSY.Area, sys, "2")
    interchange = PSY.AreaInterchange(;
        name = TOY_INTERCHANGE, available = true, active_power_flow = 0.0, from_area = area1, to_area = area2,
        flow_limits = (from_to = 1000.0, to_from = 1000.0),
    )
    PSY.add_component!(sys, interchange)
    PSY.add_supplemental_attribute!(
        sys, interchange,
        InterconnectorLossModel(;
            interconnector = TOY_INTERCHANGE, from_region = "1", to_region = "2", from_region_loss_share = ic.share,
            loss_constant = ic.loss_constant, loss_flow_coefficient = ic.loss_flow_coefficient * base_power,
            demand_coefficients = Dict("2" => ic.demand_coefficient * base_power), breakpoints = ic.breakpoints ./ base_power,
        ),
    )
    isnothing(ic.mnsp) && return
    observed = _toy_series_key(sys, interchange, AustralianElectricityMarkets.NEM_MNSP_SERIES.initial_flow, zeros(length(stamps)))
    PSY.add_supplemental_attribute!(sys, interchange, AustralianElectricityMarkets.NEMMNSPObservedState(; initial_flow = observed))
    for (dir, offer, tlfs) in zip(("forward", "reverse"), ic.mnsp, ic.mnsp_tlfs)
        per_stamp = first(offer) isa Tuple ? collect(offer) : fill(offer, length(stamps))
        curves = [_toy_offer(bands) for (_, bands) in per_stamp]
        avail = [Float64(max_avail) for (max_avail, _) in per_stamp]
        direction = dir == "forward" ? AustralianElectricityMarkets.MNSPDirection.FORWARD : AustralianElectricityMarkets.MNSPDirection.REVERSE
        PSY.add_supplemental_attribute!(
            sys, interchange,
            AustralianElectricityMarkets.NEMMNSPLink(;
                direction, link_id = "TOY_$dir", from_region_tlf = tlfs[1], to_region_tlf = tlfs[2],
                lhs_factor = 1.0, max_capacity = 1000.0,
            ),
        )
        PSY.add_supplemental_attribute!(
            sys, interchange,
            AustralianElectricityMarkets.NEMMNSPBid(;
                direction,
                offer_curves = _toy_series_key(sys, interchange, getproperty(AustralianElectricityMarkets.NEM_MNSP_SERIES, Symbol(dir, "_offer")), curves),
                band_prices = AustralianElectricityMarkets._day_band_prices(curves, "TOY $dir"),
                max_avail = _toy_series_key(sys, interchange, getproperty(AustralianElectricityMarkets.NEM_MNSP_SERIES, Symbol(dir, "_max_avail")), avail),
                ramp_up = _toy_series_key(sys, interchange, getproperty(AustralianElectricityMarkets.NEM_MNSP_SERIES, Symbol(dir, "_ramp_rate")), fill(1000.0, length(stamps))),
                fixed_load = _toy_series_key(sys, interchange, getproperty(AustralianElectricityMarkets.NEM_MNSP_SERIES, Symbol(dir, "_fixed_load")), fill(NaN, length(stamps))),
            ),
        )
    end
    return
end

# Adds `values` as the `SingleTimeSeries` `name` on `component` and returns its key.
function _toy_series_key(sys, component, name::AbstractString, values)
    PSY.add_time_series!(sys, component, AustralianElectricityMarkets.single_series(name, TOY_START, values, TOY_RESOLUTION))
    return _series_key(component, name)
end

# A single ENERGY `UnitTerm` `GenericConstraint` `name` of `sense` on `duid`'s ENERGY output at
# `rhs_mw`, with its right-hand side and invoked mask as typed series on `stamps`, in the form
# `_add_nem_constraints!` would produce. `rhs_mw` and `invoked` take a scalar or one value per stamp.
function add_toy_generic_constraint!(
        sys, stamps, duid, rhs_mw; invoked = 1.0, sense = ConstraintSense.LE, name = "N_TOY_LIMIT",
    )
    duids = duid isa AbstractString ? [duid] : collect(duid)
    gc = GenericConstraint(;
        name = name,
        sense = sense,
        rhs = first(_toy_values(rhs_mw, length(stamps))),
        terms = ConstraintTerm[UnitTerm(d, BidType.ENERGY, 1.0) for d in duids],
    )
    PSY.add_service!(sys, gc, [PSY.get_component(ThermalStandard, sys, d) for d in duids])
    add_toy_constraint_series!(sys, gc, stamps, rhs_mw, invoked)
    return
end

# Area 1 has one cheap 300 MW unit and area 2 imports its `area2_mw` load over `TOY_INTERCHANGE`, whose loss
# curve has constant 1.05 and flow coefficient `loss_flow_coefficient` per MW on `breakpoints`, with demand
# coefficient 1e-3 on area 2 and from-area loss share `share`. Over [0, 1000] MW the chord slope is
# (1.05 - 1 + K) + 500 x 1e-4 = 0.1 + K, with K = 1e-3 x area 2 load.
function loss_sentinel_system(;
        area2_mw = [50.0, 100.0], share = 1.0, loss_flow_coefficient = 1.0e-4, breakpoints = [-1000.0, 0.0, 1000.0],
    )
    units = [TOY_CHEAP => toy_unit(300.0, [(300.0, 20.0)]; initial = 100.0, ramp_up = 200.0)]
    return nem_toy_system(
        units, 50.0; horizon = TOY_RESOLUTION,
        interchange = toy_interchange(;
            load_mw = area2_mw, demand_coefficient = 1.0e-3, share, loss_constant = 1.05,
            loss_flow_coefficient, breakpoints,
        ),
    )
end

# One-interval `PSI.DecisionModel` over `sys` for `template`, on the toy horizon and without solver attributes.
function toy_model(sys; template)
    return PSI.DecisionModel(
        template, sys; check_numerical_bounds = false, optimizer = HiGHS.Optimizer, horizon = TOY_RESOLUTION,
        resolution = TOY_RESOLUTION, interval = TOY_RESOLUTION, initial_time = TOY_START,
    )
end

# Builds `model` and returns its status with the text of the build log, which records any error.
function _toy_build_log(model)
    dir = mktempdir()
    status = PSI.build!(model; output_dir = dir)
    return status, join((read(joinpath(dir, f), String) for f in readdir(dir)), "\n")
end

# Solves one 5-minute interval under `NEMDispatch`. Returns dispatch and per-band offers in
# MW, the area price in $/MWh, the objective in $, and each `GenericConstraint`'s shadow price in
# $/MWh, keyed by name (empty if `sys` carries none). Any `GenericConstraint` in `sys` is registered
# under `LinearFactorLimit`.
function solve_toy(
        sys;
        generic_slacks = false,
        optimizer = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false),
    )
    network = _area_balance_network_model(; duals = [PSI.CopperPlateBalanceConstraint])
    template = PSI.ProblemTemplate(network)
    set_nem_dispatch_models!(template, sys)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    if !isempty(PSY.get_components(GenericConstraint, sys))
        PSI.set_service_model!(
            template,
            PSI.ServiceModel(GenericConstraint, LinearFactorLimit; duals = [NEMConstraintLimit], use_slacks = generic_slacks),
        )
    end
    model = PSI.DecisionModel(
        template, sys; check_numerical_bounds = false,
        optimizer = optimizer,
        horizon = TOY_RESOLUTION,
        resolution = TOY_RESOLUTION,
        interval = TOY_RESOLUTION,
        initial_time = TOY_START,
        name = "nem_toy",
        store_variable_names = true,
    )
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(model; export_optimization_problem = false) == PSI.RunStatus.SUCCESSFULLY_FINALIZED

    base_power = PSY.get_base_power(sys)
    results = PSI.OptimizationProblemResults(model)
    dispatch = read_variable(results, "ActivePowerVariable__ThermalStandard")
    dual = only(read_dual(results, "CopperPlateBalanceConstraint__Area").value)
    container = PSI.get_optimization_container(model)
    offers = PSI.get_variable(container, EnergyOfferBandVariable(), ThermalStandard, "gen")
    dispatch_mw = Dict(row.name => row.value for row in eachrow(dispatch))
    battery_out_mw = Dict{String, Float64}()
    battery_in_mw = Dict{String, Float64}()
    if !isempty(PSY.get_components(EnergyReservoirStorage, sys))
        for row in eachrow(read_variable(results, "ActivePowerOutVariable__EnergyReservoirStorage"))
            battery_out_mw[row.name] = row.value
            dispatch_mw[row.name] = get(dispatch_mw, row.name, 0.0) + row.value
        end
        for row in eachrow(read_variable(results, "ActivePowerInVariable__EnergyReservoirStorage"))
            battery_in_mw[row.name] = row.value
            dispatch_mw[row.name] = get(dispatch_mw, row.name, 0.0) - row.value
        end
    end
    has_units = !isempty(PSY.get_components(ThermalStandard, sys))
    ramp_slack_mw = (;
        up = has_units ? sum(read_variable(results, "NEMUnitSlack__ThermalStandard__unit_ramp|up").value) : 0.0,
        down = has_units ? sum(read_variable(results, "NEMUnitSlack__ThermalStandard__unit_ramp|down").value) : 0.0,
    )
    load_mw = Dict{String, Float64}()
    if !isempty(PSY.get_components(InterruptiblePowerLoad, sys))
        for row in eachrow(read_variable(results, "ActivePowerVariable__InterruptiblePowerLoad"))
            load_mw[row.name] = row.value
        end
    end
    has_batteries = !isempty(PSY.get_components(EnergyReservoirStorage, sys))
    storage_ramp_slack_mw = (;
        up = has_batteries ? sum(read_variable(results, "NEMUnitSlack__EnergyReservoirStorage__unit_ramp|up").value) : 0.0,
        down = has_batteries ? sum(read_variable(results, "NEMUnitSlack__EnergyReservoirStorage__unit_ramp|down").value) : 0.0,
    )
    nem_keys = [
        k for k in PSI.get_constraint_keys(container)
            if PSI.IS.Optimization.get_entry_type(k) === NEMConstraintLimit
    ]
    return (;
        dispatch_mw = dispatch_mw,
        battery_out_mw = battery_out_mw,
        battery_in_mw = battery_in_mw,
        ramp_slack_mw = ramp_slack_mw,
        load_mw = load_mw,
        results = results,
        container = container,
        storage_ramp_slack_mw = storage_ramp_slack_mw,
        band_mw = Dict(
            (name, parse(Int, label)) => PSI.JuMP.value(offers[name, label, t]) * base_power
                for name in axes(offers, 1), label in axes(offers, 2), t in axes(offers, 3)
        ),
        price = dual / (base_power * interval_hours(DISPATCH_INTERVAL)),
        objective = PSI.JuMP.objective_value(PSI.get_jump_model(container)),
        constraint_price = Dict(
            r.name => r.value / (base_power * interval_hours(DISPATCH_INTERVAL))
                for k in nem_keys for r in eachrow(read_dual(results, k))
        ),
    )
end

# --- FCAS on the toy system: one `(MW, ...)` value or band list per stamp. ---

# Records `device`'s FCAS bid for `bid_type` from `trapeziums`, one `(EnablementMin, LowBreakpoint,
# HighBreakpoint, EnablementMax, MaxAvail)` per stamp in MW, and `bands`, one `(MW, price)` list per
# stamp, as the bid's series, which the formulation reads once the FCASService exists.
function add_toy_fcas_offer!(
        sys, device, stamps, bid_type, trapeziums, bands;
        decremental = false,
        direction = decremental ? AustralianElectricityMarkets.BidDirection.LOAD : AustralianElectricityMarkets.BidDirection.GEN,
    )
    AEM = AustralianElectricityMarkets
    field(f::Symbol) = AEM.bid_series_name(bid_type, f, direction)
    curves = [PSY.PiecewiseStepData([0.0; cumsum(first.(bs))], last.(bs)) for bs in bands]
    points = [(Float64(a), Float64(b), Float64(c), Float64(d)) for (a, b, c, d, _) in trapeziums]
    max_avail = [Float64(e) for (_, _, _, _, e) in trapeziums]
    AEM.replace_single_series!(sys, device, AEM.single_series(field(:offer_curves), stamps[1], curves, TOY_RESOLUTION))
    AEM.replace_single_series!(sys, device, AEM.single_series(field(:max_avail), stamps[1], max_avail, TOY_RESOLUTION))
    AEM.replace_single_series!(sys, device, AEM.single_series(field(:trapezium), stamps[1], points, TOY_RESOLUTION))
    bid = AEM.NEMFCASBid(;
        service = bid_type, direction, offer_curves = _series_key(device, field(:offer_curves)),
        max_avail = _series_key(device, field(:max_avail)), trapezium = _series_key(device, field(:trapezium)),
    )
    prices = AEM._day_band_prices(curves, PSY.get_name(device))
    AEM._set_fcas_bid!(AEM.nem_offer_cost(device), AEM._with_band_prices(bid, prices))
    return
end

# Records an energy bid of `device` on `direction`, with `curves` (one per stamp, as offered) and
# `max_avail` (MW per stamp), `roc_up`/`roc_down` (MW/min per stamp, `NaN` for no bid ramp) and unit
# loss factors of 1. `fixed_load`, when given, is the `FIXEDLOAD`, MW per stamp; `fast_start_profile` and
# `minimum_load`, when given, are a `FastStartProfile` and a `MINIMUMLOAD` in MW held as static bid values.
function _toy_energy_bid!(
        sys, device, direction, stamps, curves, max_avail;
        roc_up = NaN, roc_down = NaN, fixed_load = nothing, fast_start_profile = nothing, minimum_load = nothing,
    )
    AEM = AustralianElectricityMarkets
    field(f::Symbol) = AEM.bid_series_name(BidType.ENERGY, f, direction)
    n = length(stamps)
    for (name, values) in (
            (field(:offer_curves), curves), (field(:max_avail), max_avail),
            (field(:roc_up), _toy_values(roc_up, n)), (field(:roc_down), _toy_values(roc_down, n)),
        )
        replace_single_series_with!(sys, device, name, values, stamps)
    end
    fixed_load_key = if isnothing(fixed_load)
        nothing
    else
        replace_single_series_with!(sys, device, field(:fixed_load), _toy_values(fixed_load, n), stamps)
        _series_key(device, field(:fixed_load))
    end
    bid = AEM.NEMEnergyBid(;
        direction, offer_curves = _series_key(device, field(:offer_curves)),
        max_avail = _series_key(device, field(:max_avail)),
        roc_up = _series_key(device, field(:roc_up)), roc_down = _series_key(device, field(:roc_down)),
        fixed_load = fixed_load_key, fast_start_profile, minimum_load,
    )
    AEM._set_energy_bid!(AEM.nem_offer_cost(device), bid)
    current = AEM.has_registration(device) ? AEM.get_registration(device).schedule_type : ScheduleType.SCHEDULED
    set_registration!(device, _toy_registration(; schedule_type = current))
    return
end

# Sets `band_prices` of each energy bid of `device` from its `energy_offer` series over every stamp, as the
# NEMDE input stage does for a built system.
function _toy_set_band_prices!(device)
    AEM = AustralianElectricityMarkets
    cost = AEM.nem_offer_cost(device)
    for bid in copy(AEM.get_energy_bids(cost))
        view = AEM._energy_offer_view(device, AEM._energy_offer_side(bid.direction))
        isnothing(view) && continue
        prices = AEM._day_band_prices(view.curves, PSY.get_name(device))
        AEM._set_energy_bid!(cost, AEM._with_band_prices(bid, prices))
    end
    return
end

# Replaces the `SingleTimeSeries` `name` on `device` with `values` per stamp.
function replace_single_series_with!(sys, device, name, values, stamps)
    AustralianElectricityMarkets.replace_single_series!(
        sys, device, AustralianElectricityMarkets.single_series(name, stamps[1], values, TOY_RESOLUTION),
    )
    return
end

# Attaches `gc`'s right-hand side (`rhs_mw`, MW) and invoked mask as its typed series, named by
# `NEM_CONSTRAINT_SERIES`, and points `gc.rhs` and `gc.invoked` at them.
function add_toy_constraint_series!(sys, gc, stamps, rhs_mw, invoked)
    n = length(stamps)
    PSY.add_time_series!(
        sys, gc,
        PSY.SingleTimeSeries(; name = AustralianElectricityMarkets.NEM_CONSTRAINT_SERIES.rhs, data = PSY.TimeSeries.TimeArray(stamps, _toy_values(rhs_mw, n))),
    )
    PSY.add_time_series!(
        sys, gc,
        PSY.SingleTimeSeries(; name = AustralianElectricityMarkets.NEM_CONSTRAINT_SERIES.invoked, data = PSY.TimeSeries.TimeArray(stamps, _toy_values(invoked, n))),
    )
    gc.rhs = _series_key(gc, AustralianElectricityMarkets.NEM_CONSTRAINT_SERIES.rhs)
    gc.invoked = _series_key(gc, AustralianElectricityMarkets.NEM_CONSTRAINT_SERIES.invoked)
    return
end

function add_toy_series!(sys, component, stamps, name, values; scale = 1 / PSY.get_base_power(sys))
    PSY.add_time_series!(sys, component, PSY.SingleTimeSeries(; name, data = PSY.TimeSeries.TimeArray(stamps, Float64.(values) .* scale)))
    return
end
# An `FCASService` `"1_<BIDTYPE>"` over `duids` and its GE requirement `name` of `rhs_mw` per stamp.
function add_toy_fcas_market!(sys, stamps, bid_type, duids, name, rhs_mw)
    devices = [PSY.get_component(PSY.Device, sys, d) for d in duids]
    PSY.add_service!(sys, FCASService(; name = "1_$(string(bid_type))", region = "1", bid_type), devices)
    gc = GenericConstraint(;
        name, sense = ConstraintSense.GE, rhs = rhs_mw[1],
        terms = ConstraintTerm[UnitTerm(d, bid_type, 1.0) for d in duids], fcas_requirements = [FCASRequirement("1", bid_type)],
    )
    PSY.add_service!(sys, gc, devices)
    add_toy_constraint_series!(sys, gc, stamps, rhs_mw, [1.0, 1.0])
    return
end
# Alta and Park City offer RAISE6SEC, Alta also RAISEREG and LOWERREG, `TOY_BATTERY` RAISEREG on both
# sides and RAISE6SEC, the scheduled load "pump" LOWER6SEC; each market has a requirement.
function fcas_toy_system(;
        alta_reg_avail = [15.0, 8.0], alta_agc = [1, 1], park_initial = [40.0, 40.0],
        batt_initial = [5.0, 5.0], batt_ramp = [240.0, 240.0], reg_req = [20.0, 20.0], r6_req = [30.0, 30.0],
        alta_ramp = [240.0, 240.0], agc_emax = [90.0, 90.0], horizon = TOY_RESOLUTION,
        park_trap = (5.0, 10.0, 90.0, 100.0, 25.0), alta_fast_start = nothing, alta_mode = nothing, extra! = nothing,
    )
    units = [
        TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 50.0, ramp_up = 100.0, ramp_down = 100.0),
        TOY_EXPENSIVE => toy_unit(100.0, [(100.0, 80.0)]; initial = park_initial, ramp_up = 100.0, ramp_down = 100.0),
    ]
    batteries = [TOY_BATTERY => toy_battery(50.0, 30.0, 50.0, 0.0; initial = batt_initial, ramp_up = 100.0)]
    loads = ["pump" => toy_load(40.0, 300.0; initial = 20.0, ramp_up = 100.0)]
    return nem_toy_system(
        units, [60.0, 80.0]; batteries, loads, horizon, mutate! = (sys, stamps) -> begin
            alta = PSY.get_component(ThermalStandard, sys, TOY_CHEAP)
            park = PSY.get_component(ThermalStandard, sys, TOY_EXPENSIVE)
            bat = PSY.get_component(EnergyReservoirStorage, sys, TOY_BATTERY)
            pump = PSY.get_component(InterruptiblePowerLoad, sys, "pump")
            # Alta's energy bid carries `alta_fast_start`, when given, and its observed dispatch mode is `alta_mode`.
            isnothing(alta_fast_start) || _toy_energy_bid!(
                sys, alta, AustralianElectricityMarkets.BidDirection.GEN, stamps,
                _toy_offers([(100.0, 20.0)], 2), _toy_values(100.0, 2); fast_start_profile = alta_fast_start,
            )
            isnothing(alta_mode) || set_toy_unit_field!(sys, alta, stamps, :dispatch_mode, _toy_values(alta_mode, 2))
            add_toy_fcas_offer!(sys, alta, stamps, BidType.RAISEREG, [(10.0, 20.0, 80.0, 95.0, a) for a in alta_reg_avail], fill([(10.0, 5.0), (10.0, 12.0)], 2))
            add_toy_fcas_offer!(sys, alta, stamps, BidType.LOWERREG, fill((10.0, 20.0, 80.0, 95.0, 10.0), 2), fill([(10.0, 6.0)], 2))
            add_toy_fcas_offer!(sys, alta, stamps, BidType.RAISE6SEC, fill((5.0, 10.0, 70.0, 100.0, 20.0), 2), fill([(20.0, 3.0)], 2))
            add_toy_fcas_offer!(sys, park, stamps, BidType.RAISE6SEC, fill(park_trap, 2), fill([(15.0, 1.0), (10.0, 9.0)], 2))
            add_toy_fcas_offer!(sys, bat, stamps, BidType.RAISEREG, fill((0.0, 5.0, 20.0, 25.0, 10.0), 2), fill([(10.0, 15.0)], 2))
            add_toy_fcas_offer!(sys, bat, stamps, BidType.RAISEREG, fill((-25.0, -20.0, -5.0, 0.0, 10.0), 2), fill([(10.0, 12.0)], 2); decremental = true)
            add_toy_fcas_offer!(sys, bat, stamps, BidType.RAISE6SEC, fill((-50.0, -40.0, 40.0, 50.0, 20.0), 2), fill([(20.0, 2.0)], 2))
            add_toy_fcas_offer!(sys, pump, stamps, BidType.LOWER6SEC, fill((0.0, 5.0, 35.0, 40.0, 10.0), 2), fill([(10.0, 4.0)], 2); decremental = true)
            add_toy_series!(sys, alta, stamps, "fcas_agc_ramp_rate_RAISEREG", alta_ramp)
            add_toy_series!(sys, alta, stamps, "fcas_agc_ramp_rate_LOWERREG", [240.0, 240.0])
            set_toy_unit_field!(sys, alta, stamps, :raise_reg_enablement, collect(zip(fill(NaN, 2), _toy_values(agc_emax, 2))))
            set_toy_unit_field!(sys, alta, stamps, :agc_status, Float64.(_toy_values(alta_agc, 2)))
            add_toy_series!(sys, bat, stamps, "fcas_agc_ramp_rate_RAISEREG", batt_ramp)
            set_toy_unit_field!(sys, bat, stamps, :agc_status, [1.0, 1.0])
            add_toy_fcas_market!(sys, stamps, BidType.RAISEREG, [TOY_CHEAP, TOY_BATTERY], "F_REG", reg_req)
            add_toy_fcas_market!(sys, stamps, BidType.RAISE6SEC, [TOY_CHEAP, TOY_EXPENSIVE, TOY_BATTERY], "F_R6", r6_req)
            add_toy_fcas_market!(sys, stamps, BidType.LOWER6SEC, ["pump"], "F_L6", [5.0, 5.0])
            PSY.add_service!(sys, FCASService(; name = "1_LOWERREG", region = "1", bid_type = BidType.LOWERREG), [alta])
            # Raw series of the caller, attached before the transform as the fixture's own are.
            isnothing(extra!) || extra!(sys, stamps)
        end,
    )
end
