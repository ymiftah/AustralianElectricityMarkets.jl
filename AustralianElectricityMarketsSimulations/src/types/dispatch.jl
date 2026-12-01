"""
    AbstractNEMDispatch

Supertype for NEM dispatch device formulations over `PowerSystems.StaticInjection`, modeling a
per-band energy bid stack, per-interval ramp limits, availability limits and fixed loading on
one active power variable per device (consumed MW for `PowerSystems.ControllableLoad`). Offer
costs and always-enabled slack penalties enter the objective directly rather than through
PowerSimulations cost expressions, with violations reported in results.
"""
abstract type AbstractNEMDispatch <: PSI.AbstractDeviceFormulation end


"""
    NEMDispatch

[`AbstractNEMDispatch`](@ref) whose ramp constraint measures against the device's initial MW at every
interval, read from the observed state series `NEM_STATE_INPUT_SERIES`. Intervals are decoupled.
"""
struct NEMDispatch <: AbstractNEMDispatch end


"""
    RampRateTimeSeriesParameter

Time-series parameter for a device's ramp-rate series, in system-base per-unit per minute. The key
meta names the direction: `"up"` reads the `"ramp_up_rate"` series, `"down"` the `"ramp_down_rate"` series.
"""
struct RampRateTimeSeriesParameter <: PSI.TimeSeriesParameter end

"Direction tag of the `\"up\"` [`RampRateTimeSeriesParameter`](@ref)."
struct RampUp end

"Direction tag of the `\"down\"` [`RampRateTimeSeriesParameter`](@ref)."
struct RampDown end

# The key meta of each ramp direction.
_ramp_meta(::RampUp) = "up"
_ramp_meta(::RampDown) = "down"


# The series each direction reads on a device.
_ramp_series_name(::RampUp) = NEM_SERIES.ramp_up_rate
_ramp_series_name(::RampDown) = NEM_SERIES.ramp_down_rate


"""
    InitialPowerTimeSeriesParameter

Time-series parameter for a device's `"initial_mw_seed"` series, in MW; the parameter's multiplier
converts it to system-base per unit.
"""
struct InitialPowerTimeSeriesParameter <: PSI.TimeSeriesParameter end
