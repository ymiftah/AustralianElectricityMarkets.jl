# 0119 Review fixes to AEMSim containers, FCAS prices and build state

## Status

Accepted. Follows a review of `AustralianElectricityMarketsSimulations` on `v0.2`; extends
[0100](0100-one-key-type-per-family-and-role.md) and [0109](0109-aemsim-owns-constraint-targets-and-area-balance-slack.md).

## What

- The `segment_order|ub` and `segment_order|lb` rows of `InterconnectorLossConstraint` are indexed by one row per
  interconnector and segment boundary (`"<name>|<s>"`), not by a dense `(name, boundary, t)` grid sized to the
  interconnector with the most segments. A sparse PSI container was rejected: `sparse_container_spec` pre-fills every
  cell with `nothing`, so it would still hold cells with no constraint. The JuMP constraints are unchanged.
- The band-width bounds of energy, FCAS and MNSP offers are registered rows of one new type, `OfferBandWidthConstraint`,
  with the family in the component type and meta, so PSI duals, conflict reports and numerical-bounds checks see them.
  One type rather than one per family follows 0100. The rows are the same inequalities as before, not variable bounds:
  the width is a live parameter that changes between steps.
- *Constraint Formulation Guidelines* section 5.4 and *Constraint Implementation Guidelines* section 4.1.1 state that
  NEMDE requires the factors of FCAS terms in constraint equations to be 1. All 38,190 regional FCAS rows of
  `SPDREGIONCONSTRAINT` in the local cache (2025-11 to 2026-06) have factor 1, and the 3,705 rows of the 1,303
  `(constraint, region, service)` requirements of `DISPATCH_FCAS_REQ_CONSTRAINT` for 2026-06 do too. So
  `read_solved_fcas_prices` still sums the duals unweighted, and `check_fcas_requirement_factors` refuses a build when
  a requirement term of a built constraint has another factor; `FCASRequirement` carries no factor.
- PSI has no setter for a network model's `use_slacks`, and the model's template is a copy kept across rebuilds. The
  template's own value is recorded in the settings at the first build, and every build sets `use_slacks` from it and the
  `"area_balance_slacks"` setting, so a rebuild after changing the setting follows it.
- The per-container build state is the typed struct `_BuildScratch` (`src/build_scratch.jl`) instead of a
  `Dict{Any, Any}` with symbol and tuple keys.
- `PSI._add_param_container!` stays overridden for the `NEMFloatTimeSeriesParameter` family. PSI's method fixes the
  element type from the build mode, so delegating to it cannot yield `Float64` arrays in a recurrent build without
  rebuilding the container. The `psi_compat` tests assert which method each family dispatches to and the element types,
  so a PowerSimulations bump that makes the shim redundant fails them.

## Not done

- `lookup[1]` of parameter arrays has no PSI accessor at the pinned revision and is still read directly.
