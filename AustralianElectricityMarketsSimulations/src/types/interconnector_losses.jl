# `PSY.AreaInterchange` loss terms from the attached `InterconnectorLossModel`, added on top of
# PSI's own lossless `-flow`/`+flow` balance terms (inherited from `AbstractBranchFormulation`).

"""
    NEMInterconnectorLoss

Device formulation for `PSY.AreaInterchange` under `PSI.AreaBalancePowerModel` that apportions
piecewise-linear segment losses from each interchange's [`InterconnectorLossModel`](@ref) and
[`LossDemandCoefficientParameter`](@ref) between its endpoint areas, with always-enabled priced
flow slacks and MNSP link offers. Unsupported network models, missing or ambiguous loss models,
and non-convex loss curves throw `ArgumentError`; slack penalties and MNSP band costs enter the
objective directly.
"""
struct NEMInterconnectorLoss <: PSI.AbstractBranchFormulation end


"""
    NEMInterconnectorLossless

Lossless `PSY.AreaInterchange` formulation under `PSI.AreaBalancePowerModel` with flow variables,
static flow limits, always-enabled priced flow slacks, and `-flow`/`+flow` area balance terms.
Unsupported network models throw `ArgumentError`.
"""
struct NEMInterconnectorLossless <: PSI.AbstractBranchFormulation end

# Formulations sharing the interchange flow variable, flow limits and their priced slacks.
const _NEMInterchangeFormulation = Union{NEMInterconnectorLoss, NEMInterconnectorLossless}


"""
    InterconnectorLossVariable

Variable type for an interconnector's total loss at one timestep, in system-base per-unit.
"""
struct InterconnectorLossVariable <: PSI.VariableType end


"""
    InterconnectorLossSegmentVariable

Variable type for one loss-curve segment's flow allocation on an interconnector at one timestep,
in system-base per-unit. Indexed `(interconnector name, segment label, t)`, with unused segment
cells for interconnectors with fewer segments bounded to `0.0`.
"""
struct InterconnectorLossSegmentVariable <: PSI.VariableType end


"""
    InterconnectorLossConstraint

Row over one interconnector, per-unit. The key meta names the row, and a composite meta continues after
its first `|`:

- `"flow_segment"`: `flow[ic,t] == first_breakpoint + sum(segment flows)`, indexed `(interconnector name, t)`.
- `"loss_definition"`: `loss[ic,t] == losses at the first breakpoint + sum(segment slope * segment flow) + k[t] * flow[ic,t]`,
  with segment slopes and first-breakpoint losses at zero demand and `k[t]` the
  [`LossDemandCoefficientParameter`](@ref). Indexed `(interconnector name, t)`.
- `"segment_order|ub"` and `"segment_order|lb"`: contiguous segment fill. Segment `s + 1` may carry flow only when
  segment `s` is full (`ub`), and segment `s` is full when its fill indicator is on (`lb`). Indexed
  `("<interconnector name>|<s>", t)`, one row per segment boundary `s` of each interconnector, so
  interconnectors with fewer segments have fewer rows.
"""
struct InterconnectorLossConstraint <: PSI.ConstraintType end


"""
    InterconnectorLossSegmentFullVariable

Binary variable type indicating that segment `s` of an interconnector's loss curve is completely
filled at one timestep. Indexed `(interconnector name, segment label, t)` for labels
`1:(max segments - 1)`.
"""
struct InterconnectorLossSegmentFullVariable <: PSI.VariableType end

PSI.should_write_resulting_value(::Type{InterconnectorLossSegmentFullVariable}) = false


"""
    LossDemandCoefficientParameter

Coefficient of an interconnector's flow in its `"loss_definition"` [`InterconnectorLossConstraint`](@ref) at
each interval: the demand term `Σ_r demand_coefficients[r] × demand[r]` of its loss factor, read
from the `"loss_demand_coefficient"` series that [`nem_system`](@ref AustralianElectricityMarkets.nem_system) writes.
"""
struct LossDemandCoefficientParameter <: AbstractNEMConstraintCoefficientParameter end
