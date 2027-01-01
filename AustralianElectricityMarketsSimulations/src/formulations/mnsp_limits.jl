# The meta of each `MNSPOperatingParameter` to the series it reads.
const _MNSP_OPERATING_SERIES = (
    "initial_flow" => NEM_MNSP_SERIES.initial_flow,
    "forward_ramp_rate" => NEM_MNSP_SERIES.forward_ramp_rate,
    "reverse_ramp_rate" => NEM_MNSP_SERIES.reverse_ramp_rate,
    "forward_fixed_load" => NEM_MNSP_FIXED_LOAD_SERIES.forward_value,
    "reverse_fixed_load" => NEM_MNSP_FIXED_LOAD_SERIES.reverse_value,
    "forward_fixed_load_invoked" => NEM_MNSP_FIXED_LOAD_SERIES.forward_invoked,
    "reverse_fixed_load_invoked" => NEM_MNSP_FIXED_LOAD_SERIES.reverse_invoked,
)

# `(meta_head, JuMP_label_prefix, cvp_factor)` of each slack of one link, and `(meta, JuMP_label, cvp_factor)` of each
# slack of the interconnector. One link runs at a time, so one pair of loss slacks stands for AEMO's pair per link.
const _MNSP_DIRECTIONAL_SLACKS = (
    ("max_avail", "MNSPMaxAvailSlack", MNSP_AVAILABILITY_CVP_FACTOR),
    ("offer", "MNSPOfferSlack", MNSP_OFFER_CVP_FACTOR),
    ("fixed_load|surplus", "MNSPFixedLoadSurplusSlack", FIXED_LOADING_CVP_FACTOR),
    ("fixed_load|deficit", "MNSPFixedLoadDeficitSlack", FIXED_LOADING_CVP_FACTOR),
)
const _MNSP_NET_SLACKS = (
    ("ramp|up", "MNSPRampUpSlack", MNSP_RAMP_CVP_FACTOR),
    ("ramp|down", "MNSPRampDownSlack", MNSP_RAMP_CVP_FACTOR),
    ("losses|surplus", "MNSPLossesSurplusSlack", MNSP_LOSSES_CVP_FACTOR),
    ("losses|deficit", "MNSPLossesDeficitSlack", MNSP_LOSSES_CVP_FACTOR),
)

function PSI.get_multiplier_value(::MNSPOperatingParameter, ::PSY.AreaInterchange, ::NEMInterconnectorLoss)
    return 1.0
end

# The accessor of the `MNSPOperatingParameter` keyed by `meta`.
function _mnsp_input_accessor(container, meta::AbstractString)
    return _ts_parameter_accessor(container, MNSPOperatingParameter, PSY.AreaInterchange, String(meta))
end

"""
    _mnsp_initial_flow_accessor(container, closed_loop) -> accessor

The MNSP initial flow of a dispatch interval, as `accessor(name, t) -> JuMP.AffExpr` in MW: the metered
initial flow parameter in an open-loop run, the [`NEMInitialFlow`](@ref) initial condition in a closed-loop
run.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `closed_loop`: whether the model runs closed loop.

# Returns
The accessor.
"""
function _mnsp_initial_flow_accessor(container::PSI.OptimizationContainer, closed_loop::Bool)
    closed_loop && return _closed_loop_initial_flow(container)
    initial, _ = _mnsp_input_accessor(container, "initial_flow")
    accessor(name, t) = convert(JuMP.AffExpr, initial(name, t))
    return accessor
end

"""
    _add_mnsp_limit_variables!(container, devices)

Allocates non-negative per-unit MW violations for MNSP commercial limits, fixed loading,
net-flow ramping and losses, as [`MNSPSlack`](@ref) variables keyed by their variant and, for the directional
variants, their link.

# Returns
`nothing`.
"""
function _add_mnsp_limit_variables!(container, devices)
    names = PSY.get_name.(devices)
    steps = PSI.get_time_steps(container)
    for dir in MNSP_DIRECTIONS, (head, prefix, _) in _MNSP_DIRECTIONAL_SLACKS
        _add_slack_variables!(container, MNSPSlack, PSY.AreaInterchange, names, steps; meta = "$head|$dir", label = "$(prefix)_$dir")
    end
    for (meta, label, _) in _MNSP_NET_SLACKS
        _add_slack_variables!(container, MNSPSlack, PSY.AreaInterchange, names, steps; meta, label)
    end
    return
end

"""
    _add_mnsp_operating_constraints!(container, devices)

Adds signed net-flow ramp limits about initial flow and directional fixed-loading rows for MNSPs in
`devices`, converting MW and MW/min inputs to system-base per-unit interval limits.

# Returns
`nothing`.
"""
function _add_mnsp_operating_constraints!(container, devices)
    mnsp = _modeled_mnsp(container, devices)
    isempty(mnsp) && return
    T = PSY.AreaInterchange
    names, steps = PSY.get_name.(mnsp), PSI.get_time_steps(container)
    base = PSI.get_base_power(container)
    minutes = 60 * interval_hours(PSI.get_resolution(container))
    initial = _mnsp_initial_flow_accessor(container, _closed_loop(container))
    up_rate, _ = _mnsp_input_accessor(container, "forward_ramp_rate")
    down_rate, _ = _mnsp_input_accessor(container, "reverse_ramp_rate")
    flow = PSI.get_variable(container, PSI.FlowActivePowerVariable(), T)
    up = PSI.get_variable(container, MNSPSlack(), T, "ramp|up")
    down = PSI.get_variable(container, MNSPSlack(), T, "ramp|down")
    jm = PSI.get_jump_model(container)
    upper = PSI.add_constraints_container!(container, MNSPLinkConstraint(), T, names, steps; meta = "ramp|up")
    lower = PSI.add_constraints_container!(container, MNSPLinkConstraint(), T, names, steps; meta = "ramp|down")
    for name in names, t in steps
        upper[name, t] = JuMP.@constraint(jm, flow[name, t] - up[name, t] <= (initial(name, t) + minutes * up_rate(name, t)) / base)
        lower[name, t] = JuMP.@constraint(jm, flow[name, t] + down[name, t] >= (initial(name, t) - minutes * down_rate(name, t)) / base)
    end
    link_var = PSI.get_variable(container, MNSPLinkFlowVariable(), T)
    link_loss = PSI.get_variable(container, MNSPLinkLossVariable(), T)
    to_loss = PSI.get_variable(container, MNSPToAreaLossVariable(), T)
    for dir in MNSP_DIRECTIONS
        target, _ = _mnsp_input_accessor(container, "$(dir)_fixed_load")
        invoked, _ = _mnsp_input_accessor(container, "$(dir)_fixed_load_invoked")
        surplus = PSI.get_variable(container, MNSPSlack(), T, "fixed_load|surplus|$dir")
        deficit = PSI.get_variable(container, MNSPSlack(), T, "fixed_load|deficit|$dir")
        upper = PSI.add_constraints_container!(container, MNSPLinkConstraint(), T, names, steps; meta = "fixed_load|$(dir)_upper")
        lower = PSI.add_constraints_container!(container, MNSPLinkConstraint(), T, names, steps; meta = "fixed_load|$(dir)_lower")
        for device in mnsp
            name = PSY.get_name(device)
            inactive_relax = max(_mnsp_link_bound(device, dir), _FIXED_LOAD_INACTIVE_MW / base)
            for t in steps
                relax = inactive_relax * (1.0 - invoked(name, t))
                delivered = _mnsp_delivered_flow(link_var, link_loss, to_loss, name, dir, t)
                upper[name, t] = JuMP.@constraint(jm, delivered - surplus[name, t] <= target(name, t) / base + relax)
                lower[name, t] = JuMP.@constraint(jm, delivered + deficit[name, t] >= target(name, t) / base - relax)
            end
        end
    end
    return
end

"""
    _add_mnsp_limit_costs!(container, devices)

Prices MNSP violations at their CVP factors times the Market Price Cap of the build's initial interval,
base power and interval duration.

# Returns
`nothing`.
"""
function _add_mnsp_limit_costs!(container, devices)
    names = PSY.get_name.(devices)
    for dir in MNSP_DIRECTIONS, (head, _, cvp) in _MNSP_DIRECTIONAL_SLACKS
        _add_mpc_penalty!(container, MNSPSlack, PSY.AreaInterchange, names, cvp; meta = "$head|$dir")
    end
    for (meta, _, cvp) in _MNSP_NET_SLACKS
        _add_mpc_penalty!(container, MNSPSlack, PSY.AreaInterchange, names, cvp; meta)
    end
    return
end
