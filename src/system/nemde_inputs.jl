# The NEMDE input stage: each family's writer is called from `_set_nemde_inputs!` in a fixed order.
include("nemde_inputs/common.jl")
include("nemde_inputs/energy_offers.jl")
include("nemde_inputs/mnsp_fixed_loads.jl")
include("nemde_inputs/dispatch_limits.jl")
include("nemde_inputs/state_inputs.jl")
include("nemde_inputs/fast_start.jl")
include("nemde_inputs/fcas_effective.jl")
include("nemde_inputs/tie_break.jl")
include("nemde_inputs/loss_demand.jl")
include("nemde_inputs/constraints.jl")
include("nemde_inputs/prices.jl")
include("nemde_inputs/forecasts.jl")
include("nemde_inputs/availability.jl")
include("nemde_inputs/closed_loop.jl")


"""
    _set_nemde_inputs!(sys::PSY.System) -> Nothing

Derives and attaches the NEMDE input time series, tie-break service, constraint availability,
bid band prices and five-minute forecast windows on `sys`.

# Arguments
- `sys`: the system built by [`nem_system`](@ref).

# Returns
`nothing`. Throws `ArgumentError` when a single time series of `sys` is not at the dispatch interval.
"""
function _set_nemde_inputs!(sys::PSY.System)
    _check_nemde_resolution(sys)
    grid = _nemde_grid(sys)
    _set_referred_energy_offers!(sys, grid)
    _set_mnsp_fixed_loads!(sys, grid)
    _set_dispatch_limits!(sys, grid)
    _set_observed_state_inputs!(sys, grid)
    _set_fast_start_inputs!(sys, grid)
    _set_fcas_effective_offers!(sys, grid)
    _set_tie_break!(sys)
    _set_loss_demand_coefficients!(sys)
    _set_constraint_availability!(sys)
    _set_band_prices!(sys, grid)
    _set_nemde_forecasts!(sys)
    _set_nemde_availability!(sys)
    return
end
