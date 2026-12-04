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
the grid's `x_pu`, with each island's imbalance spread over its own load buses.

A unit counts in its market region, metered at its connection point: a unit whose bus lies in another
region (Murray and Hume on the NSW side of the border, Murraylink's Red Cliffs end, the Snowy pumps) adds
its output to the boundary flow between its bus's region and its market region, as AEMO's interconnector
metering does. The same holds for demand on a bus whose participation row names another region. An earlier
version relabelled such buses to the unit's region instead; it put the Hume 66 kV bus, which also carries
0.39% of NSW demand (Albury), into VIC1 and left VIC1-NSW1 32 MW off.

AEMO meters EnergyConnect inside V-SA (South Australia to Victoria) and VIC1-NSW1 (Victoria to New South
Wales). Compared on that basis, the replay as built reproduces all three AC interconnectors exactly
(RMSE 0). Against Heywood alone, V-SA is off by 181 MW: the flows split between Heywood and EnergyConnect,
and AEMO publishes only their sum.

The exact match is an identity, not a fit. With every region balanced on its metered net export, the flow
across each boundary of a chain of regions is fixed by the data whenever the network is one connected
island and every injection is counted in the region whose meter sees it. Scaling transformers, 66 to 132 kV
lines or 275 to 500 kV lines leaves every comparison at RMSE 0. The layer tests connectivity and region
accounting: opening the 66 and 110 kV border ties strands 178 MW on islands and raises NSW1-QLD1's RMSE to
27 MW, and dropping lines below 110 kV strands 1.26 GW and raises VIC1-NSW1's (with EnergyConnect) to
227 MW. Impedances are tested by layer 3. The low-voltage border ties stay.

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

Geoscience Australia's map services return HTTP 403 from the build machine. GA's geodatabase download
does not, and `scripts/ga_geodatabase.py` converts it to the build's GA layers (below).

### Layer 4: marginal loss factors against AEMO's transmission loss factors (`layer4_loss_factors.jl`, June 2026)

Layer 2 balances every region on metered flows, so its metered comparisons hold whatever the impedances and
wherever demand sits. Layer 4 tests both. In each replayed interval a branch loses r f² (per unit), so one
more MW injected at bus i and taken at its region's reference node (Sydney West 330 kV, South Pine 275 kV,
Thomastown 66 kV, Torrens Island 66 kV, George Town 220 kV) changes losses by Σ 2 r_l f_l PTDF_l,i; one
solve of the susceptance matrix gives it for every bus. A unit's modelled loss factor is one less that
change, weighted by its output, and is compared with `DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR`. AEMO's factor
is a forecast over a financial year, so the test is its spread across units (the correlation of 1 - MLF);
the slope through the origin of AEMO's 1 - MLF on the model's is the scale of the modelled losses.

The first run found the load allocation wrong. Demand was spread by the rating of the inferred transformers
stepping down into each bus of 132 kV or less: generic ratings, so Tasmania's demand went in equal tenths
to nine substations, Olympic Dam, Davenport and Cultana took 5% of South Australia's each, and the Haunted
Gully and Tarrone wind farm switching stations 2.8% of Victoria's each. The replay then lost 1.3 GW at
midday and 3 GW at 19:00 (on 21 and 29 GW of demand), with Murray's output reaching Canberra and the far
south coast over 132 kV lines at Cooma at five to ten times their rating. Loss factor correlations were 0.03
in New South Wales and -0.03 in Queensland.

Two changes followed:

- **Population and industrial load.** `LOAD_PARTICIPATION` now spreads demand by 2021 Census persons per
  postcode (ABS data API, `C21_G01_POA`), each postcode at the nearest substation that serves load: not one
  OSM tags as generation, traction, compensation or switching, at its lowest bus of 132 kV or less. Eight
  transmission-connected industrial loads (Tomago, Boyne Island, Townsville Zinc, Portland, Bell Bay at
  George Town, Risdon, Boyer, Olympic Dam) first take their approximate mean demand as a share of their
  region's mean operational demand. These MW are rounded public figures, not AEMO data. Tasmania's industrial
  share is 45%, Queensland's 16%, New South Wales' 12%.
- **Connection voltage.** 25 units (4.3 GW) sat more than 10% below the voltage AEMO's marginal loss factor
  report gives their connection point: Stockyard Hill and Macarthur on 132 kV instead of 500 kV, Newport on
  66 kV instead of 220 kV, Callide B on 132 kV instead of 275 kV. Their plant boundary reached the low side
  of their own step-up substation. `unit_bus_map` now moves such a unit to a bus within 10% of its
  connection voltage, at its own substation or else the nearest within 60 km. A first version also tried
  the TNI's named substation and moved Callide B to Calliope River (by its name, 100 km away) and
  Hughenden solar farm to Townsville: TNIs that group embedded solar farms name one site for all.

As built after both, the modelled losses are 1.1 GW at midday and 1.5 GW at 19:00, about 5% of demand. The
correlations of the loss sensitivities with AEMO's are 0.68 in New South Wales (85 units), 0.70 in
Queensland (86), 0.85 in South Australia (59), 0.75 in Tasmania (23) and 0.40 in Victoria (70), whose wind
farms' AEMO factors lie within a few percent of one another. The slopes are 0.47 to 0.93: the modelled
sensitivities run 1.1 to 2.2 times AEMO's. Halving every resistance brings Queensland, Tasmania and Victoria
to slopes of 0.8 to 0.94 but New South Wales to 1.8. The per-kilometre resistances (0.02 Ω at 500 kV to
0.18 Ω at 66 kV) are those of typical conductors, so the defaults stay: the DC replay leaves out reactive
current, and one winter month is set against a yearly forecast. Layer 3 is unchanged by both changes
(median R² 0.975, mean 0.921, median correlation 0.970 from 0.958).

### AEMO circuit counts on matched lines (experiment, 2026-12-04)

Grid lines on the path of exactly one matched AEMO corridor (168 lines, through tees but not through
substations) were given AEMO's circuit count, with impedances and rating scaled, and AEMO's summed normal
rating. 44 of the 168 differed in circuit count, the grid having more in 42. Layer 3 did not move (median R²
0.975 from 0.974, mean 0.917 from 0.920), so the build does not take AEMO's counts. AEMO's ratings would
correct the grid's 25 to 39% excess at 275 and 330 kV for congestion studies, but layer 1 would then compare
AEMO with itself.

### Rounds against reference data (2026-12-04)

Three rounds, each checking the grid against a reference other than OSM.

**Geoscience Australia.** The geodatabase (`150022_00_1.zip`) gives 2,450 line features. OSM covers 94 to
100% of GA's operational line length at 132 to 500 kV in every NEM state, measured as the share of GA
vertices within 200 m of an OSM line of any voltage; Queensland's 110 kV is the exception at 70%. Where
both map a line, OSM route length is 0.77 to 1.0 of GA's. Conflation fills 329 OSM voltages and adds 47 GA
lines, but only lines whose ends both reach an NEM substation survive: Sydney's 330 kV cables (Haymarket
to Sydney South, Beaconsfield West to Sydney South, Rookwood Road to Holroyd), kept as cables from GA's
underground class. The others are in Western Australia and the Northern Territory, or end in the open.
275 kV corridor recall rises from 73.3 to 75.6%.

GA is not ground truth. Matched to OSM lines tagged with one voltage (60% of the OSM way within 200 m of
one GA line), GA's voltage agrees on 97 to 99.5% of the length at 66, 132, 275, 330 and 500 kV, 88% at
220 kV and 81% at 110 kV. Where they differ, AEMO's equipment list (`NETWORK_EQUIPMENTDETAIL`) sides with
OSM on every line checked: Tully to Cardwell is 132 kV (AEMO line 71342, GA 275), Kumbarilla Park to Jordan
is 132 kV (lines 7378 and 7379, GA 275), and Kurri to Telarah ends at a 33/11 kV zone substation (GA 330).
GA's "Monash to Red Cliffs" is Murraylink, drawn as a 400 kV AC line, and Basslink is a 400 kV AC line too.
The build therefore drops GA lines named or located as DC (an end within 1 km of a converter), and GA lines
with an end at an OSM substation whose voltage tag excludes the line's voltage. Murraylink's OSM ends stop
at converter stations that the grid maps apart from their AC substations; a DC end at a node with no AC
line now moves to the nearest AC node within 2 km (`dc_ends_attached`). Before this, Murraylink's Red Cliffs
end was an island, and its flow was spread over that island's load buses.

**AEMO connection points.** Of the 120 transmission node identities (TNIs) with two or more placed units,
19 split their units across substations (5.4 of 56.4 GW). Most are AEMO grouping embedded solar farms under
one virtual TNI (Shepparton, Wellington, Molong, Lilyvale), where each farm's own location is the better
bus. Two look like placement errors: Snowtown North on the 132 kV Snowtown substation while Snowtown South,
under the same TNI, sits at 275 kV; and Kiata wind farm away from Horsham, where Diapur, under the same
TNI, is placed.

**Multi-circuit lines passing a substation.** A double-circuit way that passes through a terminal station
of its voltage was cut there with both circuits, so the station sat in series on both. Where one circuit
enters and the other bypasses it (AEMO lists them between different substations), the grid lost the
bypass. A multi-circuit way that passes a substation now takes one circuit into it and out again, and its
other circuits run on a bypass branch between the nearest way ends or junctions on either side
(`substations_bypassed`, 22). 275 kV corridor recall rises from 75.6 to 77.8%; layer 3 is unchanged.

Restricting substation joins to way ends (no interior vertex joins a substation, even at its own voltage)
was tried and rejected. 220 kV recall rose from 80 to 84%, but layer 3 fell to 32 constraints with a mean
R² of 0.887 (from 0.92), since terminal stations that real lines pass through left the network.

As built after the three rounds: 3,532 buses and 4,198 lines. Corridor recall is 90% at 500 kV, 93% at
330, 77.8% at 275, 80% at 220, 83.2% at 132 and 81.8% at 110 kV. Layer 3 resolves 33 constraints with a
median R² of 0.974 and a mean of 0.920.

### Zone substation demand from the AER RIN responses (2026-12-04)

Distribution networks report each zone substation's maximum demand to the AER every year, in template 5.4 of
their Category Analysis RIN response, published as a workbook on the AER site. `populate_grid` downloads the
2023-24 responses of ten networks (Ausgrid, Endeavour, Essential, Evoenergy, CitiPower, Powercor, Jemena,
AusNet, United Energy, SA Power Networks); `DNSP_SUBSTATION` keeps each zone substation's raw adjusted demand
coincident with its network's peak (MW). Subtransmission substations are left out, since their demand is the
sum of the zone substations they supply. Energex and Ergon Energy publish template 5.4 without substation
names, and TasNetworks lists only 13 substations (227 MW), so Queensland and Tasmania keep population.

Victorian networks other than United Energy name substations by code, which matches the OSM `ref` of the
operator's substation; other names match the OSM substation of the network's states whose name holds every
word of the RIN name and the fewest others. 96 to 100% of the reported demand is located for every network
except Essential (75%: rural names missing in OSM) and SA Power Networks (26%: OSM rarely maps its 11 and
33 kV sites). Each located zone substation's demand goes to the nearest load site, and the region's
unlocated share stays with population: the load share by method is now 86% RIN, 1% population and 12%
industrial in New South Wales, 89%, 0.3% and 10% in Victoria, and 60%, 31% and 9% in South Australia.

Against population, the layer 4 correlations of June move from 0.68 to 0.70 in New South Wales, 0.85 to 0.83
in South Australia and 0.40 to 0.28 in Victoria; the losses at 19:00 fall from 1.5 to 1.3 GW. The Victorian
matches were checked one by one and are right: the change moves load between Melbourne's 66 kV zone
substations (Sunshine, Thomastown and Broadmeadows gain, East Rowville and St Albans lose). The next section
finds the Victorian drop was the test's, not the load's. Layers 2 and 3 do not change.

### Layer 4 test corrections (2026-12-04)

Digging into the Victorian drop found two faults in the test, and ruled out three suspects in the network:

- **Noise.** Bootstrapped over units, the June Victorian correlations spanned 0.08 to 0.47 on RIN weights and
  0.22 to 0.58 on population: the drop was within noise.
- **Meshed 66 kV (ruled out).** Opening the 46 Victorian 66 kV lines that join different terminal stations'
  supply areas (42 areas, each 66 kV bus given to the nearest 220 kV or above transformer by reactance)
  lowered Victoria to 0.20 and Queensland to 0.63 when applied everywhere.
- **Distribution losses (fault).** `TRANSMISSIONLOSSFACTOR` covers the transmission network; an embedded
  generator's losses in the distribution network are its distribution loss factor. The test charged them to
  the transmission factor: Salt Creek, Mt Gellibrand, Kiata and Yendon wind farms on 66 kV lines came out 10
  to 19 points below AEMO. Layer 4 now makes distribution branches lossless: lines OSM tags with a
  distribution network's `operator`, and untagged lines below their region's transmission voltage (220 kV in
  Victoria, 132 kV in New South Wales and South Australia, 110 kV in Queensland and Tasmania); lines tagged
  with a transmission network stay lossy. Classing untagged 132 kV lines as distribution in Queensland, New
  South Wales or South Australia does worse.
- **One winter month (fault).** AEMO's factors are a volume-weighted forecast over the financial year. Layer 4
  now samples every cached month of the year the June factors apply to (nine of twelve, 281 intervals).
- **Industrial loads on the low side, undersized supply transformers (ruled out).** Boyne Island's 850 MW sat
  on its substation's 132 kV bus, and Adelaide's 275/66 kV transformers kept the generic 100 MVA while
  carrying up to 450 MW of through-flow; moving industrial loads to their substation's highest bus and sizing
  transformers to the load below them changed no correlation or slope by more than 0.003.

With both corrections the correlations are 0.73 in New South Wales, 0.66 in Queensland, 0.87 in South
Australia, 0.74 in Tasmania and 0.77 in Victoria, with slopes of 0.92, 0.48, 0.68, 0.45 and 0.93. Over the
year, RIN and population weights give 0.73 and 0.71, 0.77 and 0.80, 0.87 and 0.89 in New South Wales,
Victoria and South Australia, inside each other's bootstrap ranges: loss factors do not choose between them,
and the RIN weights stay the default as measured demand.

Splitting each unit's sensitivity by branch voltage shows Queensland's excess on its 275 kV lines (mean 0.093
against AEMO's 0.054 for the whole region); a least-squares scale per voltage class fitted on four regions
predicts the fifth worse than the uniform resistances, so resistances stay as they are. Queensland's demand is
spread by population and three industrial loads, which leaves out about 1.3 GW of transmission-connected
load: Powerlink's 2025 TAPR (Appendix D compendium, winter central forecasts for 2026) gives 898 MW to coal
seam gas compression at Columboola, Orana, Wandoan South and Kumbarilla Park, 1,226 MW to industrial loads
(Boyne Island and Sun Metals among them), 112 MW to rail supply and 79 MW to mines, and 7.5 GW to Ergon's and
Energex's connection points by name. Placing Queensland's demand by those forecasts (an experiment run
outside the repository, not built) cuts Queensland's mean absolute loss factor error from 0.059 to 0.035 and raises its slope
from 0.48 to 0.63, but lowers its correlation from 0.66 to 0.59: the summed non-coincident peaks overweight
the north, where Mt Stuart and Barron Gorge then exceed 1.

### Network accuracy rounds (2026-12-04, continued)

- **Powerlink's direct-connect loads.** The Queensland entries of `MAJOR_INDUSTRIAL_LOADS` now carry Powerlink's
  2025 TAPR winter central forecasts for 2026 (Appendix D compendium, Table D.17): 898 MW of coal seam gas
  compression shared by Columboola, Orana, Wandoan South and Kumbarilla Park, the industrial group (1,226 MW)
  as Boyne Island 850, Sun Metals 120 and the rest at Yarwun and Gladstone South, 79 MW of mining at North
  Goonyella and Eagle Downs, and 112 MW of rail supply over 15 substations. Industrial loads now sit on their
  substation's highest-voltage bus (Boyne Island at 275 kV, not 132 kV). Queensland's correlation rises from
  0.66 to 0.77 and its slope from 0.48 to 0.62; its mean absolute error falls from 0.059 to 0.039. The Surat
  and Darling Downs units (Roma, Oakey, Braemar, Dulacca, Columboola) had led the errors.
- **Loss factors read at the connection point.** AEMO's factor refers to the unit's TNI; losses on its own
  line to the TNI are not part of it. Musselroe (168 MW) reaches Derby over 49 km of single-circuit 110 kV
  line, and its factor was 0.73 against AEMO's 0.92. `unit_bus_map` now also returns `connection_bus_name`:
  the bus of the unit's TNI, located as its placement step 2 does from the TNI's load location or those
  sharing its code's first three characters (the substation code: TDE1 Musselroe and TDE2 Derby), else the
  unit's own bus. 82 of 746 units read their factor elsewhere than they inject. Layer 4 injects at
  `bus_name` and reads at `connection_bus_name`: Tasmania rises from 0.74 to 0.83 (slope 0.45 to 0.70),
  New South Wales from 0.73 to 0.76 (slope 1.02). Hillston stays at its plant: Darlington Point, its TNI's
  substation, is beyond the 60 km limit.
- **Connection bus checks.** Resolving TNI substations up to 200 km away moved Pelican Point's factor to Port
  Pirie, Hornsdale's and The Bluff's to Berri and Tarong North's to Tennyson (three-letter codes are not
  substation codes in South Australia or for every Queensland TNI); South Australia fell from 0.87 to 0.79,
  so the 80 km limit of placement stays. Reading the factor where a unit's radial spur meets the meshed grid,
  without names, scores about the same (mean absolute error 0.0225 against 0.0224) and so does using the TNI
  only for units on a spur (0.0228); the named TNI stays, although it reads Callide B and C at Calliope
  River rather than Calvale.
- **Placement overrides.** Carwarp Solar Farm (CRWARP1), absent from OpenElectricity, had fallen to
  Hazelwood 500 kV: it is now on Red Cliffs 220 kV. Sun Metals Solar Farm's TNI QTZS is "Townsville South
  (KZ)", the Korea Zinc refinery, not Townsville South: it is now on Townsville Zinc 132 kV. Victoria rises
  from 0.77 to 0.82; the Sun Metals farm stays at 0.86 against AEMO's 1.02, while AEMO gives Mt Stuart, 15 km
  away, 0.95.
- **Plants left on the fallback bus.** Five plants have neither OpenElectricity coordinates nor a postcode and
  had fallen to their region's fallback bus: Kaban Wind Farm (152 MW, far north Queensland) sat at
  Millmerran, Goorambat East Solar Farm (250 MW) at Hazelwood 500 kV. They are now overridden to the nearest
  substation at their connection voltage: Chalumbin 275 kV, Glenrowan 220 kV, Waggamba 132 kV for Gunsynd,
  the 220 kV tee nearest Rowallan and Theodore 132 kV for Royalla. Queensland rises from 0.77 to 0.79 and
  Victoria from 0.82 to 0.84. The other 114 fallback units are reserve traders, dummy generators, virtual
  power plants and aggregated demand response, with no site.
- **OSM low-voltage tags.** `voltage=22000;415` gave a 415 kV bus at Tully that the fallback then placed a
  solar farm on. `_parse_voltages` reads a value below 1000 as kV only when it is a nominal network voltage.

- **TNI sites named by AEMO.** Some TNIs have no load location of their own, and their units sit beyond the 80 km
  limit of the substation that stands for them: QLLV groups the Barcaldine, Clermont and Longreach solar farms,
  and AEMO names it by "Barcaldine Solar at Lilyvale"; QBCG is "Barcaldine PS – Lilyvale", QRMA "Roma PS Unit 7 –
  Columboola", and NDNH (Hillston) shares its prefix with Darlington Point's load location 134 km away. Only
  about five rows name a site this way, so `data/grid/tni_sites.csv` lists the four TNIs with their bus, and
  `unit_bus_map` reads `connection_bus_name` from it before its own rules; placement does not use it. New
  South Wales rises from 0.76 to 0.80 (slope 1.08) and Queensland from 0.79 to 0.81: Hillston's factor moves
  from 0.73 to 0.86 against AEMO's 0.87, Barcaldine's from 0.87 to 0.95 against 0.96.
- **Eyre Peninsula circuits.** Cathedral Rocks and Mt Millar read 0.07 to 0.09 below AEMO. ElectraNet's Eyre
  Peninsula Link (2023) replaced the single 1967 line from Cultana through Middleback and Yadnarie to Port
  Lincoln with double circuits (Cultana to Yadnarie built for 275 kV, run at 132 kV; Eyre Peninsula Upgrade
  PACR, 2025, and the project's EPBC compliance report), but OSM still tags its three ways `cables=3`, and
  AEMO's `NETWORK_EQUIPMENTDETAIL` lists one circuit ID per section. `OSM_CIRCUIT_CORRECTIONS` in the grid
  build sets those ways to two circuits. South Australia rises from 0.87 to 0.90 and its slope from 0.69 to
  0.75; layers 2 and 3 do not change.
- **Layer 3 resolution.** Descriptions that ended a trip at ";" ("Jindera trip; Feedback"), wrote "overload on",
  named the ends only in brackets behind Powerlink codes ("757 or 758 (T174 Terranora to H4 Mudgeeraba)") or
  read "for no contingencies" now parse. A named end with no bus at the line's voltage in the constraint's
  region is looked for in every region ("Mudgee" had stood for Mudgeeraba). The corridor search no longer
  monitors a double-circuit section that ends at a tee where the path continues on one circuit: Wagga to ANM
  (996) shares 4.4 km of towers with the line west from Wagga, and its fit rises from R² 0.36 to 0.91;
  Templers to Roseworthy's trip moves past a tee too (0.88 to 0.98). Skipping every tee instead lowered six
  fits, the tripped 275 kV lines of South Australia among them. The Terranora to Mudgeeraba constraint now
  resolves but has no placed unit; the tripped Emerald to Comet 66 kV line and Liddell East are not in the grid.
- **Where persons live.** Census persons sat at each postcode's area centroid. A large rural postcode's
  centroid is often far from its towns: 7030 (Brighton to the Central Highlands, 3,282 km², 19,720 persons)
  put Brighton's suburbs beside the Waddamana and Tarraleah hydro switchyards, which then served 24 MW of
  Tasmanian demand that Bridgewater serves. The grid build now downloads the OpenStreetMap city, town,
  suburb, village and hamlet nodes and locates a postcode's persons at their centre inside it, each node
  weighted by its `population` tag, else by its rank. Tasmania rises from 0.83 to 0.85 (slope 0.69); the
  mainland regions do not change at two decimals, layer 2 moves by 0.1 MW and layer 3 not at all. TasNetworks'
  RIN response was checked first: its spatial maximum demand lists only 13 Hobart subtransmission
  substations (227 MW) and no zone substation, too few to place the state.
- **Lines sharing towers into a substation.** Where two single-circuit lines join double-circuit towers
  for the last stretch into a substation, OSM ends both on the shared section's first node, and the
  build tied them together there: Calvale to Wurdong (871) and the Calliope River to Wurdong line met at
  one junction 2.4 km from Wurdong, a path from Calvale to Calliope River that does not exist. A
  junction where two segments join a third carrying exactly their summed circuits to a substation is now
  separated, each line running on to the substation; a turn-in, a line cut into a substation over a
  double-circuit section, is the same shape and comes out right. 296 junctions are separated, 109 of them
  at 220 kV and above; a junction whose shared section ends at another junction is left, as the circuits
  cannot be paired. The metrics hardly move: layer 4 keeps its correlations (Victoria's slope 0.91 to
  0.87), layer 3's mean R² stays 0.923, the Calliope River constraints rise from 0.83 to 0.84 and 0.85,
  and two South Australian constraints that bound once fall from 0.97 to 0.94 now that they trip
  Brinkworth to Templers West and Blyth West to Munno Para instead of a junction. Layer 1 loses two AEMO
  corridors that are themselves out of date: the separated lines are AEMO's Canberra to Yass (9) and Upper
  Tumut to Yass (02), where the junction had joined Canberra to Upper Tumut, whose line 01 (listed with no
  rating) now runs through Stockdill; and Brinkworth to Para, cut into Templers West, which AEMO's
  constraints trip as "Brinkworth - Templers West". Circuit-km is unchanged. Pairing the circuits
  across a shared section between two junctions, by the straighter of the two pairings when it is 20%
  shorter, separated only three more sections of 49 and moved no metric; it was left out.
- **Bango, the weakest layer 3 fit.** Cowra to Bango (999) on trip of Bango to Yass (9GL) fits at R² 0.21
  because its two wind farms share one model bus: Bango 973's factor is 1.0 and Bango 999's -0.28. Lines 973
  and 999 each run Cowra to Yass through their own wind farm switchyard; OSM draws the two circuits from
  Cowra as separate ways but ends both in one substation polygon (w1046534016), so the build ties them at one
  bus. Splitting a polygon into one bus per circuit would serve this one constraint; it is not done.
  Tried: sending the second circuit's two connector ways (1302640978, 1302640980) to a copy of the substation
  gave two separate Cowra to Yass circuits, but the fit fell to R² 0.04 with Bango 999 on the copy and 0.13
  (correlation -0.02) with Bango 973 on it, and layer 3's mean fell from 0.923 to 0.921, so it was reverted.
  AEMO's factors do not behave as two independent radial circuits would, and its names cross: the 1.0 on
  line 999 belongs to NBA21B, Bango 973.
- **Resistance from AEMO's line ratings (experiment).** Powerlink builds 275 kV lines with single and
  twin Sulphur conductors (Strathmore to Ross twin, Ross to Chalumbin single), so one per-kilometre
  resistance per voltage over- and understates lines by up to two. On the 144 lines matched to exactly one
  AEMO corridor with ratings, resistance was scaled by the table's per-circuit rating over AEMO's, then by
  that ratio to the power 1.4 (resistance falls faster than ampacity rises with conductor area). Both gave
  the same correlations: New South Wales 0.81 (from 0.80), South Australia 0.92 (0.90), Victoria 0.86
  (0.85), Tasmania 0.84 (0.85), Queensland unchanged at 0.85, with slopes falling (South Australia 0.71
  and 0.69, Tasmania 0.66 and 0.65); layer 3 did not move. A conductor signal would grow with the
  physical exponent, and Queensland's slope, the target, did not change. Not adopted.
- **Sampling (check).** Layer 4 samples every fourth day at 03:00, 09:00, 13:00 and 19:00. Sampling every
  three hours instead moves no regional correlation by more than 0.01 (Silverton 0.828 to 0.833 against
  AEMO's 0.896), so the remaining errors are not a sampling artefact and the cheaper sample stays.
- **Cadia.** Flyers Creek wind farm read 0.951 against AEMO's 1.0047; its TNI shares Orange North's prefix,
  whose load factor is 1.036, a node that imports. Transgrid's 2025 TAPR (Appendix 2) gives its major
  industrial customers, taken out of the bulk supply point forecasts, as 1,081 MW in summer and winter
  (tables A2.11 and A2.12), and lists no distributor supply point at Orange North. `MAJOR_INDUSTRIAL_LOADS`
  held only Tomago (930 MW) in New South Wales; the remaining 151 MW now sits at Cadia Zone Substation, the
  gold mine Orange North supplies. New South Wales rises from 0.80 to 0.82 (slope 1.09): Flyers Creek moves
  from -0.054 to -0.018, Nyngan from -0.018 to -0.013, and Molong solar farm matches AEMO. Layer 3 does not
  move. The same appendix gives Broken Hill's 22 kV supply point 39 MW of summer peak, against the few
  megawatts its RIN zone substations place there.
- **Transgrid bulk supply points (experiment).** The same appendix gives summer maximum demand for about
  100 bulk supply points (tables A2.1 to A2.9, 13.7 GW). Rescaling New South Wales's non-industrial weights
  so each supply point's area (each bus to its nearest located supply point, 13.5 GW located) carries its
  share lowers the correlation from 0.82 to 0.81 (0.80 before Wagga Wagga was located): the forecasts are
  non-coincident peaks, as Powerlink's were. Not adopted.
- **South East South Australia.** The worst South Australian units are the South East's (Lake Bonney
  -0.046, Canunda -0.035, Ladbroke Grove -0.030), where the model placed 47 MW of mean demand from population
  and RIN alone. A 40 MW trial load at Snuggery raises the correlation from 0.90 to 0.92, so the region is
  demand-sensitive. ElectraNet's 2025 TAPR leaves its connection point forecasts to a web page that now answers
  404, and AEMO's South Australian connection point reports answer 403. ElectraNet's revised 2012 connection
  point forecasts (Appendix G of its revenue proposal, on the AER site) list a separately metered Snuggery
  Industrial connection point at 17.2 MW in 2011/12; that site now sits in `MAJOR_INDUSTRIAL_LOADS`. South
  Australia rises to 0.91 (slope 0.77), Lake Bonney to -0.038 and Canunda to -0.027; layer 3 does not move.
  The same appendix gives the other South East connection points (Blanche 37 MW, Keith 25, Mount Gambier 24,
  Kincraig 23, Penola West 12), but as 2011/12 peaks they would repeat the non-coincident peak problem.
- **Darling Downs 110 kV loop (experiment).** Oakey power station reads 0.852 against AEMO's 0.977, the
  largest Queensland error, and most Darling Downs units read 0.03 to 0.10 low. Oakey sits on the 110 kV
  chain Middle Ridge, Tangkam, Dalby, which closes a loop parallel to the 275/330 kV corridor from Braemar.
  Opening Tangkam to Dalby, as if the loop ran open, lowers Queensland from 0.85 to 0.83 and Oakey to
  0.842, so parallel flow on the loop is not the cause. Not adopted.
- **Tasmania's west coast mines (sensitivity).** Savage River and Que carry no demand and Rosebery 0.9 MW. A
  trial 20 MW at Savage River and 15 MW at Rosebery moves the western generators (Mackintosh, John Butters,
  Bastyan, Granville Harbour) by about 0.004 each and leaves Tasmania's correlation at 0.85 (slope 0.69 to
  0.71). Grange Resources' annual reports give no electricity volumes for Savage River or Port Latta. The
  gain is too small to place unsourced loads. Not adopted.
- **Central Queensland circuits (check).** AEMO lists 3 circuits Broadsound to Nebo and Nebo to Strathmore
  where the grid has 4, and 2 Stanwell to Bouldercombe where it has 3. Extra circuits lower impedance and
  would raise the northern factors, while Broadsound solar farm already reads 0.828 against AEMO's 0.925, so
  they do not explain central Queensland's low factors.
- **Energex and Ergon zone substation demand (unavailable).** Their DAPR zone substation forecasts sit in
  spreadsheets on the DAPR map pages, which answer 403 to scripts, as do the 2025 report PDFs. The copy of
  Energex's 2022 DAPR on the AER site leaves Appendix D (substation forecasts) to the map site. Queensland's
  weights stay on population and Powerlink's industrial groups.
- **Black Range series compensation (experiment).** Layer 1 counts South East to Tailem Bend 275 kV as missing
  because the grid routes both circuits through Black Range, the series capacitor station near Willalooka
  added by the Heywood upgrade. ElectraNet's layout drawing for it (AER Heywood review, Attachment H, January
  2014) is "a concept for 50% of line reactance". Halving the reactance of both sections moves Lake Bonney
  by 0.0014, leaves South Australia at 0.91, and moves the layer 3 mean from 0.9229 to 0.9231: little South
  East flow takes the parallel 132 kV path. Not adopted.
  Without the two Bango points the remaining six factors fit the grid closely.
- **Units at load connection points.** A generator at a TNI that also serves load carries the TNI's load MLF:
  AEMO's 2024-25 report lists Sun Metals Solar Farm at QTZS, Townsville South (KZ), with the load's 1.0159,
  Gunning and Cullerin Range at Yass's 0.9317, and the Terang and Ballarat wind farms at their 66 kV load
  factors. A load factor is weighted by the TNI's load, not by the unit's output, so Sun Metals' solar hours,
  when north Queensland exports, read 0.86 against AEMO's 1.02. Layer 4 now averages such units (138 rows in
  the connection point list, 18 of them scored) equally over every sampled interval. Queensland rises from
  0.81 to 0.85 and Victoria from 0.84 to 0.85: Sun Metals moves from -0.16 to -0.09, Nyngan from -0.047 to
  -0.018 and Oaklands Hill from -0.055 to -0.029; Gunning moves from +0.010 to +0.017. A validation change:
  the grid is untouched.
- **Powerlink zone energy (experiment).** Powerlink's 2025 TAPR (Chapter 2, Table 2.13) gives 2024/25
  delivered energy for its 12 zones, and its zone maximum demands (tables 2.14 and 2.15) are coincident with
  the state peak. Rescaling Queensland's participation so each zone (each bus taking the zone of its nearest
  named Appendix D connection point, 74 of 78 located) carries its share of energy raises the slope from 0.65
  to 0.71 but lowers the correlation from 0.85 to 0.71; three groups (north, central, south) give 0.73 and
  0.71. Either way about 4% of the state's load moves from the south to the central zone, and AEMO's factors
  fit the existing split better. Not adopted.
- **Transmission substations that supply distribution directly.** A load site needed a bus at 132 kV or
  below, so Broken Hill STS (220/22 kV in OSM, its 22 kV side below the grid) served nothing, and Broken
  Hill's zone substations went to the nearest NSW site hundreds of kilometres away. A substation whose OSM
  voltage tag includes 19.1, 22 or 66 kV now serves load at its lowest bus; 33 kV is left out, as it is the
  collector voltage of wind and solar farms. Broken Hill and Balranald take their own demand, and Happy
  Valley (275/66 kV) south Adelaide's. No layer moves at two decimals: Silverton wind farm, 0.07 below AEMO,
  rises from 0.825 to 0.828, as Broken Hill's distribution demand is a few megawatts. AEMO's factor there
  (0.896 for wind against 0.844 for Broken Hill solar) reflects night-time flows in south-western New South
  Wales that the replay does not reproduce.

As built, layer 4 now reads 0.82 in New South Wales, 0.85 in Queensland, 0.91 in South Australia, 0.85 in
Tasmania and 0.85 in Victoria, with slopes of 1.09, 0.65, 0.77, 0.69 and 0.88. Layer 3 resolves 34
constraints (from 33) with median R² 0.976, mean 0.923 (from 0.92) and 94% above 0.8.

### Report

`benchmarking/report/grid_validation.qmd` renders the four layers as one report (network map, corridor
recall, placement by method, metered against modelled flows, constraint fits), from the analysis files
the layer scripts write to `<hive>/GRID/validation/analysis/`.

### ISP layer: the ISP sub-regional aggregation (`isp_subregional.jl`)

`ISPSubregionalConfiguration` ([0119](0119-open-data-nodal-network.md)) is checked by
`scripts/grid_validation/isp_subregional.jl [hive [report [date]]] [iasr=<workbook>]` against the ISP 2026 PLEXOS
cache (`populate_isp`, or `build_isp_cache` on extracted archives) and the 2026 IASR workbook (read with
`read_iasr_*` in AEMData). It writes `docs/analysis/grid-validation/isp-subregional.md`. None of its checks fits a
parameter.

Facts about the real PLEXOS cache that shaped the checks:

- Line `Max Flow` and `Min Flow` rows have no band row and are each tagged to a `<region> Hot Day`,
  `<region> Typical Summer` or `<region> Winter` timeslice, which are the IASR peak demand, summer typical and
  winter reference conditions. Per condition the latest `date_from` not after 2026-07-01 applies, undated first.
  PLEXOS equals IASR on every line and condition except CNSW-SNW (PLEXOS 7280 MW from a dated 2025-07-01 row,
  IASR 7030 MW as the sum of its northern and southern limits).
- Node `Load` is a Data File naming `Traces\demand\<node>_RefYear_5000_...`. Demand traces are a separate AEMO
  publication, not in the five release archives, so node demand is not compared.
- `Loss Incr` and `Loss Base` are non-zero only on the three MNSP lines; the loss reference is the IASR loss
  equation `a F + b F^2`, whose quadratic term implies `r_pu = b * base_MVA`.
- Generator and battery capacity is compared like for like: registered MW of units whose DUID names an ISP object,
  against that object's capacity times `Units`. The synthetic `DG_*`/`RT_*` units and unmatched DUIDs are reported
  apart.

Results on the 2026-12-03 grid with the IASR cut-set overrides (`data/grid/isp_node_overrides.csv`, 130
substations: the ends of every cut-set line of the IASR flow-path definitions, the 15 sub-regional reference
substations and 13 disconnected 66 kV islands):

- Structure: every ISP line has a crossing branch except the DC-only Marinus, Basslink and Murraylink; no branch
  crosses a node pair without an ISP line; no bus falls back to its region's reference node. Before the overrides
  Heywood (V-SA) had no crossing branch, 19 branches crossed six impossible pairs (SNW-SQ, SNW-WNV, ...) and 18
  buses fell back.
- Capacity: matched registered over PLEXOS is 0.97 to 1.12 on all 15 nodes.
- Reference nodes: all 15 IASR reference substations carry their node's label.
- Held-out assignment: 100% in every region but VIC1 (94.4%); the propagation-only cases are 100%.
- Ratings: the summed thermal rating of the cut-set is 1.1 (QNI) to 17.5 (EnergyConnect, stage 1 limit 150 MW)
  times the IASR limit, mostly 2 to 3. The IASR limits are stability and N-1 limits, so a sub-regional model must
  carry them as the line ratings; the thermal sum is not a substitute.
- Losses: the reduced cut-set resistance is 0.003 (WNV-SNSW) to 0.77 (SEV-MEL) of the IASR implied resistance. The
  IASR equation covers losses between sub-regional reference nodes, including the intra-node network the reduction
  drops, so the losses of a sub-regional model also come from IASR, not from the reduced r.

Decision from these results: `ISPSubregionalConfiguration` takes line limits and losses from the IASR by default
(`line_limits = :iasr`, `losses = :iasr`, `condition = :summer_typical`; the former values stay behind `:thermal` and
`:reduced`):

- `populate_iasr` stores the IASR tables and the PLEXOS line to flow path map (`iasr.line_flow_paths`, a constant in
  AEMData) in the ISP cache, so AEM reads them with the other ISP tables and hard-codes no map. CNSW-SNW takes the
  sum of its northern and southern limits and the loss equation of the path of its own name.
- An AC `Line` is rated at the larger of the IASR forward and reverse limit, with no security factor, since the IASR
  limits are already stability and N-1 limits. A `Line` has one rating. `MonitoredLine.flow_limits` has two, but the
  pinned PowerSimulations collapses them to their minimum (`get_min_max_limits`, with a warning when they differ)
  and the nodal template sets no model for `MonitoredLine`, so it would not help. The directional limits are kept in
  the line's `ext` instead, and the direction with the lower limit is not enforced. Asymmetry is large on some lines
  (SQ-CQ 415 forward and 2100 reverse, VIC1-NSW1 1000 and 400).
- The resistance of an AC line is `b` times the system base power, so its quadratic loss equals the IASR term
  `b F^2`. The reactance stays the reduced one: the IASR has none. The linear term `a` (negative on most paths,
  since the equation is referenced to a sub-regional reference node) has no place in a branch and is kept in `ext`.
- DC links take the IASR forward limit for from-to flow and the reverse limit for to-from flow as active power
  limits. Their loss stays zero: the IASR equations of Basslink, Murraylink and Terranora are prose, and the PLEXOS
  `Loss Incr` and `Loss Base` of the MNSP lines are not read by AEM.
- One static condition applies to the whole horizon; time-varying conditions are not represented.
- Parallel ISP lines on one node pair no longer share every crossing branch (QNI and Terranora had the same six
  branches, so Terranora's 50 MW forward limit bound QNI in parallel). `data/grid/isp_line_cutsets.csv` lists the
  cut-set substations of each such line (NNSW-SQ: Dumaresq and Bulli Creek for NSW1-QLD1; Terranora, Mudgeeraba and
  the Terranora 66 kV islands for N-Q-MNSP1), and a branch goes to the line whose cut-set holds one of its end
  substations. Two 66 kV NSW-QLD ties match no cut-set and go to the AC line (below). The
  only other parallel pair, TAS-SEV (Basslink and Marinus), has no AC branch.
- An ISP line named like a NEMWEB MNSP interconnector (`ICTYPE = MNSP` or a link in `MNSP_INTERCONNECTOR`, which
  still lists Directlink and Murraylink) is a controllable `TwoTerminalGenericHVDCLine` with its IASR limits, whether
  or not a nodal DC link joins it, as in NEMDE (Directlink controls the Terranora flow) and the ISP PLEXOS transport
  model. As an AC branch beside QNI at the Terranora reactance it would carry nearly all the DC flow of the pair and
  its 50 MW limit would bind QNI. The AC branches its cut-set claims carry the MNSP's flow, are absorbed by the
  line and enter no AC equivalent; a branch that matches no cut-set never goes to an MNSP line (the two 66 kV
  NSW-QLD ties go to NSW1-QLD1). The HVDC line follows the direction of the ISP line, so the IASR forward limit
  applies to its from-to flow whichever way the nodal DC link is drawn. DC losses stay zero.
- A nodal DC link joins the ISP line named like its interconnector id, so Basslink is T-V-MNSP1 and Murraylink
  V-S-MNSP1. Directlink has both ends in NNSW and is internal to the node. Marinus has neither a branch nor a
  DC link and is not built.

The root test group `grid_isp` runs the script on the mock hive without a workbook.

## Next

- Split merged double-circuit ways where AEMO lists the circuits between different substations (South
  Australia's 275 kV). OSM's `route=power` circuit relations would give each circuit's ways, but South
  Australia has 3 of them (Victoria 338, NSW 142, Tasmania 90, Queensland 55); AEMO's circuit names in
  `NETWORK_STATICRATING` are the other source.
- Layer 3 over interconnector constraints (`SPDINTERCONNECTORCONSTRAINT`) and outage constraints.
- Tasmania's north-west mining loads (Savage River, Port Latta, Rosebery, Mt Lyell) are not in
  `MAJOR_INDUSTRIAL_LOADS`; the north-west generators read 0.02 to 0.05 below AEMO and the central highlands
  0.03 to 0.04 above. TasNetworks withholds their demand as confidential (2015 Annual Planning Report, Table
  6-8: Que, Rosebery and Savage River are mostly transmission-connected customers; Rosebery's firm capacity is
  36 MVA, Port Latta's 2014 maximum demand 20.5 MVA); its 2025 report serves a captcha to scripts, and AEMO's
  connection point forecast pages answer 403.
- The Tarrone to Macarthur wind farm 500 kV line (GA, 14 km) is missing: OSM does not map the wind farm's
  substation, and GA lines must end at one.
- Place units by TNI where AEMO's TNI is a single site (Kiata with Diapur; Snowtown North now sits at 275 kV
  with Snowtown South through its connection voltage).
- Weight demand by AEMO's transmission connection point forecasts where they can be read, and replace the
  approximate industrial loads with metered figures. Energex and Ergon zone substation demand would need
  their own published planning data (Queensland's distribution annual planning reports).
- Weight demand by the TNSPs' connection point forecasts: the AER's TAPR guideline makes every TNSP publish
  historic and forecast demand per connection point (fields `TGCP...`), Powerlink through its TAPR portal and
  as PDF tables. Use the coincident forecast where published, so remote connection points are not
  overweighted, and keep RIN and population within each connection point.
- Queensland's and South Australia's slopes (0.63, 0.68): the modelled factors still spread more widely than
  AEMO's there.
- Line-specific ratings from `NETWORK_STATICRATING` on matched corridors, as an option for congestion studies.
