# NEMDE's two-run fast-start dispatch. The commitment run drops the energy ramp rows of fast-start units starting
# in mode 0, 1 or 2; the dispatch run holds them to their inflexibility profile, from the commitment run's targets.
# Every rule is AEM's kernel (`fast_start_end_state`, `fast_start_envelope`); this file only sets the rows.

#! format: off
PSI.get_parameter_multiplier(::FastStartCommitmentTargetParameter, ::PSY.StaticInjection, ::AbstractNEMDispatch) = 1.0
#! format: on


# The right-hand side `value` in system-base per-unit, with an infinite one, which a model export cannot write,
# replaced by `FCAS_INACTIVE_LIMIT_MW` of the same sign, a bound no unit's row reaches.
_rhs(value::Real, base::Real) = isinf(value) ? copysign(FCAS_INACTIVE_LIMIT_MW / base, value) : Float64(value)

# The fast-start run of a model, from its `"fast_start_run"` setting; `nothing` for a single run.
function _fast_start_run(container::PSI.OptimizationContainer)
    return get(PSI.get_ext(PSI.get_settings(container)), "fast_start_run", nothing)::Union{Nothing, String}
end


# What the fast-start input readers keep by `(device name, series)`: a unit's fast-start bid, or the `(timestamps, values)`
# of a whole-series read.
const _FastStartSeriesCache = Dict{
    Tuple{String, Union{String, Symbol}},
    Union{
        Nothing, AustralianElectricityMarkets.NEMEnergyBid,
        Tuple{Vector{DateTime}, Union{Vector{Float64}, Vector{AustralianElectricityMarkets.FastStartProfile}}},
    },
}

# The fast-start units of one device type in a fast-start run, with pre-resolved ConstraintRef matrices,
# standard ramp RHSs, dirty-tracking `last_*` matrices, and AEM's series cache.
struct _FastStartRows{T}
    run::String
    devices::Vector{T}
    names::Vector{String}
    ramp_up::Matrix{Float64}
    ramp_down::Matrix{Float64}
    con_up::Matrix{JuMP.ConstraintRef}
    con_dn::Matrix{JuMP.ConstraintRef}
    last_up::Matrix{Float64}
    last_dn::Matrix{Float64}
    lower::Union{Nothing, Matrix{JuMP.ConstraintRef}}
    upper::Union{Nothing, Matrix{JuMP.ConstraintRef}}
    ramp_up_con::Union{Nothing, Matrix{JuMP.ConstraintRef}}
    last_lower::Union{Nothing, Matrix{Float64}}
    last_upper::Union{Nothing, Matrix{Float64}}
    last_ramp_up::Union{Nothing, Matrix{Float64}}
    cache::_FastStartSeriesCache
end

# The fast-start units of one device type in a closed-loop run, with the dispatch mode and time in mode each starts the
# interval beginning at `time` in, in the order of `_FastStartRows`.
mutable struct _FastStartModes{T}
    const devices::Vector{T}
    const names::Vector{String}
    const start::Vector{Tuple{Int, Float64}}
    time::DateTime
    const cache::_FastStartSeriesCache
end

function _fast_start_rows(container::PSI.OptimizationContainer, ::Type{T}) where {T}
    return get(_runtime_state(container).fast_start_rows, T, nothing)
end

@inline function _set_rhs_if_changed!(
        cons::Matrix{JuMP.ConstraintRef}, last::Matrix{Float64}, i::Int, t::Int, value::Float64,
    )
    value == last[i, t] && return
    JuMP.set_normalized_rhs(cons[i, t], value)
    last[i, t] = value
    return
end


"""
    _add_fast_start_rows!(container, devices, model::PSI.DeviceModel{T})

Adds dispatch-run fast-start [`NEMUnitConstraint`](@ref) rows and [`NEMUnitSlack`](@ref) variables,
and initializes row bounds for the initial interval for non-storage devices in `devices` with a
fast-start profile. A closed-loop run also gets the [`FastStartEndMode`](@ref) and
[`FastStartEndTime`](@ref) of those devices. A no-op for `PSY.Storage` and, apart from these, outside
fast-start runs.

# Returns
`nothing`.
"""
function _add_fast_start_rows!(container::PSI.OptimizationContainer, devices, model::PSI.DeviceModel{T}) where {T <: PSY.StaticInjection}
    run = _fast_start_run(container)
    closed_loop = _closed_loop(container)
    (T <: PSY.Storage || (isnothing(run) && !closed_loop)) && return
    fast = T[d for d in devices if has_fast_start_profile(d)]
    isempty(fast) && return
    names = PSY.get_name.(fast)
    closed_loop && _add_fast_start_modes!(container, fast, names, run)
    isnothing(run) && return
    time_steps = PSI.get_time_steps(container)
    con_up_arr = PSI.get_constraint(container, PSI.RampConstraint(), T, "up")
    con_dn_arr = PSI.get_constraint(container, PSI.RampConstraint(), T, "dn")
    con_up = JuMP.ConstraintRef[con_up_arr[name, t] for name in names, t in time_steps]
    con_dn = JuMP.ConstraintRef[con_dn_arr[name, t] for name in names, t in time_steps]
    ramp_up = Float64[JuMP.normalized_rhs(c) for c in con_up]
    ramp_down = Float64[JuMP.normalized_rhs(c) for c in con_dn]
    dispatch = run == "dispatch"
    if dispatch
        _add_fast_start_profile_rows!(container, T, names, time_steps)
        lower_arr = PSI.get_constraint(container, NEMUnitConstraint(), T, "fast_start|lower")
        upper_arr = PSI.get_constraint(container, NEMUnitConstraint(), T, "fast_start|upper")
        ramp_up_arr = PSI.get_constraint(container, NEMUnitConstraint(), T, "fast_start|ramp_up")
        lower = JuMP.ConstraintRef[lower_arr[name, t] for name in names, t in time_steps]
        upper = JuMP.ConstraintRef[upper_arr[name, t] for name in names, t in time_steps]
        ramp_up_con = JuMP.ConstraintRef[ramp_up_arr[name, t] for name in names, t in time_steps]
        last_lower = fill(NaN, length(names), length(time_steps))
        last_upper = fill(NaN, length(names), length(time_steps))
        last_ramp_up = fill(NaN, length(names), length(time_steps))
    else
        lower = nothing
        upper = nothing
        ramp_up_con = nothing
        last_lower = nothing
        last_upper = nothing
        last_ramp_up = nothing
    end
    _runtime_state(container).fast_start_rows[T] = _FastStartRows{T}(
        run, fast, names, ramp_up, ramp_down, con_up, con_dn,
        fill(NaN, length(names), length(time_steps)),
        fill(NaN, length(names), length(time_steps)),
        lower, upper, ramp_up_con, last_lower, last_upper, last_ramp_up,
        _FastStartSeriesCache(),
    )
    _set_fast_start_rows!(container, T, PSI.get_initial_time(container))
    return
end

# The starting modes of the fast-start units `fast` of a closed-loop run, seeded with the observed ones, and, except in
# the commitment run, whose dispatch the next interval does not start from, the variables of their modes at its end.
function _add_fast_start_modes!(container::PSI.OptimizationContainer, fast::Vector{T}, names, run) where {T}
    modes = _FastStartModes{T}(
        fast, names, fill((0, 0.0), length(fast)), PSI.get_initial_time(container), _FastStartSeriesCache(),
    )
    _set_observed_modes!(modes, modes.time)
    _runtime_state(container).fast_start_modes[T] = modes
    run == "commitment" && return
    time_steps = PSI.get_time_steps(container)
    PSI.add_aux_variable_container!(container, FastStartEndMode(), T, names, time_steps)
    PSI.add_aux_variable_container!(container, FastStartEndTime(), T, names, time_steps)
    return
end

# Starts each unit of `modes` in its observed mode at `t`.
function _set_observed_modes!(modes::_FastStartModes, t::DateTime)
    modes.time = t
    for (i, device) in enumerate(modes.devices)
        unit = only(fast_start_unit_inputs(device, t, 1; cache = modes.cache))
        modes.start[i] = (unit.start_mode, unit.time_in_mode)
    end
    return
end

# Starts each fast-start unit of type `T` in the mode the last solved interval ended in, or in its observed mode
# before the first solve.
function _set_fast_start_modes!(model::PSI.DecisionModel, ::Type{T}, state::PSI.SimulationState, t::DateTime) where {T}
    container = PSI.get_optimization_container(model)
    modes = _runtime_state(container).fast_start_modes[T]::_FastStartModes{T}
    PSI.get_execution_count(model) < 1 && return _set_observed_modes!(modes, t)
    modes.time = t
    base = PSI.get_base_power(container)
    output = _solved_output(state, T)
    mode = _solved_mode!(_closed_loop_cache!(model, t), state, T)
    for (i, device) in enumerate(modes.devices)
        start = _carried_state(_closed_loop_inputs!(model, device, base), t, modes.names[i], output, mode, base)
        modes.start[i] = (start.dispatch_mode, start.time_in_mode)
    end
    return
end


"""
    PSI.calculate_aux_variable_value!(container, key::PSI.AuxVarKey{<:Union{FastStartEndMode, FastStartEndTime}}, sys)

Computes the dispatch mode, or the time in it, each fast-start unit ends the solved interval with
(`fast_start_next_state`). The commitment run's target is the one of the sequence's first run, or the
interval's own target in a single run.

# Returns
`nothing`.
"""
function PSI.calculate_aux_variable_value!(
        container::PSI.OptimizationContainer, key::PSI.AuxVarKey{A, T}, ::PSY.System,
    ) where {A <: Union{FastStartEndMode, FastStartEndTime}, T <: PSY.StaticInjection}
    ended = PSI.get_aux_variable(container, key)
    modes = _runtime_state(container).fast_start_modes[T]::_FastStartModes{T}
    base = PSI.get_base_power(container)
    minutes = 60 * interval_hours(PSI.get_resolution(container))
    target = _solved_values(container, PSI.VariableKey(PSI.ActivePowerVariable, T))
    committed = _fast_start_run(container) == "dispatch" ? _commitment_targets(container, T) : target
    for (i, name) in enumerate(modes.names)
        unit = only(fast_start_unit_inputs(modes.devices[i], modes.time, 1; cache = modes.cache))
        mode, time = 0, 0.0
        if unit.fast_start
            run1_mw = isnothing(committed) ? 0.0 : Float64(committed[name, 1]) * base
            end_state = fast_start_end_state(modes.start[i]..., unit.profile, run1_mw; interval_minutes = minutes)
            mode, time = fast_start_next_state(end_state, unit.profile, target[name, 1] * base)
        end
        ended[name, 1] = A === FastStartEndMode ? mode : time
    end
    return
end

# The dispatch run's profile and ramp-up rows of `names`, built with placeholder bounds that `_set_fast_start_rows!` sets.
function _add_fast_start_profile_rows!(container::PSI.OptimizationContainer, ::Type{T}, names, time_steps) where {T}
    jump_model = PSI.get_jump_model(container)
    power = PSI.get_variable(container, PSI.ActivePowerVariable(), T)
    slack(meta) = begin
        spec = _nem_unit_slack_spec(meta)
        return _add_cvp_slack!(container, NEMUnitSlack, T, names, time_steps, spec.cvp; meta, label = spec.label)
    end
    below, above = slack("fast_start|lower"), slack("fast_start|upper")
    ramp_slack = PSI.get_variable(container, NEMUnitSlack(), T, "unit_ramp|up")
    rows(meta) = PSI.add_constraints_container!(container, NEMUnitConstraint(), T, names, time_steps; meta)
    lower, upper, ramp_up = rows("fast_start|lower"), rows("fast_start|upper"), rows("fast_start|ramp_up")
    for name in names, t in time_steps
        lower[name, t] = JuMP.@constraint(jump_model, power[name, t] + below[name, t] >= 0.0)
        upper[name, t] = JuMP.@constraint(jump_model, power[name, t] - above[name, t] <= 0.0)
        ramp_up[name, t] = JuMP.@constraint(jump_model, power[name, t] - ramp_slack[name, t] <= 0.0)
    end
    return
end

# The commitment run's energy target of each unit, per-unit, from `FastStartCommitmentTargetParameter`. A standalone
# dispatch run has none and reads 0; a sequence's dispatch run must have the feedforward that adds it.
function _commitment_targets(container::PSI.OptimizationContainer, ::Type{T}) where {T}
    if !PSI.has_container_key(container, FastStartCommitmentTargetParameter, T)
        sequenced = get(PSI.get_ext(PSI.get_settings(container)), "fast_start_feedforward", false)::Bool
        sequenced && throw(
            ArgumentError(
                "fast-start dispatch run of nem_dispatch_sequence: no commitment target for $T " *
                    "(FastStartCommitmentTargetParameter); the feedforward is missing",
            ),
        )
        return nothing
    end
    return PSI.get_parameter_array(container, FastStartCommitmentTargetParameter(), T)
end

# The effective ramp-up rate of `device` at step `t` of the window from `start_time`, system-base per-unit per minute.
function _ramp_up_rate(device, start_time::DateTime, t::Integer, cache)
    series = NEM_SERIES.ramp_up_rate
    values = AustralianElectricityMarkets.cached_window(
        () -> (
            PSY.get_time_series_timestamps(PSY.SingleTimeSeries, device, series),
            PSY.get_time_series_values(PSY.SingleTimeSeries, device, series; ignore_scaling_factors = true),
        ),
        cache, (PSY.get_name(device), series), start_time, t,
        () -> PSY.get_time_series_values(
            PSY.SingleTimeSeries, device, series; start_time, len = t, ignore_scaling_factors = true,
        ),
    )
    return Float64(values[t])
end


"""
    _set_fast_start_rows!(container, T, start_time::DateTime)

Updates the ramp and fast-start profile constraint bounds of fast-start devices of type `T` over the
window starting at `start_time`, from their observed starting modes or, in a closed-loop run, the carried ones. Commitment runs relax ramp rows for ramp-exempt units; dispatch
runs apply each unit's fast-start envelope and ramp regime derived from its commitment target.

# Returns
`nothing`.
"""
function _set_fast_start_rows!(container::PSI.OptimizationContainer, ::Type{T}, start_time::DateTime) where {T}
    rows = _fast_start_rows(container, T)
    isnothing(rows) && return
    rows = rows::_FastStartRows{T}
    time_steps = PSI.get_time_steps(container)
    len = length(time_steps)
    base = PSI.get_base_power(container)
    minutes = 60 * interval_hours(PSI.get_resolution(container))
    dispatch = rows.run == "dispatch"
    target_arr = dispatch ? _commitment_targets(container, T) : nothing
    # A closed-loop run has one interval, whose starting modes are held here.
    modes = get(_runtime_state(container).fast_start_modes, T, nothing)
    for i in eachindex(rows.devices)
        device = rows.devices[i]
        name = rows.names[i]
        inputs = fast_start_unit_inputs(device, start_time, len; cache = rows.cache)
        for t in 1:len
            unit = inputs[t]
            start = isnothing(modes) ? (unit.start_mode, unit.time_in_mode) : (modes::_FastStartModes{T}).start[i]
            ramp = if !dispatch
                # The exemption reads the starting mode only; the initial output is not used.
                fast_start_ramp_exempt(NEMUnitState(NaN, start...), unit.fast_start) ? :none : :standard
            elseif !unit.fast_start
                _set_rhs_if_changed!(rows.lower::Matrix{JuMP.ConstraintRef}, rows.last_lower::Matrix{Float64}, i, t, _rhs(-Inf, base))
                _set_rhs_if_changed!(rows.upper::Matrix{JuMP.ConstraintRef}, rows.last_upper::Matrix{Float64}, i, t, _rhs(Inf, base))
                _set_rhs_if_changed!(rows.ramp_up_con::Matrix{JuMP.ConstraintRef}, rows.last_ramp_up::Matrix{Float64}, i, t, _rhs(Inf, base))
                :standard
            else
                target_val = isnothing(target_arr) ? 0.0 : Float64(target_arr[name, t])
                end_state = fast_start_end_state(
                    start..., unit.profile, target_val * base; interval_minutes = minutes,
                )
                envelope = fast_start_envelope(end_state, unit.profile, unit.minimum_load)
                _set_rhs_if_changed!(rows.lower::Matrix{JuMP.ConstraintRef}, rows.last_lower::Matrix{Float64}, i, t, _rhs(envelope.lower / base, base))
                _set_rhs_if_changed!(rows.upper::Matrix{JuMP.ConstraintRef}, rows.last_upper::Matrix{Float64}, i, t, _rhs(envelope.upper / base, base))
                limit = if envelope.ramp == :from_minimum_load
                    fast_start_ramp_up_limit(
                        envelope, NaN, _ramp_up_rate(device, start_time, t, rows.cache) * base;
                        interval_minutes = minutes,
                    )
                else
                    Inf
                end
                _set_rhs_if_changed!(rows.ramp_up_con::Matrix{JuMP.ConstraintRef}, rows.last_ramp_up::Matrix{Float64}, i, t, _rhs(limit / base, base))
                envelope.ramp
            end
            _set_rhs_if_changed!(rows.con_up, rows.last_up, i, t, _rhs(ramp == :standard ? rows.ramp_up[i, t] : Inf, base))
            _set_rhs_if_changed!(rows.con_dn, rows.last_dn, i, t, _rhs(ramp == :none ? Inf : rows.ramp_down[i, t], base))
        end
    end
    return
end


"""
    PSI.add_feedforward_constraints!(container, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, devices, ff::FastStartCommitmentFeedforward)

No-op: [`FastStartCommitmentFeedforward`](@ref) only feeds the commitment run's energy targets into
[`FastStartCommitmentTargetParameter`](@ref), which [`_set_fast_start_rows!`](@ref) reads.

# Returns
`nothing`.
"""
function PSI.add_feedforward_constraints!(
        ::PSI.OptimizationContainer, ::PSI.DeviceModel{T, <:AbstractNEMDispatch},
        ::Union{Vector{T}, IS.FlattenIteratorWrapper{T}}, ::FastStartCommitmentFeedforward,
    ) where {T <: PSY.StaticInjection}
    return
end


"""
    PSI.update_parameters!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, state::PSI.SimulationState)

Updates all parameters of `model` via stock `PowerSimulations.update_parameters!`, sets the starting modes of
the fast-start units of a closed-loop run and, for fast-start commitment or dispatch runs, refreshes the
fast-start constraint bounds once all parameters (including [`FastStartCommitmentTargetParameter`](@ref)) are
updated.

# Returns
`nothing`.
"""
function PSI.update_parameters!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, state::PSI.SimulationState)
    @invoke PSI.update_parameters!(model::PSI.DecisionModel, state::PSI.SimulationState)
    container = PSI.get_optimization_container(model)
    t = PSI.get_current_time(model)
    for T in keys(_runtime_state(container).fast_start_modes)
        _set_fast_start_modes!(model, T, state, t)
    end
    for T in keys(_runtime_state(container).fast_start_rows)
        _set_fast_start_rows!(container, T, t)
    end
    return
end
