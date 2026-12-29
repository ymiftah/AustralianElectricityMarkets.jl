# Closed-loop run: each interval starts from the previous interval's solved state. The starting output of
# each unit and the starting flow of each MNSP are PowerSimulations initial conditions, and the fast-start mode of
# each unit an auxiliary variable; the inputs derived from that state are recomputed each step with AEM's writer
# code (`closed_loop_input`).

# The series value of the starting output at the build's initial time, as stored (MW).
function _initial_series_value(device, name::AbstractString, initial_time::DateTime)
    return Float64(only(PSY.get_time_series_values(PSY.SingleTimeSeries, device, name; start_time = initial_time, len = 1)))
end

# An initial condition of `component` with starting value `value`: a fixed JuMP parameter in a recurrent
# non-rebuild build, a constant otherwise (matching PSI's `_add_initial_condition_container!`).
function _closed_loop_ic(container, ::Type{D}, component, value::Float64) where {D <: PSI.InitialConditionType}
    (PSI.built_for_recurrent_solves(container) && !PSI.get_rebuild_model(PSI.get_settings(container))) ||
        return PSI.InitialCondition{D, Float64}(component, value)
    return PSI.InitialCondition{D, JuMP.VariableRef}(component, PSI.add_jump_parameter(PSI.get_jump_model(container), value))
end

"""
    _add_initial_power!(container, devices, model)

Adds the starting output of each of `devices`: the [`InitialPowerTimeSeriesParameter`](@ref) of its observed
starting output in an open-loop run, and a [`NEMInitialPower`](@ref) initial condition seeded with the
observed output at the build's initial time in a closed-loop run.

# Returns
`nothing`.
"""
function _add_initial_power!(container::PSI.OptimizationContainer, devices, model::PSI.DeviceModel{T}) where {T}
    if !_closed_loop(container)
        _add_time_series_parameters!(container, InitialPowerTimeSeriesParameter, devices, model; time_series_name = NEM_STATE_INPUT_SERIES.initial_mw)
        return
    end
    seeded = [d for d in devices if PSY.has_time_series(d, PSY.SingleTimeSeries, NEM_STATE_INPUT_SERIES.initial_mw)]
    isempty(seeded) && return
    t0 = PSI.get_initial_time(container)
    base = PSI.get_base_power(container)
    ics = PSI.add_initial_condition_container!(container, NEMInitialPower(), T, seeded)
    for (i, d) in enumerate(seeded)
        ics[i] = _closed_loop_ic(container, NEMInitialPower, d, _initial_series_value(d, NEM_STATE_INPUT_SERIES.initial_mw, t0) / base)
    end
    return
end

"""
    _add_initial_flow!(container, mnsp)

Adds a [`NEMInitialFlow`](@ref) initial condition for each MNSP of `mnsp`, seeded with its metered flow at the
build's initial time, in MW.

# Returns
`nothing`.
"""
function _add_initial_flow!(container::PSI.OptimizationContainer, mnsp)
    isempty(mnsp) && return
    t0 = PSI.get_initial_time(container)
    ics = PSI.add_initial_condition_container!(container, NEMInitialFlow(), PSY.AreaInterchange, mnsp)
    for (i, d) in enumerate(mnsp)
        ics[i] = _closed_loop_ic(container, NEMInitialFlow, d, _initial_series_value(d, NEM_MNSP_SERIES.initial_flow, t0))
    end
    return
end

# The values of the `D` initial conditions of component type `T`, by component name, as `JuMP.AffExpr`.
function _ic_values(container::PSI.OptimizationContainer, ::Type{D}, ::Type{T}) where {D <: PSI.InitialConditionType, T}
    PSI.has_container_key(container, D, T) || return Dict{String, JuMP.AffExpr}()
    ics = PSI.get_initial_condition(container, D(), T)
    return Dict{String, JuMP.AffExpr}(PSY.get_name(PSI.get_component(ic)) => convert(JuMP.AffExpr, PSI.get_value(ic)) for ic in ics)
end

# The closed-loop branch of `_initial_mw_accessor`: the `NEMInitialPower` initial conditions, per-unit.
function _closed_loop_initial_mw(container, ::Type{T}) where {T}
    values = _ic_values(container, NEMInitialPower, T)
    accessor(name, t) = values[name]
    return accessor, Set(keys(values))
end

# The closed-loop branch of `_mnsp_initial_flow_accessor`: the `NEMInitialFlow` initial conditions, MW.
function _closed_loop_initial_flow(container)
    values = _ic_values(container, NEMInitialFlow, PSY.AreaInterchange)
    accessor(name, t) = values[name]
    return accessor
end

# --- State carried between steps ---------------------------------------------------------------------

# The solved output of each component of type `T` at the last solved interval, per-unit, by name: the net of
# discharge and charge for a battery.
function _solved_output(state::PSI.SimulationState, ::Type{T}) where {T <: PSY.Storage}
    out = PSI.get_system_state_value(state, PSI.ActivePowerOutVariable(), T)
    in_ = PSI.get_system_state_value(state, PSI.ActivePowerInVariable(), T)
    return name -> out[name] - in_[name]
end
function _solved_output(state::PSI.SimulationState, ::Type{T}) where {T <: PSY.Component}
    power = PSI.get_system_state_value(state, PSI.ActivePowerVariable(), T)
    return name -> power[name]
end

# Lookup of each fast-start unit's end-of-interval `(mode, time_in_mode)` from the system state.
struct _SolvedModeLookup{M}
    mode::M
    time::M
    names::Set{String}
end

function (lookup::_SolvedModeLookup)(name::AbstractString)
    name in lookup.names || return nothing
    return (Int(lookup.mode[name]), Float64(lookup.time[name]))
end

# The dispatch mode and time in mode each fast-start unit of type `T` ended the last solved interval with, by name;
# `nothing` when no unit of `T` carries a fast-start profile.
function _solved_mode(state::PSI.SimulationState, ::Type{T}) where {T <: PSY.Component}
    states = PSI.get_system_states(state)
    PSI.has_dataset(states, PSI.AuxVarKey(FastStartEndMode, T)) || return nothing
    mode = PSI.get_system_state_value(state, FastStartEndMode(), T)::JuMP.Containers.DenseAxisArray
    time = PSI.get_system_state_value(state, FastStartEndTime(), T)::JuMP.Containers.DenseAxisArray
    return _SolvedModeLookup(mode, time, Set{String}(String.(axes(mode, 1))))
end

# The state the unit of `inputs` starts the interval at `t` in, in MW, from its solved output (per-unit) and mode at the
# last solved interval.
function _carried_state(inputs, t::DateTime, name::AbstractString, output, mode, base::Float64)
    mw = output(name) * base
    ended = isnothing(mode) ? nothing : mode(name)
    isnothing(ended) && return AustralianElectricityMarkets.closed_loop_unit_state(inputs, t, mw)
    return AustralianElectricityMarkets.closed_loop_unit_state(inputs, t, mw, ended...)
end

const _NEMInitialPowerICs = Union{
    Vector{Union{PSI.InitialCondition{NEMInitialPower, JuMP.VariableRef}, PSI.InitialCondition{NEMInitialPower, Nothing}}},
    Vector{Union{PSI.InitialCondition{NEMInitialPower, Float64}, PSI.InitialCondition{NEMInitialPower, Nothing}}},
}
const _NEMInitialFlowICs = Union{
    Vector{Union{PSI.InitialCondition{NEMInitialFlow, JuMP.VariableRef}, PSI.InitialCondition{NEMInitialFlow, Nothing}}},
    Vector{Union{PSI.InitialCondition{NEMInitialFlow, Float64}, PSI.InitialCondition{NEMInitialFlow, Nothing}}},
}

"""
    PSI.update_initial_conditions!(ics::Vector{<:PSI.InitialCondition{NEMInitialPower}}, state, model_resolution)

Sets each unit's starting output to its solved output at the previous interval, read from the simulation's
system state.

# Returns
`nothing`.
"""
function PSI.update_initial_conditions!(ics::_NEMInitialPowerICs, state::PSI.SimulationState, ::Dates.Millisecond)
    isempty(ics) && return
    output = _solved_output(state, PSI.get_component_type(first(ics)))
    for ic in ics
        PSI.set_ic_quantity!(ic, Float64(output(PSI.get_component_name(ic))))
    end
    return
end

"""
    PSI.update_initial_conditions!(ics::Vector{<:PSI.InitialCondition{NEMInitialFlow}}, state, model_resolution)

Sets each MNSP's starting flow to its solved flow at the previous interval, in MW.

# Returns
`nothing`.
"""
function PSI.update_initial_conditions!(ics::_NEMInitialFlowICs, state::PSI.SimulationState, ::Dates.Millisecond)
    isempty(ics) && return
    flow = PSI.get_system_state_value(state, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
    for ic in ics
        PSI.set_ic_quantity!(ic, Float64(flow[PSI.get_component_name(ic)]) * PSY.get_system_base_power(PSI.get_component(ic)))
    end
    return
end

# --- State-dependent parameters ---------------------------------------------------------------------

"""
    PSI.update_parameter_values!(model::PSI.DecisionModel{NEMClosedLoopDispatchProblem}, key, state)

Updates time-series parameter `key` for a closed-loop dispatch run. On the first execution it keeps
the series values from `state`; on subsequent executions it overwrites state-dependent parameters
using the previous interval's solved outputs.

# Returns
`nothing`.
"""
function PSI.update_parameter_values!(
        model::PSI.DecisionModel{NEMClosedLoopDispatchProblem}, key::PSI.ParameterKey{P, T}, state::PSI.SimulationState,
    ) where {P <: PSI.TimeSeriesParameter, T <: PSY.Component}
    container = PSI.get_optimization_container(model)
    param_container = PSI.get_parameter(container, key)
    attributes = PSI.get_attributes(param_container)
    series = attributes isa PSI.TimeSeriesAttributes ? PSI.get_time_series_name(attributes) : nothing
    family = isnothing(series) ? nothing : AustralianElectricityMarkets.closed_loop_family(series)
    # Before the first solve the system state is NaN, so the observed values written at build stand.
    if PSI.get_execution_count(model) < 1 || isnothing(family) || (family.kind == :ramp && !(T <: PSY.Storage))
        _stock_update!(model, key, state, true)
        return
    end
    # Skip the stock open-loop parameter read when every component in the container is overwritten.
    all_covered, entries = _prepare_state_entries!(model, key, param_container, family, state)
    if all_covered
        PSI.IS.@record :execution PSI.ParameterUpdateEvent(
            P, T, attributes, PSI.get_current_timestamp(model), PSI.get_name(model),
        )
    else
        _stock_update!(model, key, state, false)
    end
    _update_state_dependent_parameter!(model, param_container, P(), T, family, series, state, entries)
    _apply_targets!(container, key)
    return
end

"""
    PSI.update_parameter_values!(model::PSI.DecisionModel{NEMClosedLoopDispatchProblem}, key::PSI.ParameterKey{MNSPLossAreaParameter, PSY.AreaInterchange}, state)

Sets the area supplying each MNSP's losses in a closed-loop run from the last solved flow, or from the metered
starting flow on the first execution.

# Returns
`nothing`.
"""
function PSI.update_parameter_values!(
        model::PSI.DecisionModel{NEMClosedLoopDispatchProblem},
        key::PSI.ParameterKey{MNSPLossAreaParameter, PSY.AreaInterchange}, state::PSI.SimulationState,
    )
    _stock_update!(model, key, state, true)
    PSI.get_execution_count(model) < 1 && return
    param_container = PSI.get_parameter(PSI.get_optimization_container(model), key)
    attributes = PSI.get_attributes(param_container)
    array = PSI.get_parameter_array(param_container)
    data = PSI.get_parameter_array_data(param_container)
    flow = PSI.get_system_state_value(state, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)::JuMP.Containers.DenseAxisArray
    for name in PSI.get_component_names(attributes)
        row = array.lookup[1][_psi_get_ts_uuid(attributes, name)]
        # Rounded, so solver noise about a zero flow does not count as a negative flow.
        value = _psi_unwrap_for_param(MNSPLossAreaParameter(), round(Float64(flow[name]); digits = 6), ())
        foreach(t -> _psi_set_param_value_at!(data, value, row, t), axes(data, 2))
    end
    return
end

# PowerSimulations' update of `key`; `targets = false` skips applying the coefficient, bound, and
# upper-bound targets of the parameter, which the caller applies after overwriting the values.
function _stock_update!(model, key::PSI.ParameterKey{P, T}, state::PSI.SimulationState, targets::Bool) where {P, T}
    if targets || !(P <: AbstractNEMFloatTimeSeriesParameter)
        @invoke PSI.update_parameter_values!(model::PSI.OperationModel, key::PSI.ParameterKey{P, T}, state::PSI.SimulationState)
        return
    end
    container = PSI.get_optimization_container(model)
    param_container = PSI.get_parameter(container, key)
    _psi_update_parameter_values!(
        PSI.get_parameter_array(param_container), P(), PSI.get_attributes(param_container), T, model, PSI.get_decision_states(state),
    )
    PSI.IS.@record :execution PSI.ParameterUpdateEvent(
        P, T, PSI.get_parameter_attributes(container, key), PSI.get_current_timestamp(model), PSI.get_name(model),
    )
    return
end

# The closed-loop values of one step, shared by the parameters that read one FCAS market: the four offer parameters
# and the ramping parameter of a market read one evaluation per device. A new step starts a new cache.
const _FCASStepValues = Union{
    Nothing, Tuple{NTuple{2, Union{Nothing, NTuple{15, Float64}}}, Union{Nothing, NTuple{2, Float64}}},
}

mutable struct _ClosedLoopStepCache
    time::DateTime
    fcas::Dict{Tuple{Base.UUID, BidType}, _FCASStepValues}
    modes::Dict{DataType, Union{Nothing, _SolvedModeLookup}}
end

# Per-container stores: a rebuilt model starts with empty stores.
function _closed_loop_cache!(model, t::DateTime)
    runtime = _runtime_state(PSI.get_optimization_container(model))
    cache = runtime.closed_loop_cache
    if isnothing(cache)
        cache = _ClosedLoopStepCache(
            t, Dict{Tuple{Base.UUID, BidType}, _FCASStepValues}(),
            Dict{DataType, Union{Nothing, _SolvedModeLookup}}(),
        )
        runtime.closed_loop_cache = cache
    end
    if cache.time != t
        empty!(cache.fcas)
        empty!(cache.modes)
        cache.time = t
    end
    return cache
end

function _solved_mode!(cache::_ClosedLoopStepCache, state::PSI.SimulationState, ::Type{T}) where {T <: PSY.Component}
    return get!(() -> _solved_mode(state, T), cache.modes, T)
end

# Each device's prepared closed-loop inputs, read once per build of the model.
function _closed_loop_inputs!(model, device::D, base::Float64) where {D <: PSY.Device}
    store = _runtime_state(PSI.get_optimization_container(model)).closed_loop_inputs
    inputs = get!(() -> AustralianElectricityMarkets.closed_loop_inputs(device, base), store, (D, PSY.get_name(device)))
    return inputs::AustralianElectricityMarkets.ClosedLoopInputs{D}
end

# Value type written by closed-loop parameter type `P`.
function _closed_loop_value_type(
        ::Type{
            <:Union{
                FCASOfferLimitParameter, FCASBandWidthParameter,
                FCASUpperSlopeParameter, FCASLowerSlopeParameter,
            },
        },
    )
    return NTuple{15, Float64}
end
_closed_loop_value_type(::Type{FCASRampingLimitParameter}) = NTuple{2, Float64}
_closed_loop_value_type(::Type{<:PSI.TimeSeriesParameter}) = Float64

# A device overwritten by a state-dependent parameter: its name, parameter column and closed-loop inputs, `leader`
# the entry of the first device sharing its column (`0` for the first), and `last`, the value of the step.
mutable struct _StateEntry{D <: PSY.Device, V}
    const name::String
    const column::Int
    const inputs::AustralianElectricityMarkets.ClosedLoopInputs{D}
    const leader::Int
    last::Union{Nothing, V}
    # No outer constructor: `V` cannot be inferred from `last = nothing`.
    function _StateEntry{D, V}(name, column, inputs, leader, last) where {D <: PSY.Device, V}
        return new{D, V}(name, column, inputs, leader, last)
    end
end

# The value of `family` for one device at `t`, from the step cache for an FCAS market; `nothing` when the device has none.
function _step_value(
        cache::_ClosedLoopStepCache, inputs::AustralianElectricityMarkets.ClosedLoopInputs,
        family, t::DateTime, output, mode, name::String, base::Float64,
    )
    if family.kind == :fcas_offer || family.kind == :fcas_ramping
        values = get!(cache.fcas, (inputs.uuid, family.bid_type)) do
            return AustralianElectricityMarkets.closed_loop_fcas_values(
                inputs, family.bid_type, t, _carried_state(inputs, t, name, output, mode, base),
            )
        end
        return AustralianElectricityMarkets.closed_loop_fcas_select(values, family)
    end
    return AustralianElectricityMarkets.closed_loop_input(inputs, family, t, _carried_state(inputs, t, name, output, mode, base))
end

# The devices a state-dependent parameter overwrites, built on first use: those with a value for `family`,
# paired with whether every component registered in `param_container` is overwritten.
function _prepare_state_entries!(
        model::PSI.OperationModel, key::PSI.ParameterKey{P, T}, param_container::PSI.ParameterContainer, family, state,
    ) where {P, T}
    store = _runtime_state(PSI.get_optimization_container(model)).closed_loop_entries
    V = _closed_loop_value_type(P)
    result = get!(store, key) do
        container = PSI.get_optimization_container(model)
        t = PSI.get_current_time(model)
        base = PSI.get_base_power(container)
        cache = _closed_loop_cache!(model, t)
        output, mode = _solved_output(state, T), _solved_mode!(cache, state, T)
        attributes = PSI.get_attributes(param_container)::PSI.TimeSeriesAttributes
        lookup = PSI.get_parameter_array(param_container).lookup[1]
        device_model = PSI.get_model(PSI.get_template(model), T)
        entries = _StateEntry{T, V}[]
        first_of = Dict{Int, Int}()
        for device in PSI.get_available_components(device_model, PSI.get_system(model))
            name = PSY.get_name(device)
            uuid = name in PSI.get_component_names(attributes) ? _psi_get_ts_uuid(attributes, name) : nothing
            isnothing(uuid) && continue
            inputs = _closed_loop_inputs!(model, device, base)
            isnothing(_step_value(cache, inputs, family, t, output, mode, name, base)) && continue
            column = lookup[uuid]
            push!(entries, _StateEntry{T, V}(name, column, inputs, get(first_of, column, 0), nothing))
            haskey(first_of, column) || (first_of[column] = length(entries))
        end
        all_covered = length(entries) == length(PSI.get_component_names(attributes))
        return (all_covered, entries)
    end
    return result[1]::Bool, result[2]::Vector{_StateEntry{T, V}}
end

function _update_state_dependent_parameter!(
        model, param_container, param::P, ::Type{T}, family, series, state, entries::Vector{_StateEntry{T, V}},
    ) where {P, T, V}
    container = PSI.get_optimization_container(model)
    array = PSI.get_parameter_array(param_container)
    data = PSI.get_parameter_array_data(param_container)
    axes_ = PSI.lookup_additional_axes(array)
    t = PSI.get_current_time(model)
    base = PSI.get_base_power(container)
    cache = _closed_loop_cache!(model, t)
    output, mode = _solved_output(state, T), _solved_mode!(cache, state, T)
    for entry in entries
        value = _step_value(cache, entry.inputs, family, t, output, mode, entry.name, base)::V
        entry.last = value
        if entry.leader != 0
            leader = entries[entry.leader]
            leader.last == value || throw(
                ArgumentError(
                    "closed-loop run: \"$(entry.name)\" and \"$(leader.name)\" share the series behind $(series), so their state-dependent values cannot differ.",
                ),
            )
            continue
        end
        unwrapped = _psi_unwrap_for_param(param, value, axes_)
        all(isfinite, unwrapped) || throw(ArgumentError("closed-loop run: the $(series) value of \"$(entry.name)\" at $t is not finite."))
        _psi_set_param_value_at!(data, unwrapped, entry.column, 1)
    end
    return
end
