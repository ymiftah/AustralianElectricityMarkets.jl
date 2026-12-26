"MW added to a constraint's violation when the over-constrained dispatch re-run relaxes it."
const OCD_RELAXATION_MARGIN_MW = 0.01

"MW of slack above which the over-constrained dispatch re-run reads a constraint as violated."
const OCD_VIOLATION_TOLERANCE_MW = 1.0e-4

"The most over-constrained dispatch re-runs of one dispatch interval."
const OCD_MAX_RERUNS = 5

# The rows AEMO relaxes, network and FCAS constraints and interconnector limits, as
# `(slack type, component type, slack meta, constraint type, constraint meta, upper)`.
const _OCD_ROWS = (
    (GenericConstraintSlackUp, GenericConstraint, "", NEMConstraintLimit, "", true),
    (GenericConstraintSlackDown, GenericConstraint, "", NEMConstraintLimit, "", false),
    (InterconnectorFlowSlack, PSY.AreaInterchange, "surplus", PSI.FlowLimitConstraint, "ub", true),
    (InterconnectorFlowSlack, PSY.AreaInterchange, "deficit", PSI.FlowLimitConstraint, "lb", false),
)

_relaxed_set(set::JuMP.MOI.LessThan, by::Float64) = JuMP.MOI.LessThan(set.upper + by)
_relaxed_set(set::JuMP.MOI.GreaterThan, by::Float64) = JuMP.MOI.GreaterThan(set.lower - by)

# One violated row: its constraint, whether its upper side is violated, and the violation in per-unit.
struct _OCDViolation
    name::String
    constraint::JuMP.ConstraintRef
    upper::Bool
    violation::Float64
end

function _relaxed_set(row::_OCDViolation, by::Float64)
    set = JuMP.MOI.get(JuMP.owner_model(row.constraint), JuMP.MOI.ConstraintSet(), row.constraint)
    set isa JuMP.MOI.Interval || return _relaxed_set(set, by)
    return row.upper ? JuMP.MOI.Interval(set.lower, set.upper + by) : JuMP.MOI.Interval(set.lower - by, set.upper)
end

function _collect_ocd_violations!(
        rows::Vector{_OCDViolation}, slack, constraints, base_power::Float64, upper::Bool,
    )
    for name in axes(slack, 1), t in axes(slack, 2)
        value = Float64(slack[name, t])
        value * base_power > OCD_VIOLATION_TOLERANCE_MW || continue
        push!(rows, _OCDViolation(String(name), constraints[name, t], upper, value))
    end
    return
end

"""
    _ocd_violations(container) -> Vector{_OCDViolation}

The network, FCAS and interconnector rows of `container` that its last solution violates by more than
[`OCD_VIOLATION_TOLERANCE_MW`](@ref).
"""
function _ocd_violations(container::PSI.OptimizationContainer)
    base_power = PSI.get_base_power(container)
    rows = _OCDViolation[]
    for (slack_type, component, slack_meta, constraint_type, constraint_meta, upper) in _OCD_ROWS
        PSI.has_container_key(container, slack_type, component, slack_meta) || continue
        slack = _solved_values(container, PSI.VariableKey(slack_type, component, slack_meta))
        constraints = PSI.get_constraint(container, constraint_type(), component, constraint_meta)
        _collect_ocd_violations!(rows, slack, constraints, base_power, upper)
    end
    return rows
end

function _energy_at_limit(energy, scale::Float64, cap::Float64, floor::Float64)
    return any(v -> v / scale >= cap || v / scale <= floor, energy.data)
end

function _fcas_at_cap(fcas, sys::PSY.System, scale::Float64, cap::Float64)
    any(!iszero, fcas.data) || return false
    prices = Dict{Tuple{String, BidType, Int}, Float64}()
    for name in axes(fcas, 1), t in axes(fcas, 2)
        dual = fcas[name, t]
        iszero(dual) && continue
        for requirement in get_fcas_requirements(_required_component(GenericConstraint, sys, name))
            id = (get_region(requirement), get_service(requirement), t)
            prices[id] = get(prices, id, 0.0) + dual / scale
        end
    end
    return any(>=(cap), values(prices))
end

"""
    _ocd_priced(container, sys) -> Bool

Whether the duals of `container` hold an energy price at or beyond the Market Price Cap or the market
floor price, or an FCAS price at or above the cap: the price conditions of AEMO's over-constrained
dispatch re-run.
"""
function _ocd_priced(container::PSI.OptimizationContainer, sys::PSY.System)
    duals = PSI.get_duals(container)
    scale = PSI.get_base_power(container) * interval_hours(PSI.get_resolution(container))
    # Prices are read off an optimal basis, so one at the cap can sit a rounding error below it.
    cap = _container_market_price_cap(container, PSI.get_initial_time(container)) * (1.0 - 1.0e-9)
    floor = MARKET_PRICE_FLOOR * (1.0 - 1.0e-9)
    energy = get(duals, PSI.ConstraintKey(PSI.CopperPlateBalanceConstraint, PSY.Area), nothing)
    !isnothing(energy) && _energy_at_limit(energy, scale, cap, floor) && return true
    fcas = get(duals, PSI.ConstraintKey(NEMConstraintLimit, GenericConstraint), nothing)
    return !isnothing(fcas) && _fcas_at_cap(fcas, sys, scale, cap)
end

"""
    _run_ocd!(model, integers)

Runs AEMO's over-constrained dispatch (OCD) re-run on the solved `model`, when its last solution
violates a network constraint, an FCAS constraint or an interconnector limit and an energy or FCAS price
reached the Market Price Cap or an energy price the market floor price. Each violated row is relaxed by
its violation plus [`OCD_RELAXATION_MARGIN_MW`](@ref) and the interval is solved again, up to
[`OCD_MAX_RERUNS`](@ref) times. The dispatch of `model` stays that of the first solve; the prices become
those of the re-run that resolves the condition, or stay unchanged with a warning when none does.

# Arguments
- `model`: the solved NEM dispatch `PSI.DecisionModel`.
- `integers`: the integer variables of the model, from `_integer_variables`.

# Returns
`nothing`.
"""
function _run_ocd!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, integers)
    container = PSI.get_optimization_container(model)
    ext = PSI.get_ext(PSI.get_settings(container))
    # Commitment precedes the pricing run and is never re-run.
    (get(ext, "ocd_rerun", true) && get(ext, "fast_start_run", "") != "commitment") || return
    sys = PSI.get_system(model)
    _ocd_priced(container, sys) || return
    violated = _ocd_violations(container)
    isempty(violated) && return

    label = "Over-constrained dispatch at $(PSI.get_current_timestamp(model))"
    base_power = PSI.get_base_power(container)
    jump_model = PSI.get_jump_model(container)
    MOI = JuMP.MOI
    outcome = _DispatchOutcome(container)
    original_sets = Dict{JuMP.ConstraintRef, MOI.AbstractSet}()
    relaxed_mw = Dict{String, Float64}()
    resolved = false
    try
        for _ in 1:OCD_MAX_RERUNS
            for row in violated
                get!(() -> MOI.get(jump_model, MOI.ConstraintSet(), row.constraint), original_sets, row.constraint)
                by = row.violation + OCD_RELAXATION_MARGIN_MW / base_power
                MOI.set(jump_model, MOI.ConstraintSet(), row.constraint, _relaxed_set(row, by))
                relaxed_mw[row.name] = get(relaxed_mw, row.name, 0.0) + by * base_power
            end
            _clear_primal_cache!(container)
            status = PSI.solve_impl!(container, sys)
            (_restore_integers!(integers) || status != PSI.RunStatus.SUCCESSFULLY_FINALIZED) && break
            resolved = !_ocd_priced(container, sys)
            if !resolved
                violated = _ocd_violations(container)
                resolved = isempty(violated)
            end
            resolved && break
        end
    finally
        _restore_integers!(integers)
        for (constraint, set) in original_sets
            MOI.set(jump_model, MOI.ConstraintSet(), constraint, set)
        end
        _restore_dispatch!(container, outcome; prices = !resolved)
    end

    rows = join(("$name by $(round(mw; digits = 3)) MW" for (name, mw) in sort!(collect(relaxed_mw))), ", ")
    if resolved
        @info "$label: prices are from a re-run that relaxed $rows"
    else
        @warn "$label: re-runs that relaxed $rows did not resolve it, prices are from the original run"
    end
    return
end
