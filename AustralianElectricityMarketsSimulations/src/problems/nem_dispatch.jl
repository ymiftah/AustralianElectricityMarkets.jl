"""
    AbstractNEMDispatchProblem <: PSI.DefaultDecisionProblem

The PSI decision problems of a NEM dispatch interval. The concrete problem type selects the run
mode: [`NEMDispatchProblem`](@ref) runs each interval from AEMO's observed state, and
[`NEMClosedLoopDispatchProblem`](@ref) from the previous solved interval.
"""
abstract type AbstractNEMDispatchProblem <: PSI.DefaultDecisionProblem end

"""
    NEMDispatchProblem <: AbstractNEMDispatchProblem

The open-loop NEM dispatch problem: every interval starts from AEMO's observed initial MW and MNSP
flows. Building it checks the template against the system and prices the area-balance slacks and every
penalty at the Market Price Cap, resolved from the model's initial time unless the model sets one.
"""
struct NEMDispatchProblem <: AbstractNEMDispatchProblem end

"""
    NEMClosedLoopDispatchProblem <: AbstractNEMDispatchProblem

Closed-loop NEM dispatch problem: the first interval starts from AEMO's observed state and each
subsequent `Simulation` interval starts from the previous solved output via
[`NEMInitialPower`](@ref) and [`NEMInitialFlow`](@ref), and each fast-start unit in the dispatch mode it
ended that interval in ([`FastStartEndMode`](@ref), [`FastStartEndTime`](@ref)). State-dependent inputs
(battery ramp rates, fixed loadings, effective FCAS offers and regulation ramping limits) are recomputed
each step.
"""
struct NEMClosedLoopDispatchProblem <: AbstractNEMDispatchProblem end

"""
    NEMDispatchError <: Exception

Exception thrown when a NEM dispatch model fails to build, solve, or produce finite prices.

# Fields
- `msg::String`: description of the failure.
"""
struct NEMDispatchError <: Exception
    msg::String
end

function Base.showerror(io::IO, err::NEMDispatchError)
    print(io, "NEMDispatchError: ", err.msg)
    return
end

const _FIXED_TIME_SETTINGS = (:horizon, :interval, :resolution)

"""
    PSI.DecisionModel{M}(template, sys, jump_model = nothing; name = "dispatch", market_price_cap = nothing, fast_start_run = nothing, area_balance_slacks = true, ocd_rerun = true, kwargs...) where {M <: AbstractNEMDispatchProblem} -> PSI.DecisionModel{M}

Constructs a single-interval NEM dispatch model of `template` on `sys` with horizon, resolution
and interval fixed to one dispatch interval. Extra keyword arguments are forwarded to
`PSI.Settings` (for example `optimizer` and `initial_time`). `warm_start` defaults to `false`, so the
linear program that prices a model with integer variables is solved without primal starts.

# Arguments
- `template`: a `PSI.ProblemTemplate`, e.g. [`template_nemde`](@ref)`()`.
- `sys`: the `PSY.System` validated when the model is built.
- `jump_model`: optional `JuMP.Model` to build into, or `nothing`.
- `name`: decision problem name used to retrieve results.
- `market_price_cap`: override Market Price Cap in `\$/MWh`, or `nothing` to resolve by date.
- `fast_start_run`: `:commitment` or `:dispatch` for NEMDE's two-run fast-start dispatch (see
  [`nem_dispatch_sequence`](@ref)), or `nothing` for a single run.
- `area_balance_slacks`: when `true` and `AreaBalancePowerModel` is used, replaces PSI's balance
  slacks with [`AreaBalanceSlack`](@ref) priced at the Market Price Cap.
- `ocd_rerun`: whether an over-constrained interval takes its prices from AEMO's over-constrained dispatch
  re-run. The `:commitment` run is never re-run.
- `kwargs...`: keyword arguments for `PSI.Settings`; passing `ext`, `horizon`, `interval`,
  `resolution` or `check_numerical_bounds = true` throws `ArgumentError`.

# Returns
A `PSI.DecisionModel{M}`. Throws `ArgumentError` on invalid `market_price_cap` or
`fast_start_run`.
"""
function PSI.DecisionModel{M}(
        template::PSI.AbstractProblemTemplate, sys::PSY.System, jump_model::Union{Nothing, JuMP.Model} = nothing;
        name = "dispatch", market_price_cap = nothing, fast_start_run::Union{Nothing, Symbol} = nothing,
        area_balance_slacks::Bool = true, ocd_rerun::Bool = true, kwargs...,
    ) where {M <: AbstractNEMDispatchProblem}
    haskey(kwargs, :ext) &&
        throw(ArgumentError("DecisionModel{$M}: `ext` is reserved for NEM dispatch settings; pass the Market Price Cap with `market_price_cap`"))
    for kw in _FIXED_TIME_SETTINGS
        haskey(kwargs, kw) && throw(
            ArgumentError("DecisionModel{$M}: `$kw` is fixed at one dispatch interval and cannot be given"),
        )
    end
    # PSI's check reads the infinite bounds of free and one-sided rows as numerical scales.
    get(kwargs, :check_numerical_bounds, false) && throw(
        ArgumentError("DecisionModel{$M}: `check_numerical_bounds` is not supported, the model has rows with infinite bounds"),
    )
    ext = Dict{String, Any}(
        "closed_loop" => M <: NEMClosedLoopDispatchProblem,
        "area_balance_slacks" => area_balance_slacks,
        "ocd_rerun" => ocd_rerun,
    )
    isnothing(market_price_cap) || (ext["market_price_cap_override"] = _checked_market_price_cap(market_price_cap))
    if !isnothing(fast_start_run)
        run = String(fast_start_run)
        run in _FAST_START_RUNS ||
            throw(ArgumentError("DecisionModel{$M}: `fast_start_run` is :commitment, :dispatch or nothing, got :$run"))
        ext["fast_start_run"] = run
    end
    settings = PSI.Settings(
        sys; horizon = DISPATCH_INTERVAL, resolution = DISPATCH_INTERVAL, interval = DISPATCH_INTERVAL, ext = ext,
        check_numerical_bounds = false, warm_start = false, kwargs...,
    )
    return PSI.DecisionModel{M}(template, sys, settings, jump_model; name = name)
end

"""
    PSI.validate_template(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})

Validates `model`'s template against its system before building, resolving the Market Price Cap,
running [`check_template_against_sys`](@ref), [`check_fcas_services`](@ref),
[`check_fcas_requirement_factors`](@ref) and [`check_dispatch_envelope`](@ref), and pruning skipped `GenericConstraint` models on the model's
copy of the template. Also verifies that the system has forecasts and unchanged availability
since `nem_system`.

# Arguments
- `model`: the NEM dispatch `PSI.DecisionModel` being built.

# Returns
`nothing`. Throws `ArgumentError` if any validation check fails or no Market Price Cap is
published for the model's initial time.
"""
function PSI.validate_template(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    sys = PSI.get_system(model)
    PSY.get_time_series_counts(sys).forecast_count > 0 || throw(
        ArgumentError(
            "validate_template: the system has no forecasts; build sys with nem_system(db, NEMDEConfiguration(); date_range)",
        ),
    )
    AustralianElectricityMarkets.check_nemde_availability(sys)
    template = PSI.get_template(model)
    ext = PSI.get_ext(PSI.get_settings(model))
    t = PSI.get_initial_time(model)
    t = t == PSI.UNSET_INI_TIME ? PSY.get_forecast_initial_timestamp(sys) : t
    cap = _resolved_market_price_cap(t, get(ext, "market_price_cap_override", nothing))
    ext["market_price_cap"] = cap
    lookup = _ConstraintComponentLookup(sys)
    _build_stage_state(PSI.get_optimization_container(model)).component_lookup = lookup
    _check_excluded_constraints(sys, template)
    check_template_against_sys(template, sys)
    check_fcas_services(template, sys; lookup)
    facts = _template_fact_rows(sys, template; lookup)
    _check_blocked_constraints(_blocked_constraints(sys, template; facts))
    _prune_generic_constraint_models!(template, Set(r.constraint for r in facts))
    check_fcas_requirement_factors(template, sys)
    check_dispatch_envelope(template, sys)
    PSI.validate_template_impl!(model)
    return
end


"""
    PSI.build_model!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})

Builds `model` via stock `PowerSimulations.build_model!` and drops transient build-stage scratch
state afterwards so build-only component lookups and staged parameter rows are not retained across
simulation steps.

# Returns
`nothing`.
"""
function PSI.build_model!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    try
        invoke(PSI.build_model!, Tuple{PSI.DecisionModel{<:PSI.DefaultDecisionProblem}}, model)
    finally
        _clear_build_stage!(PSI.get_optimization_container(model))
    end
    return
end


# Deletes the per-name `GenericConstraint` service models of `template` named in `names`.
function _prune_generic_constraint_models!(template::PSI.ProblemTemplate, names::Set{String})
    services = PSI.get_service_models(template)
    for (key, model) in collect(services)
        PSI.get_component_type(model) == GenericConstraint && first(key) in names && delete!(services, key)
    end
    return
end
