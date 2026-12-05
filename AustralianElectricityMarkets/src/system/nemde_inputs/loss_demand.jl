# The demand term of each loss-modelled interchange's loss factor, from the loads' `"loss_demand"` series.


"""
    _set_loss_demand_coefficients!(sys::PSY.System, grid = _nemde_grid(sys)) -> Nothing

Attaches the [`NEM_SERIES`](@ref)`.loss_demand_coefficient` time series on `grid` to each
`PowerSystems.AreaInterchange` carrying a single [`InterconnectorLossModel`](@ref), evaluated
with [`loss_demand_coefficient`](@ref) from summed available `PowerLoad` `"loss_demand"` series
per area in system-base per-unit. Systems with no loss-modelled interchange are left unchanged.

# Arguments
- `sys`: the `System` to update.
- `grid`: the shared single-time-series timestamps; read from `sys` by default.

# Returns
`nothing`. Throws `ArgumentError` when a loss-modelled interchange exists and `sys` has no
available `PowerLoad`, or an available load lacks an area or `"loss_demand"` series.
"""
function _set_loss_demand_coefficients!(sys::PSY.System, grid = _nemde_grid(sys))
    modelled = [
        interchange for interchange in PSY.get_components(PSY.AreaInterchange, sys) if
            length((PSY.get_supplemental_attributes(InterconnectorLossModel, interchange)::Vector{InterconnectorLossModel})) == 1
    ]
    # A system with no loss-modelled interchange needs no demand term, and may carry no loads.
    isempty(modelled) && return
    demand = _area_loss_demand(sys, grid)
    areas = names(demand, Not(:stamp))
    for interchange in modelled
        model = only((PSY.get_supplemental_attributes(InterconnectorLossModel, interchange)::Vector{InterconnectorLossModel}))
        values = [loss_demand_coefficient(model, Dict(area => row[area] for area in areas)) for row in eachrow(demand)]
        PSY.add_time_series!(
            sys, interchange,
            single_series(NEM_SERIES.loss_demand_coefficient, first(grid), values, step(grid)),
        )
    end
    return
end


# The summed demand of `sys`'s available `PowerLoad`s per area name, per unit of the system base: one row per stamp of
# `grid`, a `stamp` column and one column per area.
function _area_loss_demand(sys::PSY.System, grid)
    loads = collect(PSY.get_components(PSY.get_available, PSY.PowerLoad, sys))
    isempty(loads) && throw(ArgumentError("loss demand coefficients: the system has no available PowerLoad."))
    for load in loads
        isnothing(PSY.get_area(PSY.get_bus(load))) && throw(
            ArgumentError(
                "PowerLoad $(PSY.get_name(load)) is on a bus with no area; the interconnector loss " *
                    "demand needs every available load assigned to an area",
            ),
        )
        PSY.has_time_series(load, PSY.SingleTimeSeries, NEM_SERIES.loss_demand) || throw(
            ArgumentError(
                "loss demand coefficients: PowerLoad $(PSY.get_name(load)) has no \"loss_demand\" series; " *
                    "the demand must be written before the NEMDE inputs.",
            ),
        )
    end
    # Stored values times the load's per-unit max power, so the result ignores the System's units setting.
    loads_demand = map(loads) do load
        scale = (PSY.get_base_power(load) / PSY.get_base_power(sys)) * load.max_active_power
        demand = PSY.get_time_series_values(PSY.SingleTimeSeries, load, NEM_SERIES.loss_demand; ignore_scaling_factors = true) .* scale
        return DataFrame(; area = PSY.get_name(PSY.get_area(PSY.get_bus(load))), stamp = collect(grid), demand)
    end
    return @chain reduce(vcat, loads_demand) begin
        groupby([:stamp, :area])
        combine(:demand => sum => :demand)
        unstack(:area, :demand)
        sort(:stamp)
    end
end
