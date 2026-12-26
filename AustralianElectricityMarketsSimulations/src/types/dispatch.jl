"""
    AbstractNEMDispatch

Supertype for NEM dispatch device formulations over `PowerSystems.StaticInjection`, modeling a
per-band energy bid stack, per-interval ramp limits, availability limits and fixed loading on
one active power variable per device (consumed MW for `PowerSystems.ControllableLoad`). Offer
costs and slack penalties are added directly to the objective, with violations reported in results.
"""
abstract type AbstractNEMDispatch <: PSI.AbstractDeviceFormulation end


"""
    NEMDispatch

[`AbstractNEMDispatch`](@ref) whose ramp constraint measures against each interval's initial MW
(from `NEM_STATE_INPUT_SERIES` in open-loop runs, or the prior interval's solved output in
closed-loop runs).
"""
struct NEMDispatch <: AbstractNEMDispatch end


"""
    RampRateTimeSeriesParameter

Time-series parameter for a device's ramp-rate series, in system-base per-unit per minute. The key
meta names the direction: `"up"` reads the `"ramp_up_rate"` series, `"down"` the `"ramp_down_rate"` series.
"""
struct RampRateTimeSeriesParameter <: PSI.TimeSeriesParameter end


"""
    InitialPowerTimeSeriesParameter

Time-series parameter for a device's `"initial_mw_seed"` series, in MW; the parameter's multiplier
converts it to system-base per unit.
"""
struct InitialPowerTimeSeriesParameter <: PSI.TimeSeriesParameter end


"""
    NEMUnitConstraint

Constraint type of the unit rows of an [`AbstractNEMDispatch`](@ref) formulation, one container per
device type and row. The key meta names the row, composed with the row's own container meta after a
`|`:

- `"offer_band|gen"` and `"offer_band|load"`: `dispatch == Σ bands + surplus - deficit` for one device and
  interval, over its [`EnergyOfferBandVariable`](@ref)s. The part after `|` is the offer's side, `"gen"` or `"load"`.
- `"max_avail"`, `"uigf"`, `"max_avail_out"` and `"max_avail_in"`: the energy availability rows, the
  dispatch less its surplus at most the live limit. `"max_avail_in"` is the charging side of a battery.
- `"fixed_load|upper"` and `"fixed_load|lower"`: AEMO's Energy Inflexible Offer rows (*Schedule of
  Constraint Violation Penalty Factors* v8.0, item 13, "Unit = X MW") holding a unit's net energy at its
  fixed loading.
- `"fast_start|lower"`, `"fast_start|upper"` and `"fast_start|ramp_up"`: a fast-start unit's rows in the dispatch
  run of [`nem_dispatch_sequence`](@ref), the energy target at least the profile's lower bound, at most its upper
  bound, and at most the minimum loading plus the ramp-up since the unit left mode 2.
"""
struct NEMUnitConstraint <: PSI.ConstraintType end


"""
    EnergyLimitTimeSeriesParameter

Time-series parameter of an energy limit in system-base per-unit: the raw bid MAXAVAIL, with key meta
`"max_avail"`, or a semi-scheduled unit's UIGF, with key meta `"uigf"`.
"""
struct EnergyLimitTimeSeriesParameter <: PSI.TimeSeriesParameter end


"""
    FixedLoadTimeSeriesParameter

Time-series parameter for a unit's participant fixed loading in system-base per-unit: the net injection
of a generator and the consumed MW of a load.
"""
struct FixedLoadTimeSeriesParameter <: PSI.TimeSeriesParameter end


"""
    FixedLoadInvokedTimeSeriesParameter

Time-series parameter that is `1.0` at intervals where a unit's fixed loading applies and `0.0`
elsewhere.
"""
struct FixedLoadInvokedTimeSeriesParameter <: PSI.TimeSeriesParameter end


"""
    EnergyOfferBandVariable

Variable type of a device's cleared MW in each band of its energy offer, in system-base per-unit,
keyed `(name, label, t)` with band labels `"1"` to `"n"`. Meta `"gen"` for a generation-side offer and `"load"` for a
consumption-side offer; a band beyond an interval's offer has zero width.
"""
struct EnergyOfferBandVariable <: PSI.VariableType end

PSI.should_write_resulting_value(::Type{EnergyOfferBandVariable}) = false


"""
    EnergyBandWidthParameter

Time-series parameter of an energy offer's band widths in MW, read from the device's
`energy_offer` series (`energy_offer_decremental` for meta `"load"`), with bands beyond an interval's
offer at width `0.0`. Meta `"gen"` or `"load"`. Sets the upper bounds of
[`EnergyOfferBandVariable`](@ref) in place.
"""
struct EnergyBandWidthParameter <: AbstractNEMVariableUpperBoundParameter end


# The telemetry of a NEMDE unit, or `nothing` when it is unset or the device carries no unit data.
function _unit_telemetry(device)
    unit = AustralianElectricityMarkets.nem_unit_data(device)
    return isnothing(unit) ? nothing : unit.telemetry
end

# The observed state of a NEMDE unit, or `nothing` when it is unset or the device carries no unit data.
function _unit_observed(device)
    unit = AustralianElectricityMarkets.nem_unit_data(device)
    return isnothing(unit) ? nothing : unit.observed_state
end


"""
    NEMInitialPower <: PSI.InitialConditionType

The starting output of a NEMDE unit in a closed-loop run, in system-base per-unit (net of charging for a
battery): AEMO's observed output at the first interval, then the previous interval's solved output.
"""
struct NEMInitialPower <: PSI.InitialConditionType end


"""
    NEMInitialFlow <: PSI.InitialConditionType

The starting flow of an MNSP in a closed-loop run, in MW: the metered flow at the first interval, then the
previous interval's solved flow.
"""
struct NEMInitialFlow <: PSI.InitialConditionType end


"""
    FastStartCommitmentTargetParameter

Variable-value parameter carrying the commitment run's energy targets into the dispatch run of
[`nem_dispatch_sequence`](@ref), stored as `Float64` so no JuMP parameter variables are allocated.
"""
struct FastStartCommitmentTargetParameter <: PSI.VariableValueParameter end


"""
    FastStartCommitmentFeedforward <: PSI.AbstractAffectFeedforward

Feedforward passing the commitment run's active-power targets into the dispatch run of
[`nem_dispatch_sequence`](@ref) through [`FastStartCommitmentTargetParameter`](@ref), without
fixing downstream decision variables.
"""
struct FastStartCommitmentFeedforward{
        K <: PSI.OptimizationContainerKey,
        A <: PSI.OptimizationContainerKey,
    } <: PSI.AbstractAffectFeedforward
    optimization_container_key::K
    affected_values::Vector{A}
    function FastStartCommitmentFeedforward(;
            component_type::Type{<:PSY.Component},
            source::Type{T} = PSI.ActivePowerVariable,
            meta = IS.Optimization.CONTAINER_KEY_EMPTY_META,
        ) where {T}
        opt_key = PSI.get_optimization_container_key(T(), component_type, meta)
        affected_key = PSI.get_optimization_container_key(
            FastStartCommitmentTargetParameter(), component_type, meta,
        )
        return new{typeof(opt_key), typeof(affected_key)}(opt_key, [affected_key])
    end
end

PSI.get_default_parameter_type(::FastStartCommitmentFeedforward, _) = FastStartCommitmentTargetParameter
PSI.get_optimization_container_key(ff::FastStartCommitmentFeedforward) = ff.optimization_container_key


"""
    FAST_START_COMMITMENT_NAME

The name of the commitment run's decision model in [`nem_dispatch_sequence`](@ref): `"fast_start_commitment"`.
"""
const FAST_START_COMMITMENT_NAME = "fast_start_commitment"


# The two runs of NEMDE's fast-start dispatch, as the `"fast_start_run"` setting of a model holds them.
const _FAST_START_RUNS = ("commitment", "dispatch")


"""
    FastStartEndMode <: PSI.AuxVariableType

The fast-start dispatch mode, from 0 to 4, of each unit with a fast-start profile at the end of an interval of a
closed-loop run, comparable with AEMO's `DISPATCHMODE`. The next interval starts from it.
"""
struct FastStartEndMode <: PSI.AuxVariableType end


"""
    FastStartEndTime <: PSI.AuxVariableType

The minutes each unit has spent in its [`FastStartEndMode`](@ref) at the end of an interval of a closed-loop
run, at most `T4` in mode 4.
"""
struct FastStartEndTime <: PSI.AuxVariableType end
