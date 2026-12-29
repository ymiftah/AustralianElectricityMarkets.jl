# [Inspect FCAS and generic constraints](@id inspect-fcas-constraints)

Reads FCAS offers, scaling inputs, requirements, prices, generic constraints, interconnector
losses, MNSP offers, and ISP 2025 operational cost parameters directly from the local cache.
All functions below are exported by `AustralianElectricityMarkets` unless qualified.

## Inspect FCAS offers, requirements, dispatch, and prices

```julia
using AustralianElectricityMarkets
using Dates

db = aem_connect()
date_range = DateTime(2025, 1, 2, 8, 5):DISPATCH_INTERVAL:DateTime(2025, 1, 2, 8, 20)

# Per-interval FCAS offers (band prices, band quantities, and offered trapeziums)
raise6_bids = read_fcas_bids(db, date_range, BidType.RAISE6SEC)

# Active regional FCAS requirements (and their constraint marginal values)
fcas_reqs = read_fcas_requirements(db, date_range)

# Published FCAS enablement and actual availability per unit
fcas_dispatch = read_fcas_dispatch(db, date_range)

# Published regional FCAS clearing prices (ROP, RRP, APCFLAG)
fcas_prices = read_fcas_prices(db, date_range)
```

Pass `intervention = 1` to `read_fcas_requirements`, `read_fcas_dispatch`, or
`read_fcas_prices` to read the physical dispatch run during intervention intervals.

### Apply trapezium scaling and effective-offer preprocessing

To reproduce how a unit's offered [`FCASTrapezium`](@ref) is scaled by AGC limits, AGC ramp
rate, or semi-scheduled UIGF, call [`scale_fcas_trapezium`](@ref). To compute the exact
effective-offer parameters written into a NEMDE `System` (applying stranding and eligibility
checks), call the public derivation kernel
`AustralianElectricityMarkets.fcas_effective_offer`:

```julia
trap = FCASTrapezium(40.0, 100.0, 200.0, 280.0, 40.0)

scaled = scale_fcas_trapezium(
    trap;
    agc_enablement_min = 70.0,
    agc_enablement_max = 250.0,
    agc_max_avail = 25.0,            # MW over the 5-minute interval (300 MW/h)
    uigf = nothing,
    is_regulation = true,
    zero_enablement_limits = false,  # set true for batteries
)

# Effective offer parameters for a unit given band widths and eligibility
band_widths = (10.0, 10.0, 10.0, 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
eligible = true
effective = AustralianElectricityMarkets.fcas_effective_offer(
    scaled, band_widths, eligible, AustralianElectricityMarkets.FCAS_INACTIVE_LIMIT_MW,
)
```

See [FCAS capability and co-optimisation](@ref nemde-fcas) for the scaling equations and
eligibility rules.

## Inspect invoked generic constraints and their terms

Generic constraints are stored across four MMSDM tables: active invocations and RHS values
in `DISPATCHCONSTRAINT`, sense and violation weight in `GENCONDATA`, and LHS coefficients in
the three `SPD*CONSTRAINT` tables.

```julia
# 1. Invoked constraint versions, RHS, LHS, marginal value, and violation degree
invoked = read_invoked_constraints(db, date_range)

# 2. Sense (LE / GE / EQ) and violation penalty weight for the invoked versions
defs = read_constraint_definitions(db, invoked)

# 3. Unit, region, and interconnector LHS coefficients for those versions
terms = read_constraint_terms(db, invoked, date_range)

# 4. Mapping from generic constraints to (region, FCAS service) requirements
fcas_links = read_constraint_fcas_requirements(db, date_range)
```

If an invoked constraint was last revised before 2015 and is missing from `defs` or `terms`,
populate the pre-2015 definition tables once with `populate_legacy_archive(db)` (see
[Gather and manage market data](@ref gather-data)).

## Inspect interconnector losses, MNSP offers, and loss factors

```julia
as_of = first(date_range)

# Regulated interconnector loss equations, breakpoints, and demand coefficients
loss_params = read_interconnector_loss_parameters(db; as_of)
loss_bps = read_interconnector_loss_breakpoints(db; as_of)
loss_demand_coeffs = read_interconnector_demand_coefficients(db; as_of)

# MNSP link metadata (Basslink) and per-interval transfer offers
mnsp_links = read_mnsp_links(db; as_of)
mnsp_offers = read_mnsp_offers(db, date_range)

# Per-unit transmission and distribution loss factors
unit_loss_factors = read_loss_factors(db, date_range)
```

## Inspect ISP 2025 operational cost parameters

`RegionalNetworkConfiguration` attaches operational costs derived from shipped ISP 2025
tables under `AustralianElectricityMarkets/data/isp2025/`. Read them directly with the ISP
readers (no database connection required):

```julia
heatrates = read_affine_heatrates()
thermal_costs = read_isp_thermal_costs_parameters(2025, "Step Change")
renewable_costs = read_isp_renewable_costs_parameters()
coal = read_coal_prices()
gas = read_gas_prices()
biomass = read_biomass_prices()
fixed_opex = read_isp_fixed_opex()
variable_opex = read_isp_variable_opex()
```

Close the DuckDB connection when done:

```julia
close(db)
```
