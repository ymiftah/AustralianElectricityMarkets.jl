# The long-format (`DateTime`, `name`, `value`) frame of each of `keys`: solved values of a model,
# realized values of a simulation's decision problem.
function _read_variable_frames(results::PSI.OptimizationProblemResults, keys)
    return Dict(key => PSI.read_variable(results, key) for key in keys)
end
function _read_variable_frames(results::PSI.SimulationProblemResults, keys)
    isempty(keys) && return Dict{PSI.VariableKey, DataFrame}()
    names = Dict(key => IS.Optimization.encode_key_as_string(key) for key in keys)
    vals = PSI.read_realized_variables(results, collect(values(names)))
    return Dict(key => vals[name] for (key, name) in names)
end


# Each dispatch variable's sign in net MW: generation (or discharge) minus charge.
const _DISPATCH_SIGNS = Dict(
    PSI.ActivePowerVariable => 1.0, PSI.ActivePowerOutVariable => 1.0, PSI.ActivePowerInVariable => -1.0,
)


# Long-format (`DateTime`, `name`, `value`) dual frame for one `ConstraintKey`: solved or realized.
_read_dual(results::PSI.OptimizationProblemResults, key) = PSI.read_dual(results, key)
function _read_dual(results::PSI.SimulationProblemResults, key)
    return only(values(PSI.read_realized_duals(results, [key])))
end


# Variable keys in `results` matching entry type `T` (and component type `C` when given).
function _variable_keys_of(results, ::Type{T}, C::Union{Nothing, Type} = nothing) where {T}
    return [
        k for k in PSI.list_variable_keys(results)
            if IS.Optimization.get_entry_type(k) == T &&
            (isnothing(C) || IS.Optimization.get_component_type(k) == C)
    ]
end


# The long-format (`DateTime`, `name`, `value`) frame of each generic constraint's dual, by constraint name.
function _constraint_dual_frames(results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, key)
    frame = _read_dual(results, key)
    return Dict{String, DataFrame}(String(k.name) => DataFrame(g; copycols = false) for (k, g) in pairs(groupby(frame, :name)))
end
