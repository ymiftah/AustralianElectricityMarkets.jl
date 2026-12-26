# The one variable key of entry type `T` on a `PSY.AreaInterchange`, or `nothing` when there is none.
function _interchange_key(results, T::Type)
    found = [
        k for k in PSI.list_variable_keys(results)
            if PSI.IS.Optimization.get_entry_type(k) == T &&
            PSI.IS.Optimization.get_component_type(k) == PSY.AreaInterchange
    ]
    return isempty(found) ? nothing : only(found)
end


# One-based position of `stamp` on the grid of spacing `step` that starts at `origin`.
function _interval_offset(stamp::DateTime, origin::DateTime, step::Dates.Period)
    steps, remainder = divrem(Dates.value(stamp - origin), Dates.value(Millisecond(step)))
    iszero(remainder) || throw(ArgumentError("$stamp is not on the grid of $step starting at $origin"))
    return steps + 1
end


# Loss gap rows of every interconnector with one loss model, from the flow and loss variable frames
# (`DateTime`, `name`, `value`), with the `from_region` share of the loss at each flow, and the regions of
# those interconnectors.
# `to_loss_df` holds the part of each MNSP link's loss its to area supplies, where the results have it.
function _interconnector_loss_rows(sys::PSY.System, flow_df::DataFrame, loss_df::DataFrame, to_loss_df = nothing)
    stamps = sort(unique(flow_df.DateTime))
    base_power = PSY.get_base_power(sys)
    flows = Dict((r.name, r.DateTime) => Float64(r.value) for r in eachrow(flow_df))
    losses = Dict((r.name, r.DateTime) => Float64(r.value) for r in eachrow(loss_df))
    to_losses = Dict{Tuple{String, DateTime}, Float64}()
    isnothing(to_loss_df) || foreach(eachrow(to_loss_df)) do r
        to_losses[(r.name, r.DateTime)] = get(to_losses, (r.name, r.DateTime), 0.0) + r.value
    end
    ic_col = String[]
    dt_col = DateTime[]
    flow_col = Float64[]
    solved_col = Float64[]
    curve_col = Float64[]
    gap_col = Float64[]
    share_col = Float64[]
    regions = DataFrame(interconnector = String[], from_region = String[], to_region = String[])
    if !isempty(stamps)
        first_stamp = first(stamps)
        last_stamp = last(stamps)
        for d in PSY.get_components(PSY.AreaInterchange, sys)
            name = PSY.get_name(d)
            models = PSY.get_supplemental_attributes(InterconnectorLossModel, d)::Vector{InterconnectorLossModel}
            length(models) == 1 || continue
            model = only(models)
            push!(regions, (name, model.from_region, model.to_region))
            offered = _has_mnsp_offers(d)
            at_zero = loss_curve_vertex_values(model, Dict{String, Float64}())
            bps = model.breakpoints
            # The coefficient series spans every interval from the first stamp to the last, including skipped ones.
            series = PSY.get_time_series(PSY.SingleTimeSeries, d, NEM_SERIES.loss_demand_coefficient)
            step = IS.get_resolution(series)
            coefficients = PSY.get_time_series_values(
                PSY.SingleTimeSeries, d, NEM_SERIES.loss_demand_coefficient;
                start_time = first_stamp, len = _interval_offset(last_stamp, first_stamp, step),
            )
            for stamp in stamps
                flow_mw = get(flows, (name, stamp), NaN)
                isnan(flow_mw) && continue
                t = _interval_offset(stamp, first_stamp, step)
                c = coefficients[t]
                flow_pu = flow_mw / base_power
                # The loss curve is linear between breakpoints, so interpolate its vertex values at the flow.
                segment = clamp(searchsortedlast(bps, flow_pu), 1, length(bps) - 1)
                lo, hi = bps[segment], bps[segment + 1]
                loss_lo = at_zero[segment] + c * lo
                loss_hi = at_zero[segment + 1] + c * hi
                curve_mw = (loss_lo + (flow_pu - lo) * (loss_hi - loss_lo) / (hi - lo)) * base_power
                solved_mw = losses[(name, stamp)]
                push!(ic_col, name)
                push!(dt_col, stamp)
                push!(flow_col, flow_mw)
                push!(solved_col, solved_mw)
                push!(curve_col, curve_mw)
                push!(gap_col, solved_mw - curve_mw)
                # One region supplies an MNSP's whole loss, which leaves no share to read where the loss is zero.
                push!(
                    share_col,
                    !offered ? model.from_region_loss_share :
                        abs(solved_mw) > 1.0e-6 ? 1.0 - get(to_losses, (name, stamp), 0.0) / solved_mw : 1.0,
                )
            end
        end
    end
    rows = DataFrame(
        interconnector = ic_col, DateTime = dt_col, flow_mw = flow_col,
        solved_loss_mw = solved_col, curve_loss_mw = curve_col, gap_mw = gap_col, share = share_col,
    )
    return rows, regions
end


"""
    read_interconnector_loss_gaps(results, sys::PSY.System) -> DataFrame

Reads each interconnector's solved loss against the loss curve at its solved flow, for every interval
with a solved flow. The reference is the full curve stored on the `System`, so under `loss_breakpoints`
`gap_mw` also includes the thinning error (the solver used the thinned curve), and it can be negative.
`gap_mw` is zero where the solved loss equals the full curve.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model using `NEMInterconnectorLoss`, or
  `PSI.SimulationProblemResults` of a simulation (its realized values).
- `sys`: the `System` the model was built from.

# Returns
A `DataFrame` with columns `interconnector`, `DateTime`, `flow_mw`, `solved_loss_mw`, `curve_loss_mw`,
`gap_mw` (MW) and `weighted_loss_price` (`\$/MWh`), where `weighted_loss_price` is
`share * ROP_from + (1 - share) * ROP_to` from [`read_solved_prices`](@ref). `share` is the loss model's
`from_region_loss_share`, or for an MNSP 1 when its starting flow is zero or leaves `from_region`, or its loss
is zero, and 0 otherwise ([`MNSPLossAreaParameter`](@ref)). The
table is empty when the results hold no interchange flow or no `InterconnectorLossVariable`, as in a
lossless run.
"""
function read_interconnector_loss_gaps(results, sys::PSY.System)
    flow_key = _interchange_key(results, PSI.FlowActivePowerVariable)
    loss_key = _interchange_key(results, InterconnectorLossVariable)
    if isnothing(flow_key) || isnothing(loss_key)
        return DataFrame(
            interconnector = String[], DateTime = DateTime[], flow_mw = Float64[], solved_loss_mw = Float64[],
            curve_loss_mw = Float64[], gap_mw = Float64[], weighted_loss_price = Float64[],
        )
    end
    to_loss_key = _interchange_key(results, MNSPToAreaLossVariable)
    frames = _read_variable_frames(results, filter(!isnothing, [flow_key, loss_key, to_loss_key]))
    to_loss = isnothing(to_loss_key) ? nothing : frames[to_loss_key]
    rows, regions = _interconnector_loss_rows(sys, frames[flow_key], frames[loss_key], to_loss)
    prices = read_solved_prices(results, sys)
    from_prices = select(prices, :SETTLEMENTDATE => :DateTime, :REGIONID => :from_region, :ROP => :price_from)
    to_prices = select(prices, :SETTLEMENTDATE => :DateTime, :REGIONID => :to_region, :ROP => :price_to)
    return @chain rows begin
        leftjoin(regions; on = :interconnector)
        leftjoin(from_prices; on = [:DateTime, :from_region])
        leftjoin(to_prices; on = [:DateTime, :to_region])
        transform([:share, :price_from, :price_to] => ByRow((s, pf, pt) -> s * pf + (1 - s) * pt) => :weighted_loss_price)
        select(:interconnector, :DateTime, :flow_mw, :solved_loss_mw, :curve_loss_mw, :gap_mw, :weighted_loss_price)
    end
end
