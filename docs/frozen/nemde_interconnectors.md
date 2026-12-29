<!-- frozen source=04aaaf861aa6a46caebf3fcc8dbc34b4a8001b01c6f3d332fbd316bdbbaba3fa -->
```@meta
EditURL = "../../literate/formulation/nemde_interconnectors.jl"
```


# [Interconnectors and losses](@id nemde-interconnectors)

The five NEM regions are joined by a small number of transfer paths. NEMDE does not model
the lines inside a region. It models each path between two regions as one
**interconnector** with a single flow variable, and accounts for the power lost on the way.
Symbols follow the [notation table](@ref nemde-notation).

## The interconnectors

| Identifier | Joins | Common name |
| --- | --- | --- |
| `NSW1-QLD1` | New South Wales and Queensland | QNI |
| `N-Q-MNSP1` | New South Wales and Queensland | Terranora |
| `VIC1-NSW1` | Victoria and New South Wales | VNI |
| `V-SA` | Victoria and South Australia | Heywood |
| `V-S-MNSP1` | Victoria and South Australia | Murraylink |
| `T-V-MNSP1` | Tasmania and Victoria | Basslink |
| `NSW1-SA1` | New South Wales and South Australia | Project EnergyConnect, from 1 October 2026 |

With `NSW1-SA1`, New South Wales, Victoria and South Australia form a loop. The
[benchmark](@ref benchmark) covers 2025 only, so it does not test the loop.

Each interconnector has a defined direction, from one region to the other. Its flow
``x_i`` is positive in that direction and negative against it.

Most interconnectors are **regulated**: they earn a regulated revenue, offer nothing into
the market, and NEMDE is free to set their flow. A **market network service provider
(MNSP)** instead offers transfer capacity at a price, like a generator. Terranora and
Murraylink are regulated, although their identifiers contain "MNSP". Basslink is an MNSP
until 30 June 2026 and regulated from 1 July 2026. The kind in force over a run is read from
`INTERCONNECTORCONSTRAINT`, so a run before that date models Basslink's offers.

## Flow limits

Each interconnector has an export limit ``\overline x_i`` in its defined direction and an
import limit ``\underline x_i`` against it. The import limit is a negative number:

```math
x_i-\sigma_i^{\mathrm{sur}}\le \overline x_i,\qquad
x_i+\sigma_i^{\mathrm{def}}\ge \underline x_i.
```

The slacks ``\sigma`` allow a limit to be exceeded at a penalty factor of 1150, item 5 of
AEMO's [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf).
In practice the binding limits on an interconnector usually come from generic constraints,
which combine its flow with the output of nearby units; see
[Violations, tie-breaking and prices](@ref nemde-prices).

## Losses

### The loss equation

Power is lost in transit, and the loss grows faster than the flow. Each year AEMO
publishes, for each interconnector, a **marginal loss factor** equation: the loss caused
by one more MW of flow, as a linear function of the flow and of regional demand:

```math
\mathrm{MLF}_i(x)=k_i+m_i\,x+\sum_rd_{i,r}D_r.
```

``k_i`` is a constant close to 1, ``m_i`` is the flow coefficient, and ``d_{i,r}`` are
demand coefficients for the regions whose demand affects this interconnector. A value of
1.04 means that the next MW sent loses 0.04 MW.

The total loss is the marginal loss, ``\mathrm{MLF}_i-1``, added up from zero flow:

```math
L_i(x)=\int_0^x\big(\mathrm{MLF}_i(y)-1\big)\,dy
=\Big(k_i-1+\sum_rd_{i,r}D_r\Big)x+\tfrac12m_i\,x^2.
```

The loss is zero at zero flow and quadratic in the flow. AEMO states this integration in
its [Marginal Loss Factors for 2025-26, §4, p. 60](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/loss_factors_and_regional_boundaries/2025-26-marginal-loss-factors/marginal-loss-factors-for-the-2025-26-fin-year.pdf?la=en).
The demand ``D_r`` here is the region's demand at the start of the interval plus the
forecast change over the interval. These interconnector loss equations are separate from
the per-unit loss factors that adjust offer prices in
[Energy bids and participants](@ref nemde-energy).

### A piecewise-linear curve

A linear programme cannot hold a quadratic term, so the curve is replaced by straight
segments between published **breakpoints** ``X_{i,0}<X_{i,1}<\dots`` on the flow axis.
Write ``\ell_{i,n}=L_i(X_{i,n})`` for the loss at breakpoint ``n``. Between two adjacent
breakpoints the loss follows the chord:

```math
L_i(x)=\ell_{i,n-1}+\frac{\ell_{i,n}-\ell_{i,n-1}}{X_{i,n}-X_{i,n-1}}\,(x-X_{i,n-1}),
\qquad X_{i,n-1}\le x\le X_{i,n}.
```

The slope of each chord approximates the marginal loss on that segment. Because the true
curve is convex, a chord lies above it everywhere between its two ends. A chord that
spans zero flow therefore shows a small positive loss at zero flow.

!!! note "Assumption in AustralianElectricityMarkets"
    **AEMO:** the loss equation is defined by integration from zero flow. The published
    documents do not say how the breakpoint values are placed.
    **AustralianElectricityMarkets:** assumes the piecewise curve passes through zero. When a chord
    spans zero flow, every breakpoint value is lowered by that chord's value at zero. Slopes,
    and therefore marginal losses, are unchanged.

![Quadratic loss curve with its chords, as placed and shifted to zero at zero flow](nemde_interconnectors-4.png)

*Constructed coefficients. The chord from -50 to 50 MW reads 1.25 MW at zero flow.
Subtracting 1.25 MW from every breakpoint value moves the curve down and keeps its slopes.*

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** the published documents do not describe how NEMDE enforces segment order.
    NEMDE's solver files (`NemSpdOutputs`) set `UseSOS2LossModel`: at most two adjacent
    breakpoints are active, which keeps the loss on the curve.
    **AustralianElectricityMarketsSimulations:** binary segment-fill variables (`InterconnectorLossSegmentFullVariable`)
    force the segments to fill in order, making the problem a mixed-integer programme with
    the same feasible points. Even though the curves are convex, negative regional prices
    require ordering constraints. Prices are taken from a second solve with those binaries fixed.

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** an interconnector's flow limits can be violated at a penalty. The published
    documents do not say whether a flow can then leave the range of the loss breakpoints.
    **AustralianElectricityMarketsSimulations:** the first and last breakpoints bound the flow,
    whatever the flow-limit slacks allow. In the loss model that NEMDE's solver files name
    (`UseSOS2LossModel`) a flow lies between two breakpoints too.

![Three-segment piecewise loss curve showing natural ordering under positive prices and artificial losses without binary ordering variables under negative prices](nemde_interconnectors-6.png)

*Three-segment loss curve on breakpoints 0, 100, 200 and 300 MW (slopes 0.02, 0.06 and
0.10). Under positive prices minimising loss fills segment 1 first; under negative regional
prices an LP without binary ordering variables can jump to segment 3 to burn energy.*

### Who supplies the losses

The losses must be generated somewhere. For a regulated interconnector, a fixed share
``\rho_i`` is assigned to the region the flow is defined from and the rest to the other
region. Each region's energy balance receives:

```math
I_{\mathrm{from},i}=-x_i-\rho_i\,L_i,\qquad
I_{\mathrm{to},i}=x_i-(1-\rho_i)\,L_i.
```

The sending region gives up the flow and its share of the loss. The receiving region gains
the flow less its share. The two terms sum to ``-L_i``: the interconnector consumes its
losses. The share is the one AEMO publishes. For the regulated Basslink it is 0, so Victoria
supplies all of its losses in either direction.

### What losses do to prices

Losses are why two connected regions have different prices even when no limit binds.
Suppose the marginal loss at the current flow is ``\ell'=dL_i/dx``. Sending one more MW
costs the sending region ``1+\rho\,\ell'`` MW and delivers ``1-(1-\rho)\,\ell'`` MW. With
no binding limit on the interconnector, the two regional prices settle where that trade
breaks even:

```math
\lambda_{\mathrm{from}}\,(1+\rho\,\ell')=\lambda_{\mathrm{to}}\,\big(1-(1-\rho)\,\ell'\big).
```

With a marginal loss of 0.04, an even split ``\rho=0.5`` and a sending price of \$50/MWh,
the receiving price is ``50\times1.02/0.98`` = \$52.04/MWh. When a flow limit or a generic
constraint binds, the prices separate further and this relation no longer holds.

![Piecewise marginal losses and implied inter-regional receiving price across flow segments, with a binding limit congestion zone](nemde_interconnectors-8.png)

*Worked-example loss curve ``L(x)=0.0002\,x^2`` with breakpoints at 0, 100 and 200 MW,
``\rho=0.5`` and sending price \$50/MWh. Piecewise slopes hold the implied receiving price
constant on each segment until a binding flow limit decouples regional prices further.*

## An interconnector that offers its capacity

An MNSP submits two offers, one for each direction of flow. Each has ten price bands
fixed for the trading day and band quantities per interval, like an energy offer. Write
``q^d_{i,b}`` for the MW cleared from band ``b`` in direction ``d``, ``Q^d_{i,b}`` for the
MW offered and ``A^d_i`` for the offered availability:

```math
q^d_i=\sum_bq^d_{i,b},\qquad 0\le q^d_{i,b}\le Q^d_{i,b},\qquad q^d_i\le A^d_i,\qquad
x_i=q^{\mathrm{fwd}}_i-q^{\mathrm{rev}}_i.
```

The accepted bands cost ``h\sum_{d,b}c^d_{i,b}\,q^d_{i,b}`` in the objective. An MNSP band
clears when the price difference between the two regions is at least its offer price. The
offer is, in effect, the fee for moving energy across.

The flow ``q^d_i`` is measured at the receiving end. The sending end supplies the flow
plus the whole loss, and each end is referred to its regional reference node by a loss
factor of its own:

```math
I_{\mathrm{send},i}=-\mathrm{LF}^{\mathrm{send}}_i\,(q^d_i+L_i),\qquad
I_{\mathrm{recv},i}=\mathrm{LF}^{\mathrm{recv}}_i\,q^d_i.
```

When the flow reverses, the sending and receiving regions swap, so the loss falls on the
region that is exporting. AEMO describes this convention in its
[Marginal Loss Factors for 2025-26, §5.1, p. 63](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/loss_factors_and_regional_boundaries/2025-26-marginal-loss-factors/marginal-loss-factors-for-the-2025-26-fin-year.pdf?la=en).

![Regulated interconnector versus MNSP regional loss allocation and stepped MNSP offer bands clearing against the inter-regional price spread](nemde_interconnectors-10.png)

*Left: regional balance injections at 150 MW flow and 5 MW loss for a regulated
interconnector (``\rho=0.5``) versus an MNSP (all loss borne by the sending region, before
TLF scaling). Right: an MNSP clears bands whose offer price is below the inter-regional
price spread.*

AEMO's dispatch fixes that region before it solves, from the flow the interval starts with:
the from region when the metered flow ``x^0_i`` is zero or positive, the to region when it is
negative. The rule differs from the exporting region only when a link leaves zero flow in
reverse. The receiving region then supplies the loss, the flow is measured at the sending
end, and the offer still refers to the MW delivered:

```math
I_{\mathrm{send},i}=-\mathrm{LF}^{\mathrm{send}}_i\,q^d_i,\qquad
I_{\mathrm{recv},i}=\mathrm{LF}^{\mathrm{recv}}_i\,(q^d_i-L_i),\qquad
\sum_bq^d_{i,b}=q^d_i-L_i\le A^d_i.
```

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** the loss-factor report charges the loss to the exporting region and does not
    mention the starting flow.
    **AustralianElectricityMarketsSimulations:** follows AEMO's published dispatch. In
    Tasmania's published energy balance from July 2024 to June 2026, all 2,747 intervals that
    start at zero and run in reverse charge the loss to Tasmania, the receiving region. In no
    interval do the starting and dispatched flows have opposite signs.

AEMO's penalty schedule also gives an MNSP a ramp-rate limit (item 4, factor 1155), and
priced violations of its total offer (item 9, factor 1135), its availability (item 16,
factor 365) and its loss equations (item 17, factor 365).

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** MNSP availability and offer limits can be violated at a penalty, the flow is
    ramp-limited, and a fixed loading can be offered. NEMDE prevents circulating flows
    between an MNSP's two directions, but the published documents do not give the rows.
    **AustralianElectricityMarketsSimulations:** models the same rows, each elastic at its
    penalty factor: availability, the offered band quantities, the ramp rate and the fixed
    loading. It assumes a binary variable that allows only one direction to flow in an
    interval.

The loss equations of an MNSP are elastic too: the losses of its two directions can exceed the
loss at its flow, or fall short of it, at the item 17 penalty. AEMO lists a pair of variables for
each direction. Only one direction flows in an interval, so the model has one pair. The loss
equations of a regulated interconnector are hard constraints.

Basslink's physical link cannot operate in a band of low flows around zero, its **no-go zone**,
and its converters have fixed losses. NEMDE models neither. It "will attempt to produce Dispatch
Targets anywhere in the no-go zone"
([Dispatch Procedure, §5.2](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf)),
and the losses in its solver files are the loss curve at the flow, with nothing added.

!!! note "Deviation in AustralianElectricityMarketsSimulations"
    **AEMO:** solves each interval twice, once with Basslink's frequency controller as
    telemetered and once with it off, and keeps the cheaper run (§5.2). The controller decides
    whether Tasmania's FCAS requirements can be met from the mainland.
    **AustralianElectricityMarketsSimulations:** solves once, with the generic constraints and
    right-hand sides AEMO published for the interval.

## A worked example

An interconnector has ``k=1.0``, no demand terms, ``m=0.0004`` per MW and breakpoints at
0, 100 and 200 MW. The loss equation gives ``L(x)=0.0002\,x^2``, so the breakpoint losses
are 0, 2 and 8 MW. The first segment has a slope of 0.02 and the second a slope of 0.06.

At a flow of 150 MW the piecewise loss is ``2+0.06\times50`` = 5 MW. The quadratic gives
4.5 MW; the chord overstates it slightly. With an even split, the sending region's balance
receives ``-150-2.5`` = -152.5 MW and the receiving region's ``150-2.5`` = 147.5 MW. On
this segment, a sending price of \$50/MWh implies a receiving price of
``50\times1.03/0.97`` = \$53.09/MWh.

## References

- AEMO, [Marginal Loss Factors for the 2025-26 Financial Year](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/loss_factors_and_regional_boundaries/2025-26-marginal-loss-factors/marginal-loss-factors-for-the-2025-26-fin-year.pdf?la=en), §§3-5: loss equations, integration and Basslink.
- AEMO, [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf), items 4, 5, 9, 16 and 17.
- AEMO, [MMS Data Model Report](https://visualisations.aemo.com.au/aemo/nemweb/MMSDataModelReport/): column definitions.

## [Where the data lives](@id nemde-interconnectors-data)

The **Table** column is the MMSDM table and the cache directory; see
[the cache layout](@ref nemde-data).

| Symbol | Quantity | Table | Columns | Time key | Role |
| --- | --- | --- | --- | --- | --- |
| | Regions joined and direction | `INTERCONNECTOR` | `INTERCONNECTORID`, `REGIONFROM`, `REGIONTO` | None, one row per interconnector | Input |
| ``k_i``, ``m_i`` | Loss equation constant and flow coefficient | `INTERCONNECTORCONSTRAINT` | `LOSSCONSTANT`, `LOSSFLOWCOEFFICIENT` | Effective date (`EFFECTIVEDATE`, `VERSIONNO`) | Input |
| ``\rho_i`` | Loss share of the from region | `INTERCONNECTORCONSTRAINT` | `FROMREGIONLOSSSHARE` | Effective date | Input |
| ``d_{i,r}`` | Demand coefficients | `LOSSFACTORMODEL` | `REGIONID`, `DEMANDCOEFFICIENT` | Effective date | Input |
| ``X_{i,n}`` | Flow breakpoints | `LOSSMODEL` | `LOSSSEGMENT`, `MWBREAKPOINT` | Effective date | Input |
| ``D_r`` | Demand in the loss equation | `DISPATCHREGIONSUM` | `INITIALSUPPLY` + `DEMANDFORECAST` | Interval end | Input |
| | Battery charging at the start, removed from ``D_r`` | `DISPATCHLOAD` | `INITIALMW` of bidirectional units | Interval end | Input |
| ``\overline x_i``, ``\underline x_i`` | Flow limits; the lower limit is minus `MAXMWIN` | `INTERCONNECTORCONSTRAINT` | `MAXMWOUT`, `MAXMWIN` | Effective date | Input |
| ``c^d_{i,b}`` | MNSP band prices | `MNSP_DAYOFFER` | `LINKID`, `PRICEBAND1` to `PRICEBAND10` | Trading day | Input |
| ``Q^d_{i,b}``, ``A^d_i`` | MNSP band quantities and availability | `MNSP_BIDOFFERPERIOD` | `LINKID`, `PERIODID`, `BANDAVAIL1` to `BANDAVAIL10`, `MAXAVAIL` | Trading day and period (`TRADINGDATE`, `PERIODID`) | Input |
| ``\mathrm{LF}^{\mathrm{send}}_i``, ``\mathrm{LF}^{\mathrm{recv}}_i`` | MNSP loss factors at each end | `MNSP_INTERCONNECTOR` | `LINKID`, `FROM_REGION_TLF`, `TO_REGION_TLF` | Effective date | Input |
| ``x^0_i`` | Metered flow at the start of the interval | `DISPATCHINTERCONNECTORRES` | `METEREDMWFLOW` | Interval end | Input |
| ``x_i``, ``L_i`` | Flow and losses | `DISPATCHINTERCONNECTORRES` | `MWFLOW`, `MWLOSSES` | Interval end | Result |

An MNSP's two directions are stored as two **links**, each with its own `LINKID` and its
own from and to region. Loss equations are revised each financial year, on 1 July.
`LOSSFACTORMODEL` omits the New South Wales demand coefficient of `V-SA` for 2025-26, so the package
takes it from AEMO's 2025-26 Marginal Loss Factors report.
