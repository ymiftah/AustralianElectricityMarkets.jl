"""
    MNSPOperatingParameter

Time-series parameter of an MNSP operating input in natural units. The key meta names the input:

- `"initial_flow"`: signed starting flow, in MW, from `NEM_MNSP_SERIES.initial_flow`.
- `"forward_ramp_rate"`: forward link ramp rate, in MW/min, from the forward bid's `ramp_up` key.
- `"reverse_ramp_rate"`: reverse link ramp rate, in MW/min, from the reverse bid's `ramp_up` key.
- `"forward_fixed_load"` and `"reverse_fixed_load"`: link fixed loading, in MW, from
  `NEM_MNSP_FIXED_LOAD_SERIES` (`0` where absent).
- `"forward_fixed_load_invoked"` and `"reverse_fixed_load_invoked"`: fixed-loading invocation flag
  (`1` where published, `0` otherwise) from `NEM_MNSP_FIXED_LOAD_SERIES`.
"""
struct MNSPOperatingParameter <: PSI.TimeSeriesParameter end


"""
    MNSPSlack

Non-negative violation of an MNSP constraint, in system-base per-unit MW. The key meta names the
variant, followed by its link direction for the commercial limits and fixed loading:

- `"max_avail|<link>"`: excess over the link's availability.
- `"offer|<link>"`: flow above the cleared offered bands.
- `"ramp|up"` or `"ramp|down"`: excess over, or shortfall below, the net-flow ramp limit.
- `"fixed_load|surplus|<link>"` or `"fixed_load|deficit|<link>"`: excess over, or shortfall below, the
  link's fixed-loading target.
- `"losses|surplus"` or `"losses|deficit"`: excess over, or shortfall below, the loss curve at the solved flow,
  of the losses of the link in use.

The link is `"forward"` or `"reverse"`.
"""
struct MNSPSlack <: PSI.VariableType end
