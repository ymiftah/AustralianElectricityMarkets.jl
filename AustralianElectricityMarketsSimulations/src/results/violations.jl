"MW of slack below which a constraint row counts as satisfied."
const _VIOLATION_TOLERANCE_MW = 1.0e-6


# The slack families keyed by their own variable type, as `slack variable type => (family, direction)`. `direction` is
# `"up"` for a slack that relaxes a `<=` row and `"down"` for one that relaxes a `>=` row.
const _VIOLATION_FAMILIES = Dict{DataType, Tuple{String, String}}(
    GenericConstraintSlackUp => ("generic_constraint", "up"),
    GenericConstraintSlackDown => ("generic_constraint", "down"),
    PSI.SystemBalanceSlackUp => ("area_balance", "up"),
    PSI.SystemBalanceSlackDown => ("area_balance", "down"),
)

# The slack types whose keys carry a variant meta, read by the `_violation_kind` methods.
const _META_SLACK_TYPES = (NEMUnitSlack, MNSPSlack, InterconnectorFlowSlack, FCASSlack, AreaBalanceSlack)

const _MNSP_VIOLATION_FAMILIES = Dict(
    "max_avail" => ("mnsp_max_avail", "up"),
    "offer" => ("mnsp_offer", "up"),
    "ramp|up" => ("mnsp_ramp", "up"),
    "ramp|down" => ("mnsp_ramp", "down"),
    "fixed_load|surplus" => ("mnsp_fixed_load", "up"),
    "fixed_load|deficit" => ("mnsp_fixed_load", "down"),
    "losses|surplus" => ("mnsp_losses", "up"),
    "losses|deficit" => ("mnsp_losses", "down"),
)

const _FCAS_VIOLATION_FAMILIES = Dict(
    "joint_capacity" => ("fcas_enablement", "up"),
    "joint_ramping" => ("fcas_joint_ramping", "up"),
    "max_avail" => ("fcas_max_avail", "up"),
    "bdu_ramping" => ("fcas_bdu_ramping", "up"),
)

# Splits an `MNSPSlack` meta into `(variant_head, link)`; the ramp and losses metas have an empty link.
function _split_mnsp_slack_meta(meta::AbstractString)
    for dir in MNSP_DIRECTIONS
        suffix = "|$dir"
        endswith(meta, suffix) && return String(chop(meta; tail = length(suffix))), dir
    end
    return String(meta), ""
end

function _violation_kind(::Dict, ::Type{NEMUnitSlack}, meta::AbstractString)
    spec = _nem_unit_slack_spec(meta)
    return spec.family, spec.direction
end

function _violation_kind(::Dict, ::Type{MNSPSlack}, meta::AbstractString)
    head, _ = _split_mnsp_slack_meta(meta)
    kind = get(_MNSP_VIOLATION_FAMILIES, head, nothing)
    isnothing(kind) && throw(ArgumentError("an MNSPSlack has no variant named \"$meta\""))
    return kind
end

function _violation_kind(::Dict, ::Type{FCASSlack}, meta::AbstractString)
    head = first(split(meta, '|'; limit = 2))
    kind = get(_FCAS_VIOLATION_FAMILIES, head, nothing)
    isnothing(kind) && throw(ArgumentError("an FCASSlack has no variant named \"$head\""))
    return kind
end

function _violation_kind(::Dict, ::Type{InterconnectorFlowSlack}, meta::AbstractString)
    meta == "surplus" && return ("interconnector_flow", "up")
    meta == "deficit" && return ("interconnector_flow", "down")
    throw(ArgumentError("an InterconnectorFlowSlack has no variant named \"$meta\""))
end

function _violation_kind(::Dict, ::Type{AreaBalanceSlack}, meta::AbstractString)
    return meta == AREA_BALANCE_DEFICIT ? ("area_balance", "up") : ("area_balance", "down")
end
_violation_kind(kinds::Dict, type::Type, ::AbstractString) = kinds[type]

function _violation_direction(::PSY.System, ::Type, ::AbstractString, ::AbstractString, default::AbstractString)
    return default
end

function _violation_direction(::PSY.System, ::Type{MNSPSlack}, meta::AbstractString, ::AbstractString, default::AbstractString)
    head, link = _split_mnsp_slack_meta(meta)
    isempty(link) && return default
    return startswith(head, "fixed_load|") ? "$(link)_$default" : link
end

function _violation_direction(sys::PSY.System, ::Type{FCASSlack}, meta::AbstractString, name::AbstractString, default::AbstractString)
    head, row = split(meta, '|'; limit = 2)
    head == "joint_capacity" && return endswith(row, "_lower") ? "down" : "up"
    if head == "joint_ramping"
        svc = _required_component(FCASService, sys, row)
        device = _required_component(PSY.Device, sys, name)
        return get_bid_type(svc) == fcas_upper_regulation_service(device) ? "up" : "down"
    end
    return default
end


# The stamps at which `sys`'s generic constraint `name` is invoked.
function _invoked_stamps(sys::PSY.System, name::AbstractString)
    constraint = _required_component(GenericConstraint, sys, name)
    data = PSY.get_data(IS.get_time_series(constraint, _constraint_key(constraint, :invoked, NEM_CONSTRAINT_SERIES.invoked)))
    return Set(t for (t, v) in zip(PSY.TimeSeries.timestamp(data), PSY.TimeSeries.values(data)) if v != 0.0)
end


"""
    read_constraint_violations(results, sys::PSY.System) -> DataFrame

Reads every elastic slack above tolerance across all intervals of `results` (excluding tie-break
slacks), counting generic-constraint slacks only at intervals where the constraint is invoked.
Rows are sorted by `DateTime`, `family`, `name`, `variable` and `direction`.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a
  simulation (its realized values).
- `sys`: the `System` the model was built from.

# Returns
A `DataFrame` with columns `family`, `name`, `DateTime`, `MW`, `direction` and `variable` (PSI's
encoded variable key, suffixed with `"__<constraint>"` for generic constraints):
- `family`: one of `"energy_offer"`, `"energy_max_avail"`, `"energy_uigf"`, `"fixed_load"`,
  `"mnsp_max_avail"`, `"mnsp_offer"`, `"mnsp_ramp"`, `"mnsp_fixed_load"`, `"mnsp_losses"`, `"unit_ramp"`,
  `"fast_start_profile"`, `"interconnector_flow"`, `"fcas_max_avail"`, `"fcas_bdu_ramping"`,
  `"fcas_joint_ramping"`, `"fcas_enablement"`, `"generic_constraint"` and `"area_balance"`.
- `direction`: `"up"` (`<=` relaxation, or deficit for `"area_balance"`) or `"down"` (`>=`
  relaxation, or surplus for `"area_balance"`); `"forward"` or `"reverse"` for `"mnsp_max_avail"`
  and `"mnsp_offer"`; `"forward_up"`, `"forward_down"`, `"reverse_up"` or `"reverse_down"` for
  `"mnsp_fixed_load"`.
"""
function read_constraint_violations(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System,
    )
    is_slack(type) = type in _META_SLACK_TYPES || haskey(_VIOLATION_FAMILIES, type)
    rows = NamedTuple{
        (:family, :name, :DateTime, :MW, :direction, :variable),
        Tuple{String, String, DateTime, Float64, String, String},
    }[]
    slack_keys = [key for key in PSI.list_variable_keys(results) if is_slack(IS.Optimization.get_entry_type(key))]
    frames = _read_variable_frames(results, slack_keys)
    invoked = Dict{String, Set{DateTime}}()
    for key in slack_keys
        type = IS.Optimization.get_entry_type(key)
        kind = _violation_kind(_VIOLATION_FAMILIES, type, key.meta)
        family, default_dir = kind
        is_gc = family == "generic_constraint"
        base_variable = IS.Optimization.encode_key_as_string(key)
        df = frames[key]
        vals = df.value::AbstractVector{Float64}
        names = df.name
        stamps = df.DateTime
        for i in eachindex(vals)
            val = vals[i]
            val > _VIOLATION_TOLERANCE_MW || continue
            name = String(names[i])
            dt = stamps[i]
            is_gc && !(dt in get!(() -> _invoked_stamps(sys, name), invoked, name)) && continue
            direction = _violation_direction(sys, type, key.meta, name, default_dir)
            # One container holds every generic constraint; its rows name the constraint as the key's meta would.
            variable = is_gc ? "$(base_variable)__$(name)" : base_variable
            push!(rows, (; family, name, DateTime = dt, MW = val, direction, variable))
        end
    end
    out = DataFrame(rows)
    sort!(out, [:DateTime, :family, :name, :variable, :direction])
    return out
end
