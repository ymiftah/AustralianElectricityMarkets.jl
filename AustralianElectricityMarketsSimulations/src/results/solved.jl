# PSI ignores a failed dual LP and leaves the duals NaN, so check them before reporting prices.
function _check_prices_finite(prices::DataFrame)
    bad = prices[.!isfinite.(prices.ROP), :]
    isempty(bad) || throw(
        NEMDispatchError(
            "Interval $(minimum(bad.SETTLEMENTDATE)) has non-finite regional price duals; the dual pass failed.",
        ),
    )
    return
end


"""
    read_solved_prices(results, sys::PSY.System; resolution = nothing) -> DataFrame

Reads solved regional prices in `\$/MWh` from the `CopperPlateBalanceConstraint` duals of
`results`, one row per region and interval. Throws an error if any regional price dual is not
finite.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a
  simulation (its realized duals).
- `sys`: the `System` the model was built from.
- `resolution`: interval length converting per-interval duals to `\$/MWh`; defaults to the
  resolution recorded on `results`, or [`DISPATCH_INTERVAL`](@ref) for a single-interval solve that
  records none.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID` and `ROP`, matching the `prices` table of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval).
"""
function read_solved_prices(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System;
        resolution::Union{Nothing, Dates.Period} = nothing,
    )
    resolution = something(resolution, PSI.get_resolution(results), DISPATCH_INTERVAL)
    scale = PSY.get_base_power(sys) * interval_hours(resolution)
    prices = @chain _read_balance_duals(results) begin
        select(:DateTime => :SETTLEMENTDATE, :name => :REGIONID, :value => ByRow(v -> v / scale) => :ROP)
    end
    _check_prices_finite(prices)
    return prices
end


"""
    read_solved_fcas_prices(results, sys::PSY.System; resolution = nothing) -> DataFrame

Aggregates [`NEMConstraintLimit`](@ref) duals in `\$/MWh` into regional FCAS prices by summing
duals across built [`GenericConstraint`](@ref)s whose [`get_fcas_requirements`](@ref) match each
`(region, service)` pair, each dual taken once: the regional FCAS terms of these constraints have a factor of 1, as
NEMDE requires, and [`check_fcas_requirement_factors`](@ref) refuses a build otherwise. Duals keep solver sign (non-negative for binding `>=`, non-positive for
`<=`); warns if a constraint with FCAS requirements has no recorded dual.

# Arguments
- `results`: `PSI.OptimizationProblemResults` or `PSI.SimulationProblemResults` recording
  `NEMConstraintLimit` duals.
- `sys`: the `System` the model was built from.
- `resolution`: interval length converting per-interval duals to `\$/MWh`; defaults to the
  resolution recorded on `results` (required when unset, such as single-interval solves).

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `BIDTYPE` and `ROP`, matching the FCAS prices of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval).
"""
function read_solved_fcas_prices(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System;
        resolution::Union{Nothing, Dates.Period} = nothing,
    )
    resolution = something(resolution, PSI.get_resolution(results), Some(nothing))
    isnothing(resolution) && throw(
        ArgumentError(
            "read_solved_fcas_prices: `results` do not record a resolution (a single-interval model), so pass `resolution` explicitly.",
        ),
    )
    dual_keys = [k for k in PSI.list_dual_keys(results) if IS.Optimization.get_entry_type(k) == NEMConstraintLimit]
    inv_scale = 1.0 / (PSY.get_base_power(sys) * interval_hours(resolution))
    prices = Dict{Tuple{String, BidType}, Tuple{Vector{DateTime}, Vector{Float64}}}()
    constrained = [gc for gc in PSY.get_components(GenericConstraint, sys) if !isempty(get_fcas_requirements(gc))]
    duals = isempty(dual_keys) ? Dict{String, DataFrame}() : _constraint_dual_frames(results, only(dual_keys))
    unrecorded = [PSY.get_name(gc) for gc in constrained if !haskey(duals, PSY.get_name(gc))]
    recorded = [gc for gc in constrained if haskey(duals, PSY.get_name(gc))]
    for gc in recorded
        dual = duals[PSY.get_name(gc)]
        stamps = dual.DateTime::AbstractVector{DateTime}
        vals = dual.value::AbstractVector{Float64}
        for req in get_fcas_requirements(gc)
            id = (get_region(req), get_service(req))
            if haskey(prices, id)
                prices[id][2] .+= vals .* inv_scale
            else
                prices[id] = (Vector{DateTime}(stamps), vals .* inv_scale)
            end
        end
    end
    isempty(unrecorded) || isempty(dual_keys) || @warn(
        "read_solved_fcas_prices: $(length(unrecorded)) GenericConstraint(s) with FCAS requirements " *
            "have no NEMConstraintLimit dual and are left out: $(join(first(sort!(unrecorded), 5), ", "))" *
            (length(unrecorded) > 5 ? ", ..." : ".")
    )
    out_stamps = DateTime[]
    out_regions = String[]
    out_services = BidType[]
    out_rops = Float64[]
    for ((region, service), (stamps, rops)) in sort!(collect(prices); by = p -> (p[1][1], string(p[1][2])))
        append!(out_stamps, stamps)
        append!(out_regions, fill(region, length(stamps)))
        append!(out_services, fill(service, length(stamps)))
        append!(out_rops, rops)
    end
    return DataFrame(; SETTLEMENTDATE = out_stamps, REGIONID = out_regions, BIDTYPE = out_services, ROP = out_rops)
end


"""
    read_solved_interval(results, sys::PSY.System) -> NamedTuple

Reads the solved prices, unit dispatch, interconnector flows and losses, and FCAS prices over
every interval of `results`, using the column schema of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval). Solved
prices contain `ROP` only (no `RRP`).

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a
  simulation (its realized values).
- `sys`: the `System` the model was built from.

# Returns
A named tuple of `DataFrame`s:
- `prices`: `SETTLEMENTDATE`, `REGIONID`, `ROP`, from [`read_solved_prices`](@ref).
- `dispatch`: `SETTLEMENTDATE`, `DUID`, `TOTALCLEARED`, the net MW of each unit.
- `interconnectors`: `SETTLEMENTDATE`, `INTERCONNECTORID`, `MWFLOW`, `MWLOSSES`; empty when no
  `FlowActivePowerVariable` for `PSY.AreaInterchange` is present, with `MWLOSSES` `missing` when
  no `InterconnectorLossVariable` is present.
- `fcas_prices`: `SETTLEMENTDATE`, `REGIONID`, `BIDTYPE`, `ROP`, from
  [`read_solved_fcas_prices`](@ref).

Throws when a regional price is not finite.
"""
function read_solved_interval(results, sys::PSY.System)
    keys_of(T, C) = [
        k for k in PSI.list_variable_keys(results)
            if PSI.IS.Optimization.get_entry_type(k) == T &&
            (isnothing(C) || PSI.IS.Optimization.get_component_type(k) == C)
    ]
    flow_keys = keys_of(PSI.FlowActivePowerVariable, PSY.AreaInterchange)
    loss_keys = keys_of(InterconnectorLossVariable, PSY.AreaInterchange)
    interchange_keys = [flow_keys; loss_keys]
    dispatch_keys = PSI.VariableKey[k for T in keys(_DISPATCH_SIGNS) for k in keys_of(T, nothing)]
    frames = _read_variable_frames(results, [dispatch_keys; interchange_keys])

    resolution = something(PSI.get_resolution(results), DISPATCH_INTERVAL)
    prices = read_solved_prices(results, sys; resolution)
    signed = [transform(frames[k], :value => (v -> _DISPATCH_SIGNS[PSI.IS.Optimization.get_entry_type(k)] .* v) => :value) for k in dispatch_keys]
    dispatch = @chain reduce(vcat, signed; init = DataFrame(DateTime = DateTime[], name = String[], value = Float64[])) begin
        groupby([:DateTime, :name])
        combine(:value => sum => :TOTALCLEARED)
        rename(:DateTime => :SETTLEMENTDATE, :name => :DUID)
    end
    interconnectors = if isempty(flow_keys)
        DataFrame(SETTLEMENTDATE = DateTime[], INTERCONNECTORID = String[], MWFLOW = Float64[], MWLOSSES = Union{Missing, Float64}[])
    else
        flow = rename(frames[only(flow_keys)], :value => :MWFLOW)
        loss = if isempty(loss_keys)
            DataFrame(DateTime = DateTime[], name = String[], MWLOSSES = Union{Missing, Float64}[])
        else
            rename(frames[only(loss_keys)], :value => :MWLOSSES)
        end
        @chain flow begin
            leftjoin(loss; on = [:DateTime, :name])
            rename(:DateTime => :SETTLEMENTDATE, :name => :INTERCONNECTORID)
        end
    end
    fcas_prices = read_solved_fcas_prices(results, sys; resolution)
    return (; prices, dispatch, interconnectors, fcas_prices)
end
