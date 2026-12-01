# Validates a Market Price Cap override given as a settings entry.
function _checked_market_price_cap(rate)
    value = rate isa Real ? Float64(rate) : NaN
    isfinite(value) && value > 0.0 ||
        throw(ArgumentError("market_price_cap must be finite and strictly positive, got $rate."))
    return value
end


"""
    _add_mpc_penalty!(container, V, T, names, cvp_factor; meta, rate = nothing)

Prices the slack variables of the container keyed `(V, T, meta)` for `names` at `cvp_factor` times
the Market Price Cap per MW of one dispatch interval, as a constant of the invariant objective. The
cap is `rate` when given, else [`_container_market_price_cap`](@ref) at the container's initial time.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `V`, `T`, `meta`: the key of the slack variable container, indexed `[name, t]`, in system-base per-unit.
- `names`: the names of the slack container to price.
- `cvp_factor`: the AEMO CVP factor of the constraint the slack relaxes.
- `rate`: a Market Price Cap that replaces the dated one, or `nothing`.

# Returns
`nothing`.
"""
function _add_mpc_penalty!(
        container::PSI.OptimizationContainer, ::Type{V}, ::Type{T}, names, cvp_factor::Real;
        meta::String = IS.Optimization.CONTAINER_KEY_EMPTY_META, rate = nothing,
    ) where {V <: PSI.VariableType, T <: PSY.Component}
    fixed_rate = isnothing(rate) ? nothing : _checked_market_price_cap(rate)
    isempty(names) && return
    cap = isnothing(fixed_rate) ? _container_market_price_cap(container, PSI.get_initial_time(container)) : fixed_rate
    slack = PSI.get_variable(container, V(), T, meta)
    cost = PSI.get_base_power(container) * interval_cost_coefficient(cvp_factor, PSI.get_resolution(container)) * cap
    invariant = _invariant_objective(container)
    for name in names, t in PSI.get_time_steps(container)
        JuMP.add_to_expression!(invariant, cost, slack[name, t])
    end
    return
end


"""
    _container_market_price_cap(container, t::DateTime) -> Float64

Returns the `"market_price_cap"` entry from `PSI.get_ext(PSI.get_settings(container))`, or
[`financial_year_mpc`](@ref)`(t)` when unset.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `t`: the interval timestamp.

# Returns
A finite, strictly positive `\$/MWh` value. Throws `ArgumentError` if the override is invalid.
"""
function _container_market_price_cap(container::PSI.OptimizationContainer, t::DateTime)
    rate = get(PSI.get_ext(PSI.get_settings(container)), "market_price_cap", nothing)
    return _checked_market_price_cap(isnothing(rate) ? financial_year_mpc(t) : rate)
end


"""
    _resolved_market_price_cap(t::DateTime, market_price_cap = nothing) -> Float64

Returns `market_price_cap` when provided, or [`financial_year_mpc`](@ref)`(t)` when `nothing`.

# Arguments
- `t`: the first interval timestamp.
- `market_price_cap`: optional `\$/MWh` override, or `nothing`.

# Returns
A finite, strictly positive `\$/MWh` value. Throws `ArgumentError` if `market_price_cap` is invalid
or if `t`'s financial year is absent from `MARKET_PRICE_CAP_BY_FINANCIAL_YEAR` with no override.
"""
function _resolved_market_price_cap(t::DateTime, market_price_cap = nothing)
    isnothing(market_price_cap) && return financial_year_mpc(t)
    return _checked_market_price_cap(market_price_cap)
end


"""
    _area_balance_network_model(; duals = Vector{DataType}()) -> PSI.NetworkModel{PSI.AreaBalancePowerModel}

Creates a `PSI.NetworkModel{PSI.AreaBalancePowerModel}` with `use_slacks = true`.

# Arguments
- `duals`: dual constraint types to record on the network model.

# Returns
A `PSI.NetworkModel{PSI.AreaBalancePowerModel}`.
"""
function _area_balance_network_model(; duals = Vector{DataType}())
    return PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true, duals = duals)
end
