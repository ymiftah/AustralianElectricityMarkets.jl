# The state-dependent NEMDE inputs of one interval for a given starting output, computed by the same writer
# code that derives them from AEMO's observed state. A closed-loop run reads them each step.

"""
    ClosedLoopFamily

The kind of a state-dependent NEMDE input series, see [`closed_loop_family`](@ref).

# Fields
- `kind::Symbol`: `:ramp`, `:fixed_load`, `:fcas_offer` or `:fcas_ramping`.
- `flag::Bool`: the up rate for `:ramp`, the target (rather than the invocation) for `:fixed_load`, the decremental
  side for `:fcas_offer`; unused for `:fcas_ramping`.
- `bid_type::BidType`: the FCAS market of an FCAS family.
"""
struct ClosedLoopFamily
    kind::Symbol
    flag::Bool
    bid_type::BidType
end

# The family of each state-dependent series name; the other series have none.
function _closed_loop_families()
    none = first(instances(BidType))
    families = Dict{String, ClosedLoopFamily}(
        NEM_SERIES.ramp_up_rate => ClosedLoopFamily(:ramp, true, none),
        NEM_SERIES.ramp_down_rate => ClosedLoopFamily(:ramp, false, none),
        NEM_STATE_INPUT_SERIES.fixed_load => ClosedLoopFamily(:fixed_load, true, none),
        NEM_STATE_INPUT_SERIES.fixed_load_invoked => ClosedLoopFamily(:fixed_load, false, none),
    )
    for bid_type in FCAS_BID_TYPES, decremental in (false, true)
        families[fcas_effective_series_name(bid_type, decremental)] = ClosedLoopFamily(:fcas_offer, decremental, bid_type)
    end
    for bid_type in FCAS_REGULATION_MARKETS
        families[fcas_ramping_series_name(bid_type)] = ClosedLoopFamily(:fcas_ramping, false, bid_type)
    end
    return families
end

const _CLOSED_LOOP_FAMILIES = _closed_loop_families()

"""
    closed_loop_family(series_name) -> Union{Nothing, ClosedLoopFamily}

The [`ClosedLoopFamily`](@ref) of the NEMDE input series `series_name`, or `nothing` when the series does not depend
on the unit's starting state.

# Arguments
- `series_name`: the name of a NEMDE input series.

# Returns
`Union{Nothing, ClosedLoopFamily}`.
"""
closed_loop_family(name::AbstractString) = get(_CLOSED_LOOP_FAMILIES, name, nothing)


"""
    is_state_dependent_input(series_name) -> Bool

Returns whether `series_name` is a state-dependent NEMDE input series: ramp rates,
fixed-loading target and invocation, effective FCAS offers, or regulation ramping limits.

# Arguments
- `series_name`: the name of a NEMDE input series.

# Returns
`Bool`.
"""
is_state_dependent_input(series_name::AbstractString) = !isnothing(closed_loop_family(series_name))


# The storage ramp inputs of one device over the System's range, as `_storage_ramp_at` reads them.
struct _ClosedLoopRamp
    minutes::Float64
    gen_up::Vector{Float64}
    gen_down::Vector{Float64}
    load_up::Vector{Float64}
    load_down::Vector{Float64}
    up::Vector{Float64}
    down::Vector{Float64}
end

function _ClosedLoopRamp(r)
    return _ClosedLoopRamp(
        Float64(r.minutes), Vector{Float64}(r.gen_up), Vector{Float64}(r.gen_down), Vector{Float64}(r.load_up),
        Vector{Float64}(r.load_down), Vector{Float64}(r.up), Vector{Float64}(r.down),
    )
end

# The fixed loading in MW of one device on each side over the System's range.
struct _ClosedLoopFixedLoad
    gen::Vector{Float64}
    load::Vector{Float64}
end

# The fast-start profile of one device and the `MAXAVAIL` of the bid carrying it, in MW, over the System's range.
struct _ClosedLoopFastStart
    profiles::Vector{Union{Nothing, FastStartProfile}}
    max_avail::Vector{Float64}
end


"""
    ClosedLoopInputs

The state-independent inputs of one device's state-dependent NEMDE inputs over the System's range,
prepared per family on first use. Build with [`closed_loop_inputs`](@ref) and evaluate with
[`closed_loop_input`](@ref).
"""
mutable struct ClosedLoopInputs{D <: PSY.Device}
    device::D
    uuid::Base.UUID
    base::Float64
    stamps::Vector{DateTime}
    resolution::Dates.Millisecond
    index::Dict{DateTime, Int}
    observed::Union{Nothing, Vector{NEMUnitState}}
    ramp::Union{Nothing, _ClosedLoopRamp}
    fixed_load::Union{Nothing, _ClosedLoopFixedLoad}
    fast_start::Union{Nothing, _ClosedLoopFastStart}
    fcas_window::Union{Nothing, _FCASWindow}
    fcas::Dict{BidType, Union{Nothing, _FCASMarket}}
end


"""
    closed_loop_inputs(device, base) -> ClosedLoopInputs

The [`ClosedLoopInputs`](@ref) of `device` over the range of its observed starting output series.

# Arguments
- `device`: a NEMDE unit of a System built by `nem_system(db, NEMDEConfiguration(); date_range)`.
- `base`: the system base power, MVA.

# Returns
A [`ClosedLoopInputs`](@ref), its families prepared on first use.
"""
function closed_loop_inputs(device::D, base::Real) where {D <: PSY.Device}
    key = get_observed_state(device).initial_mw
    key isa IS.StaticTimeSeriesKey || throw(
        ArgumentError("\"$(PSY.get_name(device))\" has no observed starting output series; build the System with nem_system."),
    )
    ts = IS.get_time_series(device, key)
    resolution = IS.get_resolution(ts)
    stamps = PSY.get_time_series_timestamps(PSY.SingleTimeSeries, device, IS.get_name(key))
    index = Dict(t => i for (i, t) in enumerate(stamps))
    return ClosedLoopInputs{D}(
        device, IS.get_uuid(device), Float64(base), stamps, Dates.Millisecond(resolution), index,
        nothing, nothing, nothing, nothing, nothing,
        Dict{BidType, Union{Nothing, _FCASMarket}}(),
    )
end


function _observed_states!(inputs::ClosedLoopInputs)
    observed = inputs.observed
    if isnothing(observed)
        observed = observed_unit_states(inputs.device, inputs.stamps)
        inputs.observed = observed
    end
    return observed
end


function _fast_start_inputs!(inputs::ClosedLoopInputs)
    fast_start = inputs.fast_start
    if isnothing(fast_start)
        fast_start = _ClosedLoopFastStart(
            _fast_start_profile_window(inputs.device, inputs.stamps), _fast_start_max_avail(inputs.device, inputs.stamps),
        )
        inputs.fast_start = fast_start
    end
    return fast_start
end


"""
    closed_loop_unit_state(inputs::ClosedLoopInputs, t::DateTime, initial_mw) -> NEMUnitState
    closed_loop_unit_state(inputs::ClosedLoopInputs, t::DateTime, initial_mw, mode, time_in_mode) -> NEMUnitState

The state a unit starts the interval at `t` in when the previous interval dispatched it to `initial_mw`. With
the dispatch `mode` and `time_in_mode` the previous interval ended in, the state goes through AEMO's
pre-processing of fast-start parameters ([`fast_start_time_in_mode`](@ref), [`fast_start_reset_state`](@ref))
for the offer of the interval; without them it has the observed mode and time in mode.

# Arguments
- `inputs`: the device's [`ClosedLoopInputs`](@ref).
- `t`: the first timestamp of the interval.
- `initial_mw`: the unit's starting output, MW.
- `mode`, `time_in_mode`: the dispatch mode, from 0 to 4, and the minutes in it at the end of the previous
  interval ([`fast_start_next_state`](@ref)).

# Returns
A [`NEMUnitState`](@ref), in MW.
"""
function closed_loop_unit_state(inputs::ClosedLoopInputs, t::DateTime, initial_mw::Real)
    observed = _observed_states!(inputs)[inputs.index[t]]
    return NEMUnitState(Float64(initial_mw), observed.dispatch_mode, observed.time_in_mode)
end

function closed_loop_unit_state(inputs::ClosedLoopInputs, t::DateTime, initial_mw::Real, mode::Integer, time_in_mode::Real)
    (; profiles, max_avail) = _fast_start_inputs!(inputs)
    i = inputs.index[t]
    time = fast_start_time_in_mode(mode, time_in_mode, profiles[i])
    m, minutes = fast_start_reset_state(mode, time, profiles[i], initial_mw, initial_mw, max_avail[i])
    return NEMUnitState(Float64(initial_mw), m, minutes)
end


function _ramp_inputs!(inputs::ClosedLoopInputs)
    ramp = inputs.ramp
    if isnothing(ramp)
        ramp = _ClosedLoopRamp(_storage_ramp_inputs(inputs.device, inputs.stamps, _interval_hours(inputs.resolution)))
        inputs.ramp = ramp
    end
    return ramp
end


function _fixed_load_inputs!(inputs::ClosedLoopInputs)
    fixed_load = inputs.fixed_load
    if isnothing(fixed_load)
        fixed_load = _ClosedLoopFixedLoad(
            _energy_bid_values(inputs.device, OfferSide.GEN, :fixed_load, inputs.stamps),
            _energy_bid_values(inputs.device, OfferSide.LOAD, :fixed_load, inputs.stamps),
        )
        inputs.fixed_load = fixed_load
    end
    return fixed_load
end


# The market inputs of the device in `bid_type`, `nothing` when it does not offer the market.
function _fcas_inputs!(inputs::ClosedLoopInputs, bid_type::BidType)
    return get!(inputs.fcas, bid_type) do
        direction = fcas_bid_direction(inputs.device, bid_type)
        direction == FCASBidDirection.NONE && return nothing
        window = inputs.fcas_window
        if isnothing(window)
            window = _fcas_window(inputs.device, inputs.stamps, inputs.resolution, inputs.base)
            inputs.fcas_window = window
        end
        return _fcas_market(window, inputs.device, bid_type, direction)
    end
end


"""
    closed_loop_fcas_values(inputs::ClosedLoopInputs, bid_type::BidType, t, state::NEMUnitState) -> Union{Nothing, Tuple}

The effective FCAS offers `(gen, load)` and the regulation ramping limits of the device in the market `bid_type`, at
the interval beginning at `t` when it starts the interval in `state`. One call serves both offer sides and the
ramping limits; [`closed_loop_fcas_select`](@ref) picks one series from the result.

# Arguments
- `inputs`: the device's [`ClosedLoopInputs`](@ref).
- `bid_type`: the FCAS market.
- `t`: the first timestamp of the interval.
- `state`: the unit's starting [`NEMUnitState`](@ref), in MW ([`closed_loop_unit_state`](@ref)).

# Returns
`((gen, load), ramping)`, or `nothing` when the device does not offer the market.
"""
function closed_loop_fcas_values(inputs::ClosedLoopInputs, bid_type::BidType, t::DateTime, state::NEMUnitState)
    i = inputs.index[t]
    market = _fcas_inputs!(inputs, bid_type)
    isnothing(market) && return nothing
    gen, load, ramping = _fcas_values_at(market, i, NEMUnitState(state.initial_mw / inputs.base, state.dispatch_mode, state.time_in_mode))
    return (gen, load), ramping
end


"""
    closed_loop_input(inputs::ClosedLoopInputs, series_name, t, state::NEMUnitState) -> Union{Nothing, Any}
    closed_loop_input(inputs::ClosedLoopInputs, family::ClosedLoopFamily, t, state::NEMUnitState) -> Union{Nothing, Any}
    closed_loop_input(device, series_name, t, initial_mw, base) -> Union{Nothing, Any}

Evaluates the state-dependent NEMDE input `series_name` (or `family`) at interval `t` for a unit starting it in
`state`, or at `initial_mw` with its observed dispatch mode and time in mode, in the units and element type
written by [`nem_system`](@ref).

# Arguments
- `inputs`: precomputed [`ClosedLoopInputs`](@ref) of the device.
- `device`: NEMDE device (the second method constructs [`ClosedLoopInputs`](@ref) for one call).
- `series_name`: name of the NEMDE input series (see [`is_state_dependent_input`](@ref)).
- `family`: [`ClosedLoopFamily`](@ref) of the series.
- `t`: first timestamp of the interval.
- `state`: the unit's starting [`NEMUnitState`](@ref), in MW ([`closed_loop_unit_state`](@ref)).
- `initial_mw`: starting output of the unit, MW.
- `base`: system base power, MVA.

# Returns
The series value, or `nothing` when the series is not state-dependent for the device (such as
ramp rates on a non-storage device, an unrelated series name, or an unoffered FCAS market).
"""
function closed_loop_input(inputs::ClosedLoopInputs, series_name::AbstractString, t::DateTime, state::NEMUnitState)
    family = closed_loop_family(series_name)
    isnothing(family) && return nothing
    return closed_loop_input(inputs, family, t, state)
end

function closed_loop_input(inputs::ClosedLoopInputs, family::ClosedLoopFamily, t::DateTime, state::NEMUnitState)
    kind = family.kind
    device = inputs.device
    i = inputs.index[t]
    if kind == :ramp
        device isa PSY.Storage || return nothing
        up, down = _storage_ramp_at(_ramp_inputs!(inputs), i, state.initial_mw)
        value = family.flag ? up : down
        return isnan(value) ? 0.0 : value / 60 / inputs.base
    end
    if kind == :fixed_load
        fixed = _fixed_load_inputs!(inputs)
        step = _fixed_load_step_at(fixed.gen[i], fixed.load[i], state, device isa PSY.Storage)
        if family.flag
            return step.target / inputs.base
        elseif step.invoked
            return 1.0
        else
            return 0.0
        end
    end
    return closed_loop_fcas_select(closed_loop_fcas_values(inputs, family.bid_type, t, state), family)
end

"""
    closed_loop_fcas_select(values, family::ClosedLoopFamily)

The series of the FCAS `family` from the [`closed_loop_fcas_values`](@ref) of its market: the ramping limits, or the
offer of its side.

# Arguments
- `values`: the result of `closed_loop_fcas_values`, or `nothing`.
- `family`: an `:fcas_offer` or `:fcas_ramping` family.

# Returns
The series value, or `nothing` when `values` is `nothing`.
"""
closed_loop_fcas_select(::Nothing, ::ClosedLoopFamily) = nothing
function closed_loop_fcas_select(values, family::ClosedLoopFamily)
    family.kind == :fcas_ramping && return values[2]
    return values[1][family.flag ? 2 : 1]
end

function closed_loop_input(
        device, series_name::AbstractString, t::DateTime, initial_mw::Real, base::Real,
    )
    inputs = closed_loop_inputs(device, base)
    return closed_loop_input(inputs, series_name, t, closed_loop_unit_state(inputs, t, initial_mw))
end
