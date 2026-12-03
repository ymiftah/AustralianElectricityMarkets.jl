# 0120 Validating the open-data nodal network

## Status

In progress. Validates the network of [0119](0119-open-data-nodal-network.md) in layers; each
layer is a script under `scripts/grid_validation/` that writes a report to
`docs/analysis/grid-validation/`.

## What

- The OSM-derived grid has no published reference model to compare against. Validation goes
  in layers, from static inventory to flows:
  1. Static: substations, corridors, circuits and ratings against AEMO's MMSDM `NETWORK`
     package (`NETWORK_SUBSTATIONDETAIL`, `NETWORK_EQUIPMENTDETAIL`, `NETWORK_STATICRATING`).
  2. Injection replay: DC flows from metered unit output against `DISPATCHINTERCONNECTORRES`.
  3. Shift factors against the coefficients of NEMDE thermal constraints.
  4. ISP: node assignment, flow-path equivalents against ISP limits and loss models.
  5. Congestion and implied local prices.
  6. Sensitivity to parameters.

## How

- `scripts/grid_validation/common.jl` downloads MMSDM archive tables outside the parquet cache
  (`PUBLIC_ARCHIVE%23<TABLE>%23FILE01%23<yyyymm>010000.zip`) into `<hive>/GRID/validation/raw/`.
- Layer 1 (`layer1_static.jl`): AEMO substations have names but no coordinates. They are
  matched to every grid substation in the same region whose name Jaccard similarity is at
  least 0.5, after expanding abbreviations. OSM often has a terminal station and a zone
  substation with the same name, so all candidates are kept. An AEMO corridor (circuits
  between two substations at one voltage) is present when the grid joins any candidates at
  that voltage, directly or through tees and unnamed single-voltage substations.

## Result

### Layer 1 (2026-12-03 snapshot against the January 2025 NETWORK tables)

- Substations matched by name: VIC 96%, TAS 89%, NSW 84%, QLD 75%, SA 51%. SA's AEMO list
  is dominated by connection points named after customers or plants.
- Corridor recall where both ends match: 500 kV 80%, 330 kV 88%, 275 kV 73%, 220 kV 72%,
  132 kV 79%, 110 kV 93%, 66 kV 85%. By region at 220 kV and above: TAS 94%, NSW 88%, SA 77%,
  VIC 68%, QLD 67%.
- Keeping one best name match and passing only through tees gave 20% at 500 kV and 56% at
  330 kV. Most of the gap was the measurement, not the network.
- Most remaining misses at 275 kV and above are measurement artifacts:
  - Plant-to-switchyard bays (Gladstone, Stanwell, Callide B and C, Swanbank, Pelican Point),
    where OSM draws plant and switchyard as one substation.
  - Corridors through named intermediate stations (Heywood to Moorabool via Tarrone and
    Mortlake).
- Candidate real gaps to trace: South East to Tailem Bend 275 kV, Davenport to Olympic Dam
  West 275 kV, Coffs Harbour to Lismore 330 kV, and Liverpool, Sydney South and Wallerawang
  330 kV.
- Grid over AEMO normal rating, median by voltage: 500 kV 0.97, 330 kV 1.09, 275 kV 1.17,
  132 kV 1.00, 110 kV 0.89, 220 kV 0.68. Circuit counts agree on 83 to 91% of corridors at
  275 kV and above and on 87% at 132 kV, but only on 48% at 220 kV. The 220 kV table rating
  and circuit inference (mostly VIC and TAS) are the first parameters to revise.

### Layer 1b: unit placement and the MMS station postcode (`layer1b_units.jl`, 2025-01-15)

- The MMS `STATION` table gives every station an address and `POSTCODE`. 920 of 1,012 DUIDs
  reach a four-digit postcode through `DUDETAILSUMMARY.STATIONID`; the rest carry a town name
  (all Snowy Hydro stations, Murray and Tumut, list "COOMA") or nothing.
- The grid cache joins the 2,221 ABS ASGS 2021 postcode areas (POA, CC BY 4.0) of the NEM states
  to the network: `POSTCODE_BUS` lists each bus within 15 km of an area, with distance zero
  inside it (105,109 rows; 6,181 of 6,201 buses lie inside an area). The download is 4.4 MiB of
  boundaries simplified to about 200 m.
- The postcode is often not the site. Of 479 units with both OpenElectricity coordinates and a
  postcode, 86% lie within the area's equivalent radius plus 15 km; the others are head-office
  addresses (Townsville GT under 4000 Brisbane, Snuggery and Port Lincoln under 5000 Adelaide,
  Bayswater under 2140 Homebush, Basslink under 3000 Melbourne). In each case checked the
  coordinates are right, so coordinates stay the primary source and the postcode only locates
  units without them.
- Used alone (area and voltage), the postcode placed BLNKTAS on a Melbourne CBD bus and
  demand-response aggregates on CBD buses. A postcode candidate must therefore also share
  words or trigrams with the station name. With that rule the postcode places 4 units
  (Hastings and the Portland smelter, 492 MW), and no CBD placements remain. The smelter then
  moves to an override (below), leaving the three Hastings units (42 MW).
- Postcode areas are large (median equivalent radius 17 km, median 6 buses inside), so the
  distance term earns half its weight for a postcode location.
- Placement after the change and the overrides: 93.0% of registered MW by coordinates, 1.9% by
  override, 0.1% by postcode and 5.0% on the fallback bus. 67 of the 96 units with a postcode but no coordinates still fall back,
  mostly because no substation in the area shares their name. The fallbacks are farms whose
  private connection runs beyond 15 km (Goyder South, Daydream, Gangarri, Kaban), and the
  Snowy and Murray units with "COOMA" as postcode.
- Three overrides are committed: APD01 to the Alcoa Portland 500 kV switchyard (the postcode
  finds Portland, but the 66 kV zone substation wins on name), and BLNKVIC and BLNKTAS to the
  Loy Yang and George Town converters. Override bus names are OSM way ids, so a snapshot that
  splits or renumbers a way makes the override loader throw rather than misplace the unit.

### OpenElectricity facility locations (investigation, 2026-12-03)

- OpenElectricity (repositories `opennem/opennem`, `opennem/openelectricity`,
  `opennem/openelectricity-python`) curates facility locations in its CMS and serves them from
  `GET https://api.openelectricity.org.au/v4/facilities/` (bearer API key; unauthenticated
  requests answer 401). Each facility has `location` (`lat`, `lng`), `osm_way_id` and
  `boundary`, the OpenStreetMap `power=plant` polygon fetched from the OSM API. The website
  reads the same API with its own key.
- OE links facilities to OSM plants by name within 8 km, with review; its
  `osm_candidates.csv` lists 292 facilities not yet linked (231 never linked, 61 whose link
  gives no polygon).
- The nemdb `facilities_nem.parquet` used until now is a frozen copy of the API's unit fields
  plus a facility point (938 units, 928 located), without `osm_way_id` or boundary.
- The farms that stay on the fallback bus have points more than 15 km from their connection
  substation. A boundary reaches the farm's own switchyard, so candidates are now taken within
  15 km of the boundary when there is one (`FACILITY_BUS`, distance zero inside). The effect on
  real data is pending an API key.

### Layer 1c: the nemdb OpenElectricity snapshot against MMS (`layer1c_oe_mms.jl`, 2025-01-15)

The nemdb parquet (`data_last_seen` up to 2026-03-07; 677 operating, 138 retired and 123 committed
units) is the grid's facility source already. Its unit `code` is the MMS `DUID`:

- Every match is exact; normalising case and punctuation adds none. 513 of 562 registered
  generators (96.1% of MW) and all 30 bidirectional units match. Reserve trader (`RT_`), dummy
  (`DG_`), wholesale demand response, MNSP units and 57 of 83 loads (aggregated VPP and ancillary
  loads, `APD01` smelter) are absent by design.
- The physical generators absent are those OE codes differently: Murray 1 and 2 (14 DUIDs) as
  one unit `MURRAY`, Tumut 1 and 2 (8) as `UPPTUMUT` of `SNOWY2`, `HASTING1-3` as `HASTINGS1-3`,
  Bouldercombe before its bidirectional registration, and the 25 MW `*NL1` station-load units.
- `facility_code` equals `STATIONID` for 80.5% of matched units. 12 OE facilities span several
  MMS stations (stage 1 and 2 farms, `TUMUT3` over `SNOWY`/`SNOWY1`) and 3 stations split over two
  OE facilities (a battery or second stage given its own code).
- Of the OE operating units, 557 were registered on the day and 607 at any time in the cached
  history; the 70 others are batteries and farms registered after it. Committed units have no
  MMS history.

`unit_bus_map` therefore attaches an unlisted DUID to the facility named in the committed
`data/grid/duid_facility_crosswalk.csv` (Murray, Upper Tumut, Guthega, Hastings, Bouldercombe), or
to the facility whose code is its `STATIONID` (the `*NL1` units), before borrowing from siblings.
Murray then took a line tee 2 km from its switching station, so buses at junction substations now
score 0.1 lower: matched MW rose from 93.0% to 95.7% and fallback MW fell from 5.0% to 2.3%.
LUCAS2S2, ROWALLAN and STAPYLTON1 (small, with only a tee candidate) moved to the fallback bus.

### OpenElectricity API facilities against the nemdb snapshot (2026-12-03)

The API returns 1,012 located units in 550 facilities (snapshot: 928 in 528); 391 facilities link
an OSM plant and 339 have a boundary, 337 of them with buses within 15 km. Of 515 facilities in
both, 294 moved more than 100 m and 44 more than 5 km. On 2025-01-15 the boundary places 86.4% of
registered MW, fallback MW falls from 2.3% to 1.4%, and 63 units (10.6 GW) change bus. Most moves
are corrections (Gangarri, Daydream, Rugby Run, Gunning, Gannawarra, Goyder South leave the
fallback bus; MacIntyre leaves Warwick for its own substation; thermal stations reach their own
switchyards). Regressions: Port Augusta Renewable Energy Park and Canunda go to the fallback bus,
and Traralgon network support station lands at Newport.

### Connection points from AEMO's marginal loss factor report (2026-12-03)

AEMO publishes no TNI list with locations (the list lives in MSATS). Its annual MLF report lists every
generating and bidirectional unit with voltage, DUID, connection point id and TNI, and every load connection
point with its location name and TNI. `scripts/grid_validation/mlf_connection_points.py` extracts the
2024-25 report to `data/grid/mlf_connection_points_2024_25.csv` (1,099 rows).

- 516 of 679 units registered on 2025-01-15 match by connection point id and one by DUID; the rest are
  reserve trader and dummy units, or new connection points whose first four characters are their TNI
  (true for 544 of 599 report rows).
- Only 120 units sit on a TNI that has its own load location; for the others the location of a code with the
  same first three characters, or of the connection point's first four, is a hint (`SDAP` to Davenport,
  `VRCS` to Red Cliffs). Hints are ambiguous (`QCA*` covers Callide and Calliope River, `QBR*` Braemar and
  Kumbarilla Park), so they only place units that would otherwise fall back.
- A first version made the units of a TNI vote for a common bus. Embedded farms on one TNI have disjoint
  candidates, the vote diluted every score below acceptance, and Morwell TS lost to Bald Hills because the
  terminal station earns no distance credit. The vote was replaced by the rule below.

`unit_bus_map` now places a unit, in order: override (which also fixes its TNI's bus); the substation
matching its TNI's own load location (within 80 km of its located units, at the bus nearest the connection
voltage); its own candidates, scoring the TNI name next to the station name and preferring the report's
connection voltage to `VOLTLEVEL`; a hint location; the region's main bus. A plant boundary with no
acceptable bus now falls back to the facility point (PAREP's boundary is mislinked). On 2025-01-15: boundary
84.5% of MW, point 9.7%, connection point 3.4%, override 2.0%, fallback 0.4% (Kaban and Rowallan, whose
substations OSM lacks, and aggregated demand response). Embedded generators move to their TNI substation
(Morwell, Ballarat, Terang, Lilyvale, Muswellbrook, Tyabb); 90 placements used a TNI name and all land on a
substation of that name. Crowlands Terminal Station is 16 km from its farm's point and is an override.

### Layer 2: DC flow replay against metered interconnector flows (`layer2_flows.jl`, June 2026)

60 dispatch intervals (03:00, 09:00, 13:00 and 19:00 on every other day). Every unit injects its
`INITIALMW` at its mapped bus (loads negative), the three DC links carry their metered flow, and each
region's demand (its injections less its metered net export, so losses and unscheduled output are inside
it) is spread over its load participation buses. The DC model (`dc_model.jl`) is a per-island B matrix on
the grid's `x_pu`, with each island's imbalance spread over its own load buses. Three NSW buses whose units
are all registered in VIC1 (around Buronga and Red Cliffs) are relabelled to VIC1.

AEMO meters EnergyConnect inside V-SA (South Australia to Victoria) and VIC1-NSW1 (Victoria to New South
Wales). Compared on that basis, the replay as built matches all three AC interconnectors: NSW1-QLD1 RMSE
19 MW (r 0.998; QNI plus Terranora, since Directlink's ends share a region), VIC1-NSW1 49.5 MW (r 0.997),
V-SA 57 MW (r 0.983). Compared against Heywood alone, V-SA is off by 177 MW: the flows split between Heywood
and EnergyConnect, and AEMO publishes only their sum.

With every region balanced on its metered exports, the metered quantities depend on topology, not
impedances. Scaling transformers (x0.5, x2), 66 to 132 kV lines (x0.5, x2) or 275 to 500 kV lines (x1.25)
leaves every comparison unchanged. Topology does change them: opening the 66 and 110 kV border ties raises
VIC1-NSW1's RMSE to 92 MW and NSW1-QLD1's to 34 MW, and dropping lines below 110 kV strands 1.1 GW and
raises VIC1-NSW1's RMSE to 250 MW. As built, about 100 MW of participation-weighted demand sits on buses
outside the mainland and Tasmanian networks; no dispatched unit does. The low-voltage border ties stay.

### Layer 3: grid sensitivities against NEMDE thermal constraint factors (`layer3_constraints.jl`, June 2026)

The 50 system-normal ("Out= Nil") thermal constraints binding most often in June 2026. The monitored line
and the tripped line are named in each constraint's `GENCONDATA` description. They are resolved to the
least-reactance grid corridor between the two named substations, searching the constraint's region first
and then the whole NEM, and keeping every substation within 0.1 of the best name score. The grid's
post-contingency sensitivity of each connection point is `PTDF(m, unit) - PTDF(m, regional reference node)`,
plus the LODF term for the trip. It is compared scale-free with the `SPDCONNECTIONPOINTCONSTRAINT` energy
factors: R² of the proportional fit through the origin, and the correlation.

A monitored or tripped element is a line between two named substations or a transformer named by
substation and voltage pair ("Robertstown 275/132kV TX"). A trip resolving to the monitored branch is its
parallel circuit inside the same grid branch, and adds no outage term.

A line resolves to the first branch of the path between its two named substations, at the voltage the
description states, that passes through the fewest other substations and then has the least reactance.
The first version took the least-reactance path at any voltage. It put the Bouldercombe to Calliope River
trip on the route through Raglan and Larcom Creek, in series with the monitored line (R² 0.11), and put
"Snowtown" on the Snowtown 2 wind farm's 275 kV substation instead of the 132 kV Snowtown substation.

A name no grid substation matches falls back to the buses of the placed units whose station name matches:
OSM rarely names the switchyards of wind and solar farms, and AEMO names tees after them ("Suntop Tee").
A name also matches a substation whose name holds all its words ("Mullumbimby" in the Directlink
converter's name). A tripped element takes out one circuit of its grid branch, a partial outage of
`1/circuits` of it: Δf_m = α PTDF_mk / (1 − α PTDF_kk) f_k with α the tripped fraction, the LODF at α = 1.
Tripping the whole double-circuit branch made Bango radial from Cowra.

On the revised build (below), 32 constraints resolve. 4 descriptions do not parse (numbered circuits with
no endpoints, limits that are not overloads), 3 name a substation that neither OSM nor a unit's station
carries (Crudine Ridge to Ilford Tee, Liddell East, West Wyalong 132 kV), 2 trips do not resolve, and 8
have fewer than three placed units: Canberra to Queanbeyan (N>NIL_977_976) and Mullumbimby to Dunoon now
resolve, but their factors are on loads or Directlink, not units. As built, the median R² is 0.974, the
mean 0.918, 30 of 32 are above 0.8, and the median correlation is 0.958. The transformer constraints
(Robertstown, South East, South Morang twice) fit at 0.94 to 1.0. Suntop Tee to Wellington (N>NIL_94K_1),
bound in 240 of the month's intervals, fits at 0.9997 through the Suntop solar farm's bus. The fits below
0.8:

- N>NIL_999_9GL (Cowra to Bango on trip of Bango to Yass, R² 0.21): AEMO's factors give the two Bango
  wind farms opposite signs (+1.0 and −0.28), so they connect on opposite sides of the monitored line; the
  grid places both on one switchyard bus.
- S>NIL_HUWT_STBG (R² 0.33) weighs three connection points on a radial line whose factors are near
  equal, where R² carries no information.

The variants move the fit little:

| variant | median R² | mean R² | median r |
| --- | --- | --- | --- |
| as built | 0.974 | 0.918 | 0.958 |
| transformers x0.5 | 0.973 | 0.917 | 0.979 |
| transformers x2 | 0.975 | 0.910 | 0.956 |
| 66 to 132 kV x0.5 | 0.970 | 0.916 | 0.969 |
| 66 to 132 kV x2 | 0.974 | 0.914 | 0.957 |
| 66 kV dropped | 0.978 | 0.915 | 0.947 |

No variant beats the defaults by more than the spread between constraints, so the defaults stay. The
per-voltage line reactances and the generic transformer impedance reproduce the shape of AEMO's constraint
factors on the corridors that bind most.

### Topology revision

The first build's misfits and its 257 dangling ends traced to how OSM ways meet:

- **Shared towers.** OSM draws the circuits of a multi-circuit line as separate ways that share tower
  nodes, and lines that cross share a node too. Every shared node became a junction, so the ACT 132 kV
  route from Canberra to Queanbeyan ran through 47 junctions, and parallel circuits split into short
  segments. A shared node is now a junction only where at least one way ends there.
- **Parallel ways.** Segments between the same two nodes at one voltage, with lengths within 20%, merge
  into one with their circuits summed (2,299 merged). Degree-two contraction repeats after each merge.
- **Way ends beside a line.** A way end shared with no other way and outside any substation joins the
  nearest vertex of another way of its voltage within 50 m (194 joined; dangling ends fall from 257 to 186).
- **Spans with a different circuit count.** Every circuit passes through a degree-two junction, so
  different circuit counts on its two sides are a mapping gap: a span drawn with fewer ways than the line
  carries, or a short multi-way stub. Contraction keeps the longer side's count (928 junctions). Taking
  the larger count instead raised 132 kV circuit-km from 22,600 to 28,800 and the share of 132 kV
  corridors with more circuits than AEMO from 9% to 34%; the longer side keeps circuit-km at the first
  build's levels.

- **Lines passing over a substation.** Every way vertex within 50 m of a substation ring joined it, so a
  220 kV line passing over a 66/22 kV zone substation was cut there and given a 220 kV bus (Eildon to
  Thomastown through the Rubicon A, Kinglake and Doreen zone substations; Bannaby to Sydney West through
  Mamre). An interior vertex now joins only a substation that operates at the way's voltage: by its
  `voltage` tag, or because a way of that voltage ends in it. Way ends join the nearest substation as
  before. This removes 130 buses.

The network falls from 6,201 buses and 9,510 lines to 3,399 and 4,023. Corridor recall rises at 500 kV
from 80 to 90%, at 330 kV from 88 to 93% and at 220 kV from 73 to 81%; 275 kV stays at 73%. Layer 2's
errors are unchanged (NSW1-QLD1 19 MW RMSE, VIC1-NSW1 with EnergyConnect 49 MW, V-SA with EnergyConnect
57 MW).

The corridors still missing at 220 kV and above are of three kinds. Some are internal: both AEMO names
match one OSM substation (Jeeralang, Stanwell, Pelican Point, Gladstone, Swanbank E). Some are cut by
real substations that AEMO's equipment list does not name as their ends (Tarrone, Haunted Gully and
Cressy on Heywood to Moorabool; Black Range on South East to Tailem Bend; Mokota, Mount Gunson,
Waddamana, Blyth West). The rest are name matches of the check, not grid gaps: AEMO's Liverpool is the
330 kV Liverpool bulk supply substation, which the grid has, but the check matches West Liverpool (132 kV).
26 dead-end junctions remain at 220 kV and above, most under 3 km into power-station switchyards that
OSM does not map as substations.

Per-circuit currents from 110 to 500 kV are now AEMO's median normal rating per circuit at each voltage
(`NETWORK_STATICRATING`, January 2025): 3.6 kA at 500 kV, 2.3 at 330, 1.5 at 275, 1.17 at 220, 0.8 at 110
and 0.63 at 132. Median grid ratings are then within 7% of AEMO's at 132, 220 and 500 kV. They run 25 to
36% high at 275 and 330 kV, where corridors with more circuits than AEMO lists rise from 3% to 36% at
275 kV. These are South Australia's 275 kV double-circuit towers (Tailem Bend, Tungkillo, Para, Davenport),
whose two circuits AEMO lists between different substations. Merging their parallel ways puts two
circuits in each corridor where AEMO has one.

Geoscience Australia's services return HTTP 403 from the build machine, so this snapshot has no GA
conflation: no voltages filled and no lines added.

### Report

`benchmarking/report/grid_validation.qmd` renders the four layers as one report (network map, corridor
recall, placement by method, metered against modelled flows, constraint fits), from the analysis files
the layer scripts write to `<hive>/GRID/validation/analysis/`.

## Next

- Split merged double-circuit ways where AEMO lists the circuits between different substations (South
  Australia's 275 kV). OSM's `route=power` circuit relations would give each circuit's ways, but South
  Australia has 3 of them (Victoria 338, NSW 142, Tasmania 90, Queensland 55); AEMO's circuit names in
  `NETWORK_STATICRATING` are the other source.
- Layer 3 over interconnector constraints (`SPDINTERCONNECTORCONSTRAINT`) and outage constraints.
- Line-specific ratings from `NETWORK_STATICRATING` where a grid line matches an AEMO line.
- Geoscience Australia conflation once its service is reachable.
