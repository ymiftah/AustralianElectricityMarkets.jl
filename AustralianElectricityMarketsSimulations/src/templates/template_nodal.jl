"""
    template_nodal_dispatch(; network_model = PSI.PTDFPowerModel, security_constrained = false) -> PSI.ProblemTemplate

Builds a `PSI.ProblemTemplate` for an economic dispatch on the physical network of a system built with
`NodalNetworkConfiguration`: stock PowerSimulations formulations for thermal, renewable and load devices, and
`PSI.StaticBranch` for lines and transformers. This is not the NEMDE replica: it carries no FCAS, generic
constraints, losses or NEMDE offer model, and needs no `NEMUnitData`. Hydro and storage devices are not modelled.

# Arguments
- `network_model`: `PSI.PTDFPowerModel` (nodal balance through the PTDF matrix, balance dual
  `PSI.CopperPlateBalanceConstraint`) or `PSI.DCPPowerModel` (voltage angles, balance dual
  `PSI.NodalBalanceActiveConstraint`).
- `security_constrained`: whether lines use `PSI.SecurityConstrainedStaticBranch`, which adds the post-contingency
  flow limits of the system's outages, instead of `PSI.StaticBranch`.

# Returns
A `PSI.ProblemTemplate` with balance slacks enabled and two-terminal HVDC links as `PSI.HVDCTwoTerminalLossless`.
"""
function template_nodal_dispatch(;
        network_model::Type{<:PSI.PM.AbstractPowerModel} = PSI.PTDFPowerModel, security_constrained::Bool = false,
    )
    balance = if network_model === PSI.PTDFPowerModel
        PSI.CopperPlateBalanceConstraint
    elseif network_model === PSI.DCPPowerModel
        PSI.NodalBalanceActiveConstraint
    else
        throw(ArgumentError("network_model must be PSI.PTDFPowerModel or PSI.DCPPowerModel, got $network_model"))
    end
    template = PSI.ProblemTemplate(PSI.NetworkModel(network_model; use_slacks = true, duals = [balance]))
    PSI.set_device_model!(template, PSY.ThermalStandard, PSI.ThermalBasicDispatch)
    PSI.set_device_model!(template, PSY.RenewableDispatch, PSI.RenewableFullDispatch)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    PSI.set_device_model!(template, PSY.InterruptiblePowerLoad, PSI.PowerLoadDispatch)
    line_formulation = security_constrained ? PSI.SecurityConstrainedStaticBranch : PSI.StaticBranch
    PSI.set_device_model!(template, PSY.Line, line_formulation)
    PSI.set_device_model!(template, PSY.Transformer2W, PSI.StaticBranch)
    PSI.set_device_model!(template, PSY.TwoTerminalGenericHVDCLine, PSI.HVDCTwoTerminalLossless)
    return template
end
