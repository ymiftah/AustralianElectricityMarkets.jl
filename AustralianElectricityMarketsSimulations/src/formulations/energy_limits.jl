function PSI.convert_result_to_natural_units(::Type{EnergyLimitTimeSeriesParameter})
    return true
end

const _ENERGY_LIMIT_SPECS = Dict(
    "energy_limit|max_avail" => (param = EnergyLimitTimeSeriesParameter, param_meta = "max_avail", row_meta = "max_avail", lower = false),
    "energy_limit|uigf" => (param = EnergyLimitTimeSeriesParameter, param_meta = "uigf", row_meta = "uigf", lower = false),
    "energy_limit|max_avail_out" => (param = PSI.ActivePowerOutTimeSeriesParameter, param_meta = "", row_meta = "max_avail_out", lower = false),
    "energy_limit|max_avail_in" => (param = PSI.ActivePowerInTimeSeriesParameter, param_meta = "", row_meta = "max_avail_in", lower = true),
)

function _semi_scheduled_devices(devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}}) where {T}
    return T[d for d in devices if is_semi_scheduled(d)]
end

"""
    _add_energy_limit_rows!(container, meta, U, devices, model, network_model)

Adds the energy limit rows of `meta` for each device and interval, a [`NEMUnitConstraint`](@ref)
row under the variant's row meta. Each relaxes `U` with its non-negative [`NEMUnitSlack`](@ref)
before applying its live time-series limit.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `meta`: the `NEMUnitSlack` key meta (one of `"energy_limit|max_avail"`, `"energy_limit|uigf"`,
  `"energy_limit|max_avail_out"`, `"energy_limit|max_avail_in"`).
- `U`: the `PSI.VariableType` of the dispatch the row bounds.
- `devices`: the devices of `model`.
- `model`: the `PSI.DeviceModel` with an [`AbstractNEMDispatch`](@ref) formulation.
- `network_model`: the `PSI.NetworkModel` of the build.

# Returns
`nothing`.
"""
function _add_energy_limit_rows!(
        container::PSI.OptimizationContainer, meta::AbstractString, ::Type{U},
        devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}},
        ::PSI.DeviceModel{T, D}, ::PSI.NetworkModel{<:PM.AbstractPowerModel},
    ) where {U <: PSI.VariableType, T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    isempty(devices) && return
    spec = _ENERGY_LIMIT_SPECS[meta]
    names = PSY.get_name.(collect(devices))
    steps = PSI.get_time_steps(container)
    limit, covered = _ts_parameter_accessor(container, spec.param, T, spec.param_meta)
    _require_coverage(names, "missing energy-limit series", _SETTER_REMEDY, covered)
    power = PSI.get_variable(container, U(), T)
    slack = PSI.get_variable(container, NEMUnitSlack(), T, meta)
    rows = PSI.add_constraints_container!(container, NEMUnitConstraint(), T, names, steps; meta = spec.row_meta)
    jm = PSI.get_jump_model(container)
    for name in names, t in steps
        rows[name, t] = spec.lower ?
            JuMP.@constraint(jm, -power[name, t] + slack[name, t] >= -limit(name, t)) :
            JuMP.@constraint(jm, power[name, t] - slack[name, t] <= limit(name, t))
    end
    return
end
