<!-- frozen source=7b7f6c7304234ca36707fa587ec3de0bbe98a13529dd5b62702c52db136af431 -->
```@meta
EditURL = "../../literate/formulation/nemde_prices.jl"
```


# [Violations, tie-breaking and prices](@id nemde-prices)

Symbols follow the [notation table](@ref nemde-notation).

## Generic constraints

NEMDE has no model of individual transmission lines. A network limit is supplied as a
**generic constraint**: a linear combination of unit outputs, FCAS enablement and
interconnector flows, compared with a number.

```math
\sum_uw_{g,u}\,p_u+\sum_{u,j}w_{g,u,j}\,f_{u,j}+\sum_iw_{g,i}\,x_i
\;\{\le,\,=,\,\ge\}\;b_g.
```

The coefficients ``w`` say how much each unit, service or interconnector contributes to
the limit. AEMO's engineers derive them offline from network studies. The right-hand side
``b_g`` is recomputed for every interval from current system conditions, such as line
ratings and the output of plant that is not dispatched.

Generic constraints serve three purposes.

- **Network limits.** A thermal, voltage or stability limit, written in terms of the
  units and interconnectors that load the limiting element.
- **FCAS requirements.** How much of each reserve service must be enabled, and where; see
  [FCAS capability and co-optimisation](@ref nemde-fcas).
- **Operational instructions**, such as holding an interconnector at zero flow during an
  outage.

Several hundred are active in a typical interval. Constraints are grouped into sets, and
AEMO switches sets on and off as network conditions change. Each constraint also has
versions over time, so the definition that applies is the one in force for a trading interval.

The sign of a coefficient alone does not say whether a unit is held back or pushed up.
In a ``\le`` constraint, a unit with a positive coefficient is held back when the
constraint binds. In a ``\ge`` constraint, the same unit is pushed up. AEMO sets out the
conventions in its
[Constraint Formulation Guidelines, §§4-5](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/constraint-formulation-guidelines.pdf).

!!! note "Published right-hand sides in AustralianElectricityMarkets"
    **AEMO:** computes each right-hand side from live system measurements.
    **AustralianElectricityMarkets:** uses the right-hand side AEMO published for the
    interval. It does not recompute it, so it reproduces the limits that applied and cannot
    answer what the limit would have been under different conditions.

!!! note "Assumption in AustralianElectricityMarkets"
    **AEMO:** evaluates each constraint using its applicable participant and interconnector
    terms. The published documents do not say how a term of a unit that is not registered is
    treated. **AustralianElectricityMarkets:** drops a unit term whose unit is not in the
    `System` and records it in the build report. It assumes that a dropped term of a unit
    not registered over the run range (retired or not yet registered) contributes zero. A
    constraint whose only terms are dropped is skipped when it can never bind at its
    invoked intervals (reason `:vacuous_unknown_duid`). The run checks reject every other
    dropped term and skipped constraint, so the model is never built on a partial left-hand
    side; read the records with `get_dropped_terms` and `get_skipped_constraints`.

## When constraints cannot all be met

A dispatch must be produced every five minutes, whatever the system conditions. Almost
every constraint in NEMDE can therefore be violated, at a price. A violated constraint
gets a slack ``\sigma`` on the side that relaxes it:

```math
\mathrm{LHS}_g-\sigma_g^{\mathrm{sur}}\le b_g,\qquad
\mathrm{LHS}_g+\sigma_g^{\mathrm{def}}\ge b_g,\qquad
\mathrm{LHS}_g+\sigma_g^{\mathrm{def}}-\sigma_g^{\mathrm{sur}}=b_g.
```

Each MW of slack costs the constraint's **constraint violation penalty (CVP) factor**
``v`` times the market price cap:

```math
C_V=h\;\mathrm{MPC}\sum_nv_n\,\sigma_n.
```

Multiplying by the market price cap, the highest price any
offer can have, guarantees that violating a constraint with a factor above 1 costs more
than accepting any offer. The factors therefore act as a ranking. When two constraints
conflict, the one with the lower factor gives way.

The factors that matter for the constraints in these chapters are listed below, from
AEMO's [Schedule of Constraint Violation Penalty Factors, v8.0, effective 2 December 2025](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf).

| Item | Constraint | Factor | Chapter |
| --- | --- | --- | --- |
| 3 | Unit ramp rate | 1155 | [Energy](@ref nemde-energy) |
| 4 | MNSP ramp rate | 1155 | [Interconnectors](@ref nemde-interconnectors) |
| 5 | Interconnector flow limit | 1150 | [Interconnectors](@ref nemde-interconnectors) |
| 8, 9 | Cleared bands equal the target, for units and for an MNSP | 1135 | [Energy](@ref nemde-energy) |
| 10 | Fast-start inflexibility profile | 1130 | [Fast-start](@ref nemde-fast-start) |
| 12 | Wind and solar forecast (UIGF) | 385 | [Energy](@ref nemde-energy) |
| 14 | Unit availability | 370 | [Energy](@ref nemde-energy) |
| 16, 17 | MNSP availability and losses | 365 | [Interconnectors](@ref nemde-interconnectors) |
| 19 | FCAS maximum availability | 155 | [FCAS](@ref nemde-fcas) |
| 20 | Joint energy and regulation ramping | 155 | [FCAS](@ref nemde-fcas) |
| 21 | Regulation ramping shared by the two sides of a battery | 155 | [FCAS](@ref nemde-fcas) |
| 22, 23 | Regional energy balance: unserved demand and excess generation | 150 | [Energy](@ref nemde-energy) |
| 24 | FCAS trapezium and joint capacity limits | 70 | [FCAS](@ref nemde-fcas) |
| | Generic constraints | Set per constraint | This chapter |
| 53 | Tie-breaking | 0.000001 | This chapter |

Read from the top, the table says what NEMDE protects most. It leaves demand unserved
(150) before it exceeds a unit's declared availability (370), and it exceeds availability
before it asks a unit to ramp faster than it can (1155). Generic constraints carry their
own factor, and most network limits rank below the regional energy balance. The schedule
lists further items that are outside these chapters.

![Constraint violation penalty factors on a logarithmic scale grouped by priority tier](nemde_prices-4.png)

*CVP factors from AEMO's schedule on a logarithmic scale (multiples of the market price
cap). When constraints conflict, lower factors yield first; factors above 1 outrank any
energy offer.*

## Offers at the same price

When two offer bands in a region have the same price, the cost is the same whichever one
is used, and a linear programme would pick arbitrarily. NEMDE instead shares the dispatch
between them in proportion to their size. Two bands ``a`` and ``b`` are **price-tied** if
their loss-adjusted prices are within 0.000001 dollars per MWh of each other. For each
tied pair NEMDE adds:

```math
\frac{q_a}{Q_a}-\frac{q_b}{Q_b}+\sigma_{ab}^{+}-\sigma_{ab}^{-}=0.
```

The constraint asks that both bands be used to the same fraction. Its slacks carry the
smallest factor in the schedule, item 53, so any other constraint overrides it. A band
held back by a ramp limit or a network constraint breaks the tie.

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** item 53 lists a CVP factor of `0.000001` and does not state the unit of the
    slack. **AustralianElectricityMarketsSimulations:** assumes the factor is itself a price, and
    prices tie-breaking slacks at `TIE_BREAK_CVP_FACTOR` (`1e-6` \$/MWh) directly, without
    multiplying by `MPC`. NEMDE's solver files (`NemSpdOutputs`) agree: they list a
    `TieBreakPrice` of `1E-6` beside penalty prices already multiplied by `MPC`.

Tie-breaking applies to energy offers and bids only. Equally priced FCAS offers are
dispatched in whatever proportion the solver arrives at.

For example, two generators each offer a band at \$50/MWh, of 100 MW and 50 MW, and 90 MW
is needed from them. Tie-breaking gives 60 MW and 30 MW, 60 per cent of each.

![Comparison of arbitrary LP dispatch, NEMDE proportional tie-breaking and a constrained tie break for two equally priced bands](nemde_prices-6.png)

*Three ways to clear 90 MW from two bands offered at \$50/MWh (100 MW and 50 MW). NEMDE
tie-breaking clears 60 per cent of each band unless a tighter constraint caps one band.*

## From the solution to prices

### Energy

The price of energy in a region is the marginal value ``\lambda_r`` of its energy
balance: the change in the objective if the region's demand rose by 1 MW. The objective
is in dollars over an interval of ``h`` hours, so the price in dollars per MWh is

```math
P_r=\frac{\lambda_r}{h}.
```

With no binding network constraint and no interaction with FCAS, this is the loss-adjusted
price of the most expensive band in use. With a binding constraint it need not be the price of any
single offer. Serving one more MW may mean raising one unit and lowering another to keep
within the limit, and the price is the net cost of that combination.

This is also why a unit can be dispatched while its offer is above the regional price, or
left idle while its offer is below it. A generic constraint is forcing the outcome. Every
unit in the region is still settled at the regional price times its loss factor.

### FCAS

The price of an FCAS service in a region is the sum of the marginal values ``\mu_g`` of
the generic constraints that require that service from that region. More than one usually
applies: a requirement for the whole market, and one for a region that could be cut off.
See [FCAS prices](@ref fcas-pricing).

### What the published price adds

The price from the optimisation is published as the **regional original price (ROP)**. In
most intervals it is the marginal value of the dispatch solve. In two cases it comes from
another solve.

- **Over-constrained dispatch.** If a constraint was violated, the marginal values contain
  penalty prices, which are not market prices. AEMO relaxes the violated constraints and
  solves again to obtain prices.
- **Intervention.** If AEMO has directed a participant, prices come from a second solve
  that removes the effect of the direction.

The **regional reference price (RRP)**, used for settlement, is the same number as the ROP
in most intervals. It differs when a limit on prices applies.

- **Cap and floor.** The price is limited to the market price cap and the market floor
  price.
- **Administered pricing.** After a sustained run of high prices, a lower administered
  cap applies.

The interval ending 14:05 on 15 January 2025 shows both steps. Six constraints were
violated. NEMDE's solver file (`NemSpdOutputs`) relaxes each by its violation plus 0.01 MW.
The marginal value of the Queensland lower 6-second requirement falls from \$140,000 in the
first solve to \$108,243.70 in the re-run, which is the published ROP. The RRP is \$17,500,
the market price cap.

AEMO describes these steps in its
[Dispatch Procedure](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf).

### How the run implements it

**ROP.** The prices are the marginal values of the dispatch run, from a linear programme with the
integer decisions fixed. The dispatch run is solved again when it violates a network, FCAS or
interconnector limit and a price reaches the market price cap or an energy price the market floor
price (Dispatch Procedure, §5.1). Each violated limit is relaxed by its violation plus 0.01 MW. The
re-run sets the prices only: targets, flows and violations stay those of the first solve. Pass
`ocd_rerun = false` to `nem_dispatch_sequence` for the prices of the first solve.

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** relaxes the violated constraints until the interval is no longer
    over-constrained. The procedure does not say by how much after the first re-run, or how an
    equality constraint is relaxed. **AustralianElectricityMarketsSimulations:** relaxes by the
    remaining violation plus 0.01 MW, up to five times, and an equality constraint on its violated
    side only. When no re-run resolves the interval, its prices are those of the first solve and
    a warning names it.

**RRP.** `read_solved_prices` and `read_solved_fcas_prices` return it beside the ROP. The energy
price is limited to the market price cap and the market floor price. In an administered price
period it is limited to the administered price cap, \$600/MWh since 1 December 2022, and the
negative of it. The price of a region that exports towards a capped region is then limited to the
capped price divided by the average loss factor of the flow between them, so that it is no higher
than what the flow earns. AEMO sets this out in its
[Inter-Regional Price Scaling Guide](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/inter-regional-price-scaling-guide.pdf).
FCAS prices are limited to the cap and are never negative.

Pass `administered = read_administered_periods(db, date_range)` for a period with administered
pricing. The function reads the flags of `DISPATCHPRICE`, because the prices of the preceding
seven days that trigger a period are not part of a run.

!!! note "Assumption in AustralianElectricityMarkets"
    **AEMO:** scales prices away from a region at the market floor price as well as from a
    capped one. **AustralianElectricityMarkets:** mirrors the rule for capped regions.
    The rule for capped regions reproduces the prices published in June 2022; no published
    interval was used to check the rule for the floor. The average loss factor is limited to
    between 1/1.5 and 1.5, the extreme ratio of those published prices. Only regulated
    interconnectors count.

**Intervention.** In an interval with an intervention AEMO publishes two runs. The physical run has
the targets, and the pricing run removes the effect of the direction. `nem_system` reads the inputs
of the pricing run by default, so the solved prices correspond to the published ones. Pass
`intervention = 1` to replicate the physical run.

!!! note "Deviation in AustralianElectricityMarketsSimulations"
    **AEMO:** sets prices from a published schedule while a market is suspended, and declares
    administered price periods from the sum of the prices of seven days.
    **AustralianElectricityMarketsSimulations:** does not apply suspension prices, and takes the
    administered price periods from the published flags. An administered interval before the
    first price that the cap changed on that day is not flagged.

## A worked example

One region has a demand of 250 MW and two generators: G1 offers 200 MW at \$30/MWh and G2
offers 200 MW at \$80/MWh. A network constraint limits G1's output: ``p_{G1}\le 180``.

G1 is dispatched to 180 MW, its limit, and G2 supplies the remaining 70 MW. One more MW of
demand must come from G2, so the regional price is \$80/MWh. G1 has 20 MW of offers below
the price that are not dispatched: it is constrained off.

The constraint's marginal value is the saving from relaxing it by 1 MW: one MW moves from
G2 to G1, saving \$80 less \$30, or \$50 per MWh. Over a five-minute interval that is
``50/12`` = \$4.17.

Now suppose G2 has only 60 MW available. Supply falls 10 MW short. The cheapest violation
decides the outcome. If the network constraint has a factor of 30, below the energy
balance's 150, NEMDE exceeds the network limit by 10 MW and serves all demand.

![Worked example showing constrained-off generation, constraint shadow price and CVP-ordered network violation versus load shedding](nemde_prices-8.png)

*Worked example with 250 MW demand, G1 (200 MW at \$30/MWh) capped at 180 MW and G2 (at
\$80/MWh). Left: G1 has 20 MW constrained off below the \$80/MWh price and the constraint
shadow price is \$50/MWh. Right: when G2 has only 60 MW available, violating the network
constraint (CVP 30) is cheaper than leaving 10 MW of demand unserved (CVP 150).*

## References

- AEMO, [Constraint Formulation Guidelines](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/constraint-formulation-guidelines.pdf), §§4-5: structure and sign conventions of generic constraints.
- AEMO, [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf): all penalty items.
- AEMO, [Dispatch Procedure](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf): over-constrained dispatch and pricing.
- AEMO, [MMS Data Model Report](https://visualisations.aemo.com.au/aemo/nemweb/MMSDataModelReport/): column definitions.

## [Where the data lives](@id nemde-prices-data)

The **Table** column is the MMSDM table and the cache directory; see
[the cache layout](@ref nemde-data).

| Symbol | Quantity | Table | Columns | Time key | Role |
| --- | --- | --- | --- | --- | --- |
| ``g`` | Constraints active in the interval, and the version in force | `DISPATCHCONSTRAINT` | `CONSTRAINTID`, `GENCONID_EFFECTIVEDATE`, `GENCONID_VERSIONNO` | Interval end | Input |
| ``b_g`` | Right-hand side | `DISPATCHCONSTRAINT` | `RHS` | Interval end | Result, used as input |
| | Sense of the constraint | `GENCONDATA` | `CONSTRAINTTYPE` | Effective date (`EFFECTIVEDATE`, `VERSIONNO`) | Input |
| ``v_g`` | Penalty factor of the constraint | `GENCONDATA` | `GENERICCONSTRAINTWEIGHT` | Effective date | Input |
| ``w_{g,u}``, ``w_{g,u,j}`` | Unit coefficients, for energy or an FCAS service | `SPDCONNECTIONPOINTCONSTRAINT` | `CONNECTIONPOINTID`, `BIDTYPE`, `FACTOR` | Effective date | Input |
| | Regional coefficients | `SPDREGIONCONSTRAINT` | `REGIONID`, `BIDTYPE`, `FACTOR` | Effective date | Input |
| ``w_{g,i}`` | Interconnector coefficients | `SPDINTERCONNECTORCONSTRAINT` | `INTERCONNECTORID`, `FACTOR` | Effective date | Input |
| | Unit at each connection point | `DUDETAILSUMMARY` | `DUID`, `CONNECTIONPOINTID` | Effective date (`START_DATE`, `END_DATE`) | Input |
| ``\mathrm{MPC}`` | Market price cap | `MARKET_PRICE_THRESHOLDS` (not cached) | `VOLL` | Effective date | Input |
| ``\mu_g`` | Marginal value, left-hand side and violation | `DISPATCHCONSTRAINT` | `MARGINALVALUE`, `LHS`, `VIOLATIONDEGREE` | Interval end | Result |
| ``P_r`` | Energy price from the optimisation | `DISPATCHPRICE` | `ROP` | Interval end | Result |
| | Energy price after adjustments | `DISPATCHPRICE` | `RRP`, `APCFLAG` | Interval end | Result |
| | FCAS prices | `DISPATCHPRICE` | `<SERVICE>ROP`, `<SERVICE>RRP` | Interval end | Result |
| ``p_u`` | Energy target | `DISPATCHLOAD` | `TOTALCLEARED` | Interval end | Result |

The three coefficient tables are matched to the constraint by the triple of identifier,
effective date and version number published in `DISPATCHCONSTRAINT`. They are written only
when a constraint changes, so the rows for a current interval can sit in an archive month
years earlier.

The dispatch tables hold one row per interval in normal operation, with `INTERVENTION = 0`.
During an intervention they hold two: `INTERVENTION = 1` is the physical dispatch and
`INTERVENTION = 0` is the pricing solve.
