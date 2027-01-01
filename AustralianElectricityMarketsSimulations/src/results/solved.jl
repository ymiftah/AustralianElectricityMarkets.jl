# PSI ignores a failed dual LP and leaves the duals NaN, so check them before reporting prices.
function _check_prices_finite(prices::DataFrame; label::AbstractString = "regional price")
    bad = prices[.!isfinite.(prices.ROP), :]
    isempty(bad) || throw(
        NEMDispatchError(
            "Interval $(minimum(bad.SETTLEMENTDATE)) has non-finite $label duals; the dual pass failed.",
        ),
    )
    return
end


# The regulated interconnectors of `results` at each interval, as the price scaling reads them. A lossless run
# scales by a factor of one, and a run without interchange has no links.
function _price_scaling_links(results, sys::PSY.System)
    flow_key = _interchange_key(results, PSI.FlowActivePowerVariable)
    isnothing(flow_key) && return Dict{DateTime, Vector{PriceScalingLink}}()
    loss_key = _interchange_key(results, InterconnectorLossVariable)
    frames = _read_variable_frames(results, isnothing(loss_key) ? [flow_key] : [flow_key, loss_key])
    regulated = DataFrame(name = String[], from_region = String[], to_region = String[], from_region_loss_share = Float64[])
    for d in PSY.get_components(PSY.AreaInterchange, sys)
        (_is_registered_mnsp(d) || _has_mnsp_offers(d)) && continue
        models = PSY.get_supplemental_attributes(InterconnectorLossModel, d)::Vector{InterconnectorLossModel}
        share = isempty(models) ? 1.0 : only(models).from_region_loss_share
        push!(regulated, (PSY.get_name(d), PSY.get_name(PSY.get_from_area(d)), PSY.get_name(PSY.get_to_area(d)), share))
    end
    flow = select(frames[flow_key], :DateTime, :name => ByRow(String) => :name, :value => :flow)
    loss = if isnothing(loss_key)
        DataFrame(DateTime = DateTime[], name = String[], losses = Float64[])
    else
        select(frames[loss_key], :DateTime, :name => ByRow(String) => :name, :value => :losses)
    end
    table = @chain flow begin
        innerjoin(regulated; on = :name, order = :left)
        leftjoin(loss; on = [:DateTime, :name], order = :left)
        transform(:losses => ByRow(l -> coalesce(l, 0.0)) => :losses)
    end
    return Dict{DateTime, Vector{PriceScalingLink}}(
        k.DateTime => [
            PriceScalingLink(;
                from_region, to_region, flow, losses, from_region_loss_share,
            ) for (from_region, to_region, flow, losses, from_region_loss_share) in zip(
                    g.from_region, g.to_region, g.flow, g.losses, g.from_region_loss_share,
                )
        ]
            for (k, g) in pairs(groupby(table, :DateTime))
    )
end


function _collect_administered_pairs!(pairs::Set{Tuple{DateTime, String}}, stamps, regions, active)
    for (t, region, flag) in zip(stamps, regions, active)
        flag && push!(pairs, (t, String(region)))
    end
    return pairs
end

# The `(SETTLEMENTDATE, REGIONID)` pairs of `administered`, from `read_administered_periods`, where `market` holds.
function _administered_pairs(administered::Union{Nothing, DataFrame}, market::Symbol)
    pairs = Set{Tuple{DateTime, String}}()
    isnothing(administered) && return pairs
    return _collect_administered_pairs!(pairs, administered.SETTLEMENTDATE, administered.REGIONID, administered[!, market])
end


# The Market Price Cap of `RRP` at `t`: `checked_cap` when given, or the published one, `nothing` where none exists.
_reference_price_cap(t::DateTime, ::Nothing) = published_market_price_cap(t)
_reference_price_cap(::DateTime, checked_cap::Float64) = checked_cap


# The `RRP` of each row of `prices`, AEMO's processing of the solved `ROP`. `missing` where no cap is known.
function _energy_reference_prices(prices::DataFrame, results, sys::PSY.System, administered, market_price_cap)
    checked_cap = isnothing(market_price_cap) ? nothing : _checked_market_price_cap(market_price_cap)
    pairs = _administered_pairs(administered, :energy)
    rrp = Vector{Union{Missing, Float64}}(missing, nrow(prices))
    links = nothing
    for group in groupby(prices, :SETTLEMENTDATE)
        index = parentindices(group)[1]
        t = first(group.SETTLEMENTDATE)
        cap = _reference_price_cap(t, checked_cap)
        isnothing(cap) && continue
        regions = isempty(pairs) ? String[] : String[region for region in group.REGIONID if (t, region) in pairs]
        if isempty(regions) && all(p -> MARKET_PRICE_FLOOR <= p <= cap, group.ROP)
            rrp[index] = group.ROP
            continue
        end
        rop = Dict{String, Float64}(zip(group.REGIONID, group.ROP))
        apc = isempty(regions) ? Inf : administered_price_cap(t)
        links = @something links _price_scaling_links(results, sys)
        scaled = regional_reference_prices(
            rop, get(links, t, PriceScalingLink[]);
            market_price_cap = cap, administered_regions = regions, administered_price_cap = apc,
        )
        rrp[index] = Float64[scaled[region] for region in group.REGIONID]
    end
    return rrp
end


"""
    read_solved_prices(results, sys::PSY.System; resolution = nothing, administered = nothing, market_price_cap = nothing) -> DataFrame

Reads solved regional prices in `\$/MWh` from the `CopperPlateBalanceConstraint` duals of
`results`, one row per region and interval. `ROP` is the solved price and `RRP` the regional reference
price AEMO makes of it: capped, floored and scaled between regions by
[`regional_reference_prices`](@ref AustralianElectricityMarkets.regional_reference_prices). Throws an
error if any regional price dual is not finite.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a
  simulation (its realized duals).
- `sys`: the `System` the model was built from.
- `resolution`: interval length converting per-interval duals to `\$/MWh`; defaults to the
  resolution recorded on `results`, or [`DISPATCH_INTERVAL`](@ref) for a single-interval solve that
  records none.
- `administered`: the administered price periods, from
  [`read_administered_periods`](@ref AustralianElectricityMarkets.read_administered_periods), or `nothing`
  when no region is in one.
- `market_price_cap`: the Market Price Cap of `RRP`, in `\$/MWh`, or `nothing` for the published cap of each
  interval. `RRP` is `missing` where neither gives a cap.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `ROP` and `RRP`, matching the `prices` table of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval).
"""
function read_solved_prices(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System;
        resolution::Union{Nothing, Dates.Period} = nothing, administered::Union{Nothing, DataFrame} = nothing,
        market_price_cap::Union{Nothing, Real} = nothing,
    )
    resolution = something(resolution, PSI.get_resolution(results), DISPATCH_INTERVAL)
    scale = PSY.get_base_power(sys) * interval_hours(resolution)
    prices = @chain _read_dual(results, PSI.ConstraintKey(PSI.CopperPlateBalanceConstraint, PSY.Area)) begin
        select(:DateTime => :SETTLEMENTDATE, :name => :REGIONID, :value => ByRow(v -> v / scale) => :ROP)
    end
    _check_prices_finite(prices)
    prices.RRP = _energy_reference_prices(prices, results, sys, administered, market_price_cap)
    return disallowmissing!(prices, :RRP; error = false)
end


"""
    read_solved_fcas_prices(results, sys::PSY.System; resolution = nothing, administered = nothing, market_price_cap = nothing) -> DataFrame

Aggregates [`NEMConstraintLimit`](@ref) duals in `\$/MWh` into regional FCAS prices by summing
duals across built [`GenericConstraint`](@ref)s whose [`get_fcas_requirements`](@ref) match each
`(region, service)` pair, each dual taken once: the regional FCAS terms of these constraints have a factor of 1, as
NEMDE requires, and [`check_fcas_requirement_factors`](@ref) refuses a build otherwise. Duals keep solver sign (non-negative for binding `>=`, non-positive for
`<=`); warns if a constraint with FCAS requirements has no recorded dual. `RRP` is `ROP` between zero and the
Market Price Cap, or the administered price cap in an administered price period. Throws a
[`NEMDispatchError`](@ref) if any FCAS price dual is not finite.

# Arguments
- `results`: `PSI.OptimizationProblemResults` or `PSI.SimulationProblemResults` recording
  `NEMConstraintLimit` duals.
- `sys`: the `System` the model was built from.
- `resolution`: interval length converting per-interval duals to `\$/MWh`; defaults to the
  resolution recorded on `results` (required when unset, such as single-interval solves).
- `administered`, `market_price_cap`: as for [`read_solved_prices`](@ref).

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `BIDTYPE`, `ROP` and `RRP`, matching the FCAS prices of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval).
"""
function read_solved_fcas_prices(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System;
        resolution::Union{Nothing, Dates.Period} = nothing, administered::Union{Nothing, DataFrame} = nothing,
        market_price_cap::Union{Nothing, Real} = nothing,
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
    fcas_prices = DataFrame(;
        SETTLEMENTDATE = out_stamps, REGIONID = out_regions, BIDTYPE = out_services, ROP = out_rops,
    )
    _check_prices_finite(fcas_prices; label = "FCAS price")
    checked_cap = isnothing(market_price_cap) ? nothing : _checked_market_price_cap(market_price_cap)
    pairs = _administered_pairs(administered, :fcas)
    out_rrps = Vector{Union{Missing, Float64}}(undef, length(out_rops))
    for i in eachindex(out_stamps, out_regions, out_rops)
        t = out_stamps[i]
        cap = _reference_price_cap(t, checked_cap)
        if isnothing(cap)
            out_rrps[i] = missing
        else
            apc = (t, out_regions[i]) in pairs ? administered_price_cap(t) : Inf
            out_rrps[i] = fcas_reference_price(out_rops[i]; market_price_cap = cap, administered_price_cap = apc)
        end
    end
    fcas_prices.RRP = out_rrps
    return disallowmissing!(fcas_prices, :RRP; error = false)
end


"""
    read_solved_interval(results, sys::PSY.System; administered = nothing, market_price_cap = nothing) -> NamedTuple

Reads the solved prices, unit dispatch, interconnector flows and losses, and FCAS prices over
every interval of `results`, using the column schema of
[`read_published_interval`](@ref AustralianElectricityMarkets.read_published_interval).

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a
  simulation (its realized values).
- `sys`: the `System` the model was built from.
- `administered`, `market_price_cap`: as for [`read_solved_prices`](@ref).

# Returns
A named tuple of `DataFrame`s:
- `prices`: `SETTLEMENTDATE`, `REGIONID`, `ROP`, `RRP`, from [`read_solved_prices`](@ref).
- `dispatch`: `SETTLEMENTDATE`, `DUID`, `TOTALCLEARED`, the net MW of each unit.
- `interconnectors`: `SETTLEMENTDATE`, `INTERCONNECTORID`, `MWFLOW`, `MWLOSSES`; empty when no
  `FlowActivePowerVariable` for `PSY.AreaInterchange` is present, with `MWLOSSES` `missing` when
  no `InterconnectorLossVariable` is present.
- `fcas_prices`: `SETTLEMENTDATE`, `REGIONID`, `BIDTYPE`, `ROP`, `RRP`, from
  [`read_solved_fcas_prices`](@ref).

Throws when a regional price is not finite.
"""
function read_solved_interval(
        results, sys::PSY.System; administered::Union{Nothing, DataFrame} = nothing,
        market_price_cap::Union{Nothing, Real} = nothing,
    )
    flow_keys = _variable_keys_of(results, PSI.FlowActivePowerVariable, PSY.AreaInterchange)
    loss_keys = _variable_keys_of(results, InterconnectorLossVariable, PSY.AreaInterchange)
    interchange_keys = [flow_keys; loss_keys]
    dispatch_keys = PSI.VariableKey[k for T in keys(_DISPATCH_SIGNS) for k in _variable_keys_of(results, T)]
    frames = _read_variable_frames(results, [dispatch_keys; interchange_keys])

    resolution = something(PSI.get_resolution(results), DISPATCH_INTERVAL)
    prices = read_solved_prices(results, sys; resolution, administered, market_price_cap)
    signed = [transform(frames[k], :value => (v -> _DISPATCH_SIGNS[IS.Optimization.get_entry_type(k)] .* v) => :value) for k in dispatch_keys]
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
    fcas_prices = read_solved_fcas_prices(results, sys; resolution, administered, market_price_cap)
    return (; prices, dispatch, interconnectors, fcas_prices)
end
