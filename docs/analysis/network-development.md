# Developing the network representations

This note records how the open-data grid work built the network representations of the NEM and how
they were checked. Design decisions and every experiment are in ADR 0122 (open-data nodal network) and
ADR 0123 (open-data network validation) on the `v0.2-adr` branch; the measured results are in
`docs/analysis/grid-validation/`.

## The three representations

`v0.2` had two network configurations: `RegionalNetworkConfiguration`, with two buses per region joined
by placeholder lines (`r = x = 0.01`), and `NEMDEConfiguration`, the regional NEMDE replica. Neither has a
physical network. The branch adds two configurations that do, both built from one open-data grid cache.

```mermaid
flowchart LR
    subgraph v02["v0.2"]
        R["RegionalNetworkConfiguration<br/>2 buses per region<br/>placeholder lines"]
        N["NEMDEConfiguration<br/>regional NEMDE replica"]
    end
    subgraph branch["feat/open-data-grid"]
        G[("grid.duckdb<br/>open-data grid cache")]
        ND["NodalNetworkConfiguration<br/>3,218 buses, 3,797 lines<br/>DC nodal dispatch"]
        ISP["ISPSubregionalConfiguration<br/>15 ISP nodes, 18 ISP lines<br/>expansion topology"]
        G --> ND
        G --> ISP
        ND -. "bus to ISP node map" .-> ISP
    end
    PLEXOS[("isp.duckdb<br/>ISP 2026 PLEXOS cache")] --> ISP
```

| Configuration | Buses | Branches | Use |
| --- | --- | --- | --- |
| `RegionalNetworkConfiguration` (v0.2) | 2 per region | placeholder lines, `AreaInterchange` | energy-only regional dispatch |
| `NEMDEConfiguration` (v0.2) | regional | interconnectors with NEMDE loss models | NEMDE replica |
| `NodalNetworkConfiguration` | one per substation and voltage | lines, transformers, 3 HVDC links | DC nodal dispatch, congestion studies |
| `ISPSubregionalConfiguration` | 15 ISP nodes | 18 ISP lines, reactance reduced from the nodal grid, IASR limits and losses | ISP capacity expansion (Portfolio) |

## Timeline

```mermaid
timeline
    title Branch history (feat/open-data-grid on v0.2)
    2026-09-04 : ISP 2026 PLEXOS XML parsed into DuckDB
               : PLEXOS property resolution (dates, bands, timeslices)
    2026-11-04 to 11-14 : ISP archives acquired against a release record
                        : ISP cache build and trace CSVs
                        : Portfolio package and PSIP compatibility gate
    2026-12-03 : Grid design contract and cache scaffold
               : Nodal network built from OSM and GA
               : NodalNetworkConfiguration and ISPSubregionalConfiguration
               : Nodal economic dispatch template
               : Validation layers 1 to 3 and unit placement work
    2026-12-04 : Topology revisions (shared towers, bypasses, GA conflation)
               : Demand by census population, then AER RIN zone substations
               : Validation layer 4 (loss factors)
               : Accuracy rounds against AEMO data
```

## Step 1: ISP 2026 ingestion

The ISP sub-regional network needs the ISP's nodes, lines and the unit-to-node memberships, which live
in AEMO's PLEXOS model of the 2026 ISP.

```mermaid
flowchart LR
    A["ISP 2026 archives<br/>(release record, checksums)"] --> B["MasterDataSet XML<br/>to per-table DataFrames"]
    B --> C[("isp.duckdb<br/>one schema per scenario")]
    A --> D["trace CSVs<br/>(Data File references)"] --> C
    C --> E["Portfolio: read_isp_source<br/>resolve_property(ies)"]
    C --> F["AEM: _read_isp_nodes,<br/>read_isp_unit_nodes"]
    E --> G["PSIP Portfolio<br/>(flow limits, losses,<br/>augmentation options)"]
    F --> H["ISPSubregionalConfiguration"]
```

- `AustralianElectricityMarketsData/src/isp2026/` downloads the archives against a built-in release record,
  parses the PLEXOS XML (`xml.jl`), loads the traces (`traces.jl`) and builds a validated standalone
  `isp.duckdb` (`cache.jl`).
- `AustralianElectricityMarketsPortfolio` resolves PLEXOS properties with date, band, tag and timeslice
  precedence (`isp_properties.jl`). It has its own manifest because PSIP needs HTTP 1.x.
- AEM reads the ISP topology and the IASR line limits and losses `populate_iasr` stores in the cache
  (`src/readers/isp_topology.jl`): the ISP sub-regional lines are rated at the IASR transfer limits and take their
  resistance from the IASR quadratic loss term, not from the nodal grid. PLEXOS property resolution stays with Portfolio.

## Step 2: choosing the data sources

No public NEM network model with impedances exists (AEMO's PSS/E case is confidential). The design compared
the open sources and the earlier Python `nemdb` package.

| Source | Gives | Weakness |
| --- | --- | --- |
| OpenStreetMap `power=*` (ODbL, MapYourGrid) | shared node ids (topology), substation polygons, `circuits`, `cables`, voltage and DC tags | tags patchy: 64% of lines have no `circuits` |
| Geoscience Australia National Electricity Infrastructure (CC BY 4.0) | lines of 66 kV and above with one voltage, substation and station points | free-standing polylines, digitised 2011, revised 2017 |
| OpenElectricity facilities (API v4 or snapshot) | unit coordinates, OSM plant ids and boundaries | not every DUID |
| AEMO MMSDM (`DUDETAILSUMMARY`, `STATION`, `NETWORK_*`) | units, TNIs, postcodes, equipment list, ratings, loss factors | no coordinates |
| ABS census by postcode, OSM places | where people live | proxy for demand |
| AER Category Analysis RIN responses | zone substation maximum demand | Queensland and Tasmania withhold names |
| TNSP planning reports (Powerlink, Transgrid, ElectraNet) | transmission-connected industrial loads | PDFs, peaks |

Decision: OpenStreetMap is the primary source because its topology comes from the data (lines that meet
share node ids) rather than from clustering line ends. GA fills missing voltages, adds 220 kV and above
lines that OSM lacks, and supplies substation names. DuckDB.jl has no `spatial` extension, so all geometry
is plain Julia (`geometry.jl`: haversine lengths, local projections, a grid index).

## Step 3: building the grid cache

`populate_grid(config; ...)` downloads the raw data and `build_grid_cache` writes the standalone
`<hive>/GRID/<snapshot>/grid.duckdb`, the snapshot being the OSM data date. The derived database is ODbL,
so it is never committed.

```mermaid
flowchart TD
    subgraph download["download.jl (raw/)"]
        O["Overpass per state<br/>osm_STATE.json"]
        GA["GA layers / geodatabase"]
        OE["OpenElectricity facilities"]
        PL["OSM places"]
        ABS["ABS postcode areas<br/>and census persons"]
        RIN["AER RIN zone substations"]
    end
    O --> OSMT["osm.jl<br/>OSM_LINE, OSM_SUBSTATION, OSM_PLANT"]
    GA --> GAT["ga.jl<br/>GA_LINE, GA_SUBSTATION, GA_POWERSTATION"]
    OSMT --> BN["_build_network!<br/>(topology.jl, parameters.jl)"]
    GAT --> BN
    BN --> NT["NETWORK_SUBSTATION, NETWORK_BUS, NETWORK_LINE,<br/>NETWORK_TRANSFORMER, NETWORK_DCLINK, NETWORK_BUILD_REPORT"]
    ABS --> PB["_build_postcode_buses!<br/>(areas.jl)"]
    PL --> PB
    RIN --> DS["_build_dnsp_substations!<br/>(rin.jl)"]
    NT --> PB --> LP
    NT --> DS --> LP["_build_load_participation!<br/>(participation.jl)<br/>LOAD_PARTICIPATION"]
    OE --> FB["_build_facility_buses!<br/>OE_FACILITY, FACILITY_BUS"]
    NT --> FB
    LP --> V{"_validate_grid_tables"}
    FB --> V
    V --> DB[("grid.duckdb")]
```

### Topology (`_build_network!`)

```mermaid
flowchart TD
    A["OSM substations to nodes<br/>(polygons, rings)"] --> B["parse OSM lines<br/>split multi-voltage, circuits = circuits or cables/3"]
    B --> C["fill missing voltages from GA lines"]
    C --> D["drop lines below min_voltage_kv (66 kV)<br/>and lines with no voltage"]
    D --> E["conflate GA substations<br/>(names, GA-only nodes)"]
    E --> F["join way ends lying on a same-voltage way (50 m)"]
    F --> G["label vertices: substation, junction (shared node id)"]
    G --> H["split ways at nodes;<br/>bypass substations a multi-circuit way passes"]
    H --> I{"repeat until stable"}
    I --> I1["merge parallel segments<br/>(shared-tower circuits)"]
    I --> I2["contract degree-two junctions"]
    I --> I3["separate lines sharing towers into a substation"]
    I1 --> I
    I2 --> I
    I3 --> I
    I --> J["snap dangling ends to a substation (500 m)"]
    J --> K["add GA-only lines of 220 kV and above (ends within 1 km)"]
    K --> L["contract DC chains; attach DC ends to AC substations"]
    L --> M["buses per substation and voltage;<br/>inferred transformers between voltages"]
    M --> N["keep the main components<br/>(mainland and Tasmania over Basslink)"]
    N --> P["per-circuit r, x, b and ratings<br/>(parameters.jl)"]
```

Every rule is counted in `NETWORK_BUILD_REPORT`; nothing is bridged beyond the snapping radii. The
2026-12-03 snapshot reads 20,160 OSM lines and builds:

| Metric | Value |
| --- | --- |
| voltages filled from GA | 329 |
| lines dropped without a voltage | 999 |
| way ends joined onto a line | 287 |
| substations bypassed by multi-circuit lines | 22 |
| shared-tower segments merged | 2,412 |
| lines sharing towers into a substation separated | 296 |
| dangling ends snapped / unresolved | 126 / 213 |
| GA-only lines added / dropped | 47 / 22 |
| small components dropped (buses) | 64 (225) |
| buses, lines, transformers, DC links | 3,218, 3,797, 405, 3 |
| circuit-km at 500 / 330 / 275 / 220 kV | 2,822 / 8,588 / 12,622 / 6,469 |
| circuit-km at 132 / 110 / 66 kV | 22,912 / 3,577 / 21,501 |

Key revisions made after validation:

| Revision | Problem it fixed |
| --- | --- |
| Merge parallel shared-tower ways | OSM draws each circuit of a multi-circuit line as its own way |
| Do not cut lines at substations of another voltage | a 275 kV line passing a 66 kV yard was split there |
| Bypass substations on multi-circuit lines | one circuit enters, the others pass by |
| Conflate GA's geodatabase | 329 voltages filled, the Sydney 330 kV cables added |
| Attach DC link ends to the AC network | Basslink, Murraylink and Directlink ended in converter stations |
| Separate lines sharing towers into a substation | two single-circuit lines joined double-circuit towers before the substation |
| Eyre Peninsula sections as double circuits | ElectraNet's rebuilt line was tagged single circuit |

### Conflation with AEMO's equipment list

AEMO's `NETWORK_EQUIPMENTDETAIL` and `NETWORK_STATICRATING` list every 66 kV+ line circuit with its normal
ratings. `_conflate_aemo_equipment!` (`AustralianElectricityMarketsData`, `src/grid/aemo_equipment.jl`) matches
AEMO's substations to grid substations by name within a region (token Jaccard of at least 0.5, after the
reviewed `data/grid/substation_aliases.csv` of AEMO ids and grid substation ids), groups AEMO's circuits
into corridors (a substation pair at one voltage) and finds each corridor in the grid: directly, through
tees and unnamed single-voltage substations, or through at most three grid substations that match no AEMO
name over a path of at most 1.5 times the straight distance plus 5 km. Every grid line on a corridor takes
AEMO's circuit count and the sum of its circuits' median normal ratings (`circuits_source` and `rating_source`
read `AEMO`); `r` and `x` scale by old over new circuits and `b` by the inverse. A corridor with no rated
circuit keeps the inferred per-circuit rating. Lines on corridors with different AEMO values are left alone.
Transformer ratings are recomputed from the new line ratings, and the reviewed `data/grid/line_overrides.csv`
adds AEMO circuits that OSM and GA lack when both substations are in the grid. `build_grid_cache(...;
conflate_aemo = true, holdout = false)` runs it after `_build_network!`; the `holdout` option leaves a
deterministic 20% of corridors (SHA-1 of the corridor key) unconflated so that layer 1 can measure the
OSM and GA values against AEMO's on corridors the build never saw.

The remaining corridor gaps at 220 kV and above, by cause:

| Gap | Cause |
| --- | --- |
| Rowville-Templestowe, Ringwood-Thomastown, Rowville-Thomastown, Eildon-Thomastown, Dederang-Shepparton, Sydney South-Wallerawang, Canberra-Upper Tumut | AEMO lists a through circuit past a substation it also lists (Ringwood, South Morang, Glenrowan, Ingleburn, Lower Tumut); the grid has two lines at that substation |
| Brooklyn-Newport D, Fishermans Bend-Newport D | power-station switchyard naming: Newport D has no 220 kV node in OSM and its name matches a 66 kV zone substation |
| Callide B and C-Calvale | power-station switchyard naming: OSM has Callide A at 132 kV only; the 275 kV lines end at junctions |
| Gladstone Ps-Gladstone | both AEMO nodes are one OSM substation |
| Brinkworth-Para | through circuit past Templers West, itself an AEMO substation |

### Electrical parameters

Per-circuit textbook values by nominal voltage (ohm/km and nF/km), with `r, x` divided and `b`
multiplied by the circuit count. Thermal ratings use the median normal rating per circuit of AEMO's NEM
lines at each voltage; the configuration applies a 0.7 security factor. HVDC limits come from the NEMWEB
interconnector limits.

| kV | r (ohm/km) | x (ohm/km) | rating basis |
| --- | --- | --- | --- |
| 500 | 0.02 | 0.28 | 3.6 kA per circuit |
| 330 | 0.03 | 0.32 | 2.3 kA |
| 275 | 0.04 | 0.33 | 1.5 kA |
| 220 | 0.059 | 0.285 | 1.17 kA |
| 132 | 0.10 | 0.40 | 0.63 kA |
| 110 | 0.157 | 0.40 | 0.8 kA |
| 66 | 0.18 | 0.44 | 0.4 kA |

## Step 4: placing units on buses

`unit_bus_map` assigns each DUID to a bus. The connection point (TNI) steps came from AEMO's marginal loss
factor report, committed as `data/grid/mlf_connection_points_2024_25.csv`, with `data/grid/tni_sites.csv`
and the reviewed `data/grid/unit_bus_overrides.csv`.

```mermaid
flowchart TD
    U["unit (DUID)"] --> O{"in overrides CSV?"}
    O -- yes --> OB["override bus<br/>(and the rest of its TNI)"]
    O -- no --> T{"TNI has a load location<br/>in the connection point list?"}
    T -- yes --> TB["substation best matching that name<br/>(within reach of the TNI's units),<br/>bus closest to the connection voltage"]
    T -- no --> C{"OpenElectricity boundary<br/>or coordinates?"}
    C -- yes --> CB["buses within 15 km of the plant boundary<br/>scored by distance, voltage, name"]
    C -- no --> P{"MMS station postcode<br/>and a same-name candidate?"}
    P -- yes --> PB["candidate inside the postcode area"]
    P -- no --> F["region fallback bus"]
    CB --> CV["move to the connection voltage<br/>at the same site if needed"]
    TB --> R["bus_name (injection)<br/>connection_bus_name (TNI, where losses are read)"]
    CV --> R
    PB --> R
    OB --> R
    F --> R
```

Placement on 2025-01-15: 81% of registered MW by plant boundary, 8% by matched name, 5.5% moved to the
connection voltage, 3.2% by connection point, 2.5% by override and 0.2% on the fallback bus.

## Step 5: spreading demand over buses

Regional demand is multiplied by per-bus weights in `LOAD_PARTICIPATION`. The first version spread demand
by inferred transformer ratings, which sent Tasmania's demand in equal tenths to nine substations and
gave loss-factor correlations near zero. The current method:

```mermaid
flowchart TD
    D["regional demand"] --> I["_MAJOR_INDUSTRIAL_LOADS take their share first<br/>(Tomago, Cadia, Boyne Island, Sun Metals,<br/>Powerlink CSG, mining and rail groups, Portland,<br/>Bell Bay, Risdon, Boyer, Olympic Dam, Snuggery)"]
    I --> R{"zone substation located<br/>in the AER RIN response?"}
    R -- "yes (NSW, VIC, SA, ACT)" --> RZ["zone substation maximum demand<br/>at the nearest substation that serves load"]
    R -- "no (and all of QLD, TAS)" --> PC["2021 census persons per postcode,<br/>placed at the centre of the OSM places inside it,<br/>at the nearest substation that serves load"]
    RZ --> W["LOAD_PARTICIPATION<br/>weights normalised per region"]
    PC --> W
```

A substation serves load when it has a bus at 132 kV or less, or when OSM tags it with a distribution
voltage (19.1, 22 or 66 kV), and it carries no no-load tag. Industrial loads sit on their substation's
highest-voltage bus.

## Step 6: building the PowerSystems systems

```mermaid
flowchart LR
    DB[("grid.duckdb")] --> RD["Readers: read_grid_buses, lines,<br/>transformers, dclinks,<br/>load_participation, facilities"]
    MMS[("NEMWEB parquet cache")] --> UN["read_units, regional demand"]
    RD --> NS["nem_system(db, NodalNetworkConfiguration(); date_range)"]
    UN --> NS
    UBM["unit_bus_map"] --> NS
    NS --> S1["System: Area per region, ACBus per bus,<br/>Line, Transformer2W, TwoTerminalGenericHVDCLine,<br/>PowerLoad per load bus, units on their bus"]
    S1 --> T1["Simulations: nodal economic dispatch template<br/>(PTDF or DCP power model, line limits)"]
    RD --> NM["_isp_node_bus_map<br/>seed buses by ISP unit memberships,<br/>propagate by reactance distance"]
    ISPDB[("isp.duckdb")] --> NM
    NM --> LE["_isp_line_equivalents<br/>parallel x and r of crossing branches,<br/>summed ratings"]
    ISPDB -. "IASR limits and losses" .-> NS2
    LE --> NS2["nem_system(db, ISPSubregionalConfiguration(); date_range)"]
    NS2 --> S2["System: 15 ACBus, 18 Line,<br/>units on their ISP node"]
    S2 --> PF["Portfolio: ISP flow limits, losses,<br/>augmentation options"]
```

Market regions do not follow state borders (Murray is in New South Wales and in `VIC1`), so unit
candidates are searched across regions, and a unit's output counts in the region that meters it.

## Step 7: validation in layers

No reference model exists, so the grid is checked against what AEMO publishes, in layers from static
inventory to losses. Each layer is a script under `scripts/grid_validation/` that writes a report to
`docs/analysis/grid-validation/`.

```mermaid
flowchart TD
    G[("grid.duckdb")] --> L1["Layer 1: static<br/>substations, corridors, circuits, ratings<br/>vs NETWORK_SUBSTATIONDETAIL, EQUIPMENTDETAIL, STATICRATING"]
    G --> L1b["Layer 1b/1c: unit placement<br/>vs MMS station postcodes, OpenElectricity"]
    G --> L2["Layer 2: DC flow replay<br/>metered unit output, region flows<br/>vs DISPATCHINTERCONNECTORRES"]
    G --> L3["Layer 3: line sensitivities<br/>vs factors of binding NEMDE thermal constraints"]
    G --> L4["Layer 4: marginal loss factors<br/>vs DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR"]
    L1 --> FIX["topology and parameter fixes"]
    L1b --> FIX2["placement fixes and overrides"]
    L2 --> FIX3["connectivity and region accounting"]
    L3 --> FIX
    L4 --> FIX4["demand placement, connection points"]
```

| Layer | What it tests | Current result |
| --- | --- | --- |
| 1 | AEMO corridors present at 220 kV and above | 73% (QLD) to 94% (TAS) recall |
| 2 | flows across region boundaries | exact (RMSE 0) with EnergyConnect inside V-SA and VIC1-NSW1: connectivity and region accounting hold |
| 3 | sensitivities against 34 resolved NEMDE thermal constraints | median R² 0.98, mean 0.92, 94% above 0.8 |
| 4 | modelled loss factors against AEMO's | correlation 0.76 to 0.91 by region, slopes 0.80 to 1.10 after the resistance scale (Steps 9 and 10) |

Layer 2's exact match is an identity once every region balances on its metered net export: it tests that
the network is one island and that every injection is counted in the right region, not the impedances.
Layers 3 and 4 test the impedances and where demand sits.

## Step 8: accuracy rounds against AEMO's loss factors

Layer 4 drove most of the late work. Each round changed one thing, rebuilt the cache, reran layers 3 and
4, and kept the change only if it was supported by a published source and did not make layer 3 worse.

```mermaid
flowchart LR
    H["find the largest unit errors<br/>(layer4_units.csv)"] --> S["look for a published source<br/>(AEMO, TNSP, DNSP, AER, ABS)"]
    S --> E["apply to a copy of the cache"]
    E --> M["rerun layers 3 and 4"]
    M --> D{"better and sourced?"}
    D -- yes --> C["commit code, rebuild,<br/>regenerate reports, ADR entry"]
    D -- no --> X["restore cache,<br/>record the experiment in the ADR"]
    C --> H
    X --> H
```

Loss factor correlation by region (1 - MLF, modelled against AEMO):

| Step | NSW | QLD | SA | TAS | VIC |
| --- | --- | --- | --- | --- | --- |
| first run (demand by transformer rating) | 0.03 | -0.03 | | | |
| census population, industrial loads, financial-year sample | 0.73 | 0.66 | 0.87 | 0.74 | 0.77 |
| Powerlink direct-connect loads | | 0.77 | | | |
| loss factors read at the connection point (TNI) | 0.76 | | | 0.83 | |
| placement overrides, fallback plants, TNI sites | 0.80 | 0.81 | | | |
| Eyre Peninsula double circuits | | | 0.90 | | |
| persons at OSM places | | | | 0.85 | |
| units at load TNIs scored on the load factor | | 0.85 | | | 0.85 |
| Cadia (Transgrid TAPR industrial total) | 0.82 | | | | |
| Snuggery Industrial (ElectraNet forecast) | | | 0.91 | | |
| **current** | **0.82** | **0.85** | **0.91** | **0.85** | **0.85** |

Blank cells did not change at that step. Slopes (AEMO's 1 - MLF over the model's) were 1.09, 0.65,
0.77, 0.69 and 0.88 before the conflation with AEMO's equipment list and are now 1.05, 0.64, 0.63, 0.69
and 0.83: AEMO's circuit counts are lower than OSM's on many 275 and 330 kV lines (of 45 conflated 275 kV lines,
19 lose a circuit and 6 gain one), so their resistance rises and the textbook per-km values show as too
high. Restoring the pre-conflation transformer ratings leaves the slopes unchanged.

### Experiments not adopted

| Experiment | Outcome |
| --- | --- |
| AEMO circuit counts on matched lines, alone | layer 3 unchanged (adopted since, with ratings, as the conflation step) |
| TasNetworks RIN | only 13 Hobart subtransmission substations |
| Pairing circuits across shared sections | 3 of 49 paired, no change |
| Powerlink zone energy | Queensland 0.85 to 0.71 |
| Transgrid bulk supply point peaks | NSW 0.82 to 0.81 (non-coincident peaks) |
| Splitting Bango substation | constraint R² 0.21 to 0.04 or 0.13 |
| Resistance from AEMO's line ratings | gains of 0.01 to 0.02, Queensland unchanged |
| Uniform resistance scaling | one factor for every class gives slopes 0.81 (QLD) to 1.33 (NSW) on the holdout; per-class factors adopted in Step 9 |
| Denser layer 4 sampling | no region moves by more than 0.01 |
| Opening the Darling Downs 110 kV loop | Queensland 0.85 to 0.83 |
| Tasmanian west coast mine loads | 0.004 per unit, no sourced figure |
| Black Range series compensation (50%) | layer 3 mean 0.9229 to 0.9231 |
| Energex and Ergon zone substation demand | spreadsheets answer 403 to scripts |

## Step 9: resistance scale

After the conflation, layer 4's slopes (AEMO's 1 - MLF over the model's) were 1.05 (NSW), 0.64 (QLD),
0.63 (SA), 0.69 (TAS) and 0.83 (VIC): outside NSW the modelled losses were 1.2 to 1.6 times AEMO's.

### Diagnosis

The model's loss sensitivity is linear in the branch resistances and the DC flows do not depend on them, so
layer 4 splits each unit's loss deficit by resistance class (`loss_deficits`). Share of each region's summed
sensitivity (distribution branches are lossless, so 66 kV carries nothing):

| Region | 330 kV | 275 kV | 220 kV | 132 kV | 110 kV | transformers | other |
| --- | --- | --- | --- | --- | --- | --- | --- |
| NSW | 59% | 1% | 5% | 34% | 0 | 1% | 0 |
| QLD | 1% | 87% | 0 | 6% | 6% | 0 | 0 |
| SA | 1% | 57% | 1% | 43% | 0 | -1% | 0 |
| VIC | 4% (330) | 2% (275) | 58% | 1% | 0 | 30% | 5% (500) |
| TAS | 0 | 0 | 63% | 0 | 37% | 0 | 0 |

- Temperature. The table is a textbook 75 C rating. Aluminium (alpha 0.00403 per K) at 45 C has
  (1 + 0.00403 x 25) / (1 + 0.00403 x 55) = 0.90 of the 75 C resistance (0.88 at 40 C, 0.92 at 50 C). That
  closes about a quarter of Queensland's and South Australia's gap (0.64 needs 0.64) and none of NSW's,
  so it is a part of the answer but not the answer. It was not made a separate change: the fitted factors
  include it.
- Conductors. The 275 kV row (r = 0.04 ohm/km per circuit) is a twin 795 kcmil ACSR "Drake" class
  conductor at 75 C (0.072 ohm/km at 20 C per conductor). Public sources name Powerlink's 275 kV
  conductors (single and twin "Sulphur"; AAAC 1120 and ACSR in Powerlink's conductor strategy) but give no
  resistance, and a catalogue figure for them could not be retrieved, so no conductor value was changed.
  The per-corridor mix of single and twin conductors is unknown to the build and is part of what the
  factors absorb.
- Which voltages carry the marginal losses: 275 kV in Queensland (87%), 275 and 132 kV in South Australia,
  220 kV and 110 kV in Tasmania, 220 kV and transformers in Victoria, 330 kV and 132 kV in New South Wales.
  The 132 and 110 kV sub-transmission carries 12% (QLD), 43% (SA) and 37% (TAS) of the sensitivity, so it
  cannot be ignored; transformers matter only in Victoria (30%).

### Calibration

One factor per resistance class (`RESISTANCE_SCALE`, the default, in `AustralianElectricityMarketsData`, a keyword of the
build, stored in `GRID_METADATA`), shared by every region, no per-region factor. The fit is a box-constrained
least squares of AEMO's 1 - MLF on the class deficits over all units pooled, within [0.5, 1.2]. Data: the 281
intervals of layer 4 (four a month, every fourth day, of the nine cached months of 2025-07 to 2026-06); the
odd calendar months (07, 09, 11, 03: 128 intervals) train, the even months (08, 10, 12, 02, 06: 156
intervals) are the holdout. The units are the same in both sets (AEMO's factors are annual forecasts), so
the holdout tests the dispatch sampling, not new units. Classes carrying under 2% of the sensitivity (500 kV,
66 kV, cables) cannot be identified (the unconstrained solution is wild) and stay at 1.

| Class | share of sensitivity | fitted factor | note |
| --- | --- | --- | --- |
| 500 kV | 1.9% | 1 | fixed |
| 330 kV | 17.2% | 1.20 | at the upper bound (unconstrained 1.4; NSW only) |
| 275 kV | 38.7% | 0.63 | |
| 220 kV | 15.4% | 0.91 | |
| 132 kV | 16.6% | 0.82 | |
| 110 kV | 3.0% | 0.50 | at the lower bound |
| 66 kV, cable | 0.1% | 1 | fixed |
| transformers | 7.0% | 0.50 | at the lower bound |

Layer 4 fit by region (slope, correlation, RMSE of the loss factor), textbook resistances against the
fitted factors:

| Region | train textbook | train fitted | holdout textbook | holdout fitted |
| --- | --- | --- | --- | --- |
| NSW | 1.05, 0.806, 0.0304 | 1.04, 0.817, 0.0289 | 1.05, 0.796, 0.0308 | 1.03, 0.799, 0.0300 |
| QLD | 0.65, 0.908, 0.0386 | 1.01, 0.914, 0.0165 | 0.64, 0.805, 0.0406 | 1.00, 0.826, 0.0211 |
| SA | 0.63, 0.894, 0.0241 | 0.87, 0.899, 0.0132 | 0.65, 0.902, 0.0222 | 0.90, 0.909, 0.0123 |
| TAS | 0.69, 0.835, 0.0210 | 0.86, 0.745, 0.0183 | 0.68, 0.860, 0.0206 | 0.88, 0.788, 0.0165 |
| VIC | 0.86, 0.879, 0.0199 | 1.06, 0.880, 0.0172 | 0.84, 0.884, 0.0212 | 1.05, 0.894, 0.0174 |

Slopes and RMSE improve in every region on the holdout, as on the training months; Tasmania's correlation
falls (0.86 to 0.79) because the 110 kV and 220 kV factors move together with Victoria's, the one region
the shared factors fit worse. Over all 281 intervals on the rebuilt cache the slopes are 1.04, 1.00, 0.89,
0.87 and 1.02 and the correlations 0.82, 0.86, 0.91, 0.77 and 0.88.

Caveats. Three factors sit at a bound, so the data prefer more extreme values than physics allows; the 330 kV
factor above 1 (higher resistance than a 75 C textbook conductor) and the 0.5 transformer and 110 kV factors
point to causes the scale cannot separate (circuit counts and lengths of single lines, the transformer
model, distribution demand placement), not to physical resistances. The factors are a calibration of the
model's loss scale to AEMO's published factors, not measured conductor data.

### Leave-one-region-out check and decision

The month split shares units and targets between train and holdout, so the fit is also scored across regions:
each region is predicted with factors fitted on the other four regions' units (all 281 intervals, same bounds
and classes), beside the textbook resistances, the factors fitted on all units and a purely physical
alternative, a uniform 0.90 (45 C) on every overhead and cable class with transformers at 1. Slope,
correlation, RMSE of the loss factor:

| Region | textbook | fitted without region | pooled fit | uniform 0.90 |
| --- | --- | --- | --- | --- |
| NSW | 1.05, 0.809, 0.0300 | 1.08, 0.814, 0.0295 | 1.04, 0.817, 0.0288 | 1.17, 0.809, 0.0321 |
| QLD | 0.64, 0.841, 0.0395 | 1.09, 0.817, 0.0221 | 0.99, 0.860, 0.0192 | 0.71, 0.841, 0.0318 |
| SA | 0.64, 0.902, 0.0227 | 0.83, 0.908, 0.0136 | 0.88, 0.909, 0.0126 | 0.71, 0.900, 0.0186 |
| TAS | 0.68, 0.853, 0.0205 | 0.85, 0.769, 0.0176 | 0.89, 0.778, 0.0168 | 0.76, 0.853, 0.0172 |
| VIC | 0.83, 0.877, 0.0215 | 1.25, 0.868, 0.0212 | 1.04, 0.883, 0.0175 | 0.89, 0.874, 0.0200 |

Factors fitted without each region (330, 275, 220, 132, 110, transformer):

| Left out | 330 | 275 | 220 | 132 | 110 | transformer |
| --- | --- | --- | --- | --- | --- | --- |
| NSW | 1.2 | 0.65 | 0.92 | 0.70 | 0.5 | 0.5 |
| QLD | 1.2 | 0.55 | 0.89 | 0.84 | 0.7 | 0.5 |
| SA | 1.2 | 0.64 | 0.88 | 0.90 | 0.5 | 0.5 |
| TAS | 1.2 | 0.64 | 0.93 | 0.82 | 0.5 | 0.5 |
| VIC | 1.2 | 0.64 | 0.67 | 0.83 | 0.5 | 0.5 |

Findings. The 275 kV factor is stable (0.55 to 0.65) and is what Queensland and South Australia need: predicting
them without their own units cuts RMSE from 0.0395 to 0.0221 (QLD) and from 0.0227 to 0.0136 (SA), against 0.0318
and 0.0186 for the uniform 0.90, which leaves their slopes at 0.71. The 330 kV and transformer factors sit on a
bound in every fit; 132 kV (0.70 to 0.90), 110 kV (0.5 to 0.7) and 220 kV (0.67 without Victoria, else 0.88 to
0.93) are the unstable ones. Without a region the fit is never worse than the textbook resistances in RMSE
(NSW and Victoria are ties, within 0.0005 and 0.0003) and beats the uniform 0.90 in NSW, QLD and SA; the
uniform 0.90 is slightly better in Tasmania (0.0172 against 0.0176) and Victoria (0.0200 against 0.0212,
whose 220 kV factor is the one the others cannot predict), and it over-scales NSW (slope 1.17). Tasmania's
correlation falls with any fitted set (0.853 to 0.77).

Decision. The default `RESISTANCE_SCALE` stays the pooled fit (the cache was built with it, so no rebuild),
the textbook values are `Dict{String, Float64}()`. Reasons:
the cross-region check supports it where the error is largest (the 275 kV regions), the uniform temperature
basis explains only about a quarter of that gap and the textbook values are the worst fit in Queensland and
South Australia. It is a loss-scale calibration, not measured resistance: the 330 kV factor above 1 and the
0.5 factors are not physical, 132, 110 and 220 kV are not well determined, and the IASR check above does not
support the 275 kV reduction, so users who need conductor-based resistances should pass their own scale.

Narrower defaults were also tested, to keep only factors that are interior and stable across regions:
(d) 275 kV at 0.63 with every other class at 1, and (e) 275 kV 0.63, 220 kV 0.91 and 132 kV 0.82. In the
leave-one-region-out form (free classes refitted without the region), RMSE by region:

| Region | textbook | (d) 275 kV only | (e) 275, 220, 132 kV | (a) pooled fit |
| --- | --- | --- | --- | --- |
| NSW | 0.0300 | 0.0301 | 0.0325 | 0.0295 |
| QLD | 0.0395 | 0.0259 | 0.0260 | 0.0221 |
| SA | 0.0227 | 0.0159 | 0.0176 | 0.0136 |
| TAS | 0.0205 | 0.0205 | 0.0171 | 0.0176 |
| VIC | 0.0215 | 0.0216 | 0.0209 | 0.0212 |

The rule set before the test was to adopt (d) unless another option cut RMSE by more than 10% in at least
three regions. The pooled fit does so in Queensland, South Australia and Tasmania (14 to 15%), so it stays
the default. (d) also lowers Queensland's correlation from 0.84 to 0.78: the 110 kV and transformer factors
carry part of Queensland's loss pattern, not only its scale.

### Independent check: ISP reduced resistance

`r_over_iasr_r` (the cut-set's reduced r over the resistance implied by the IASR loss equation's quadratic
term) is well below 1 everywhere, as expected since the IASR losses include intra-node losses. It moves
with the scale:

| ISP line | before | after |
| --- | --- | --- |
| CNSW-NNSW | 0.217 | 0.252 |
| CNSW-SNW | 0.165 | 0.187 |
| SNSW-CNSW | 0.144 | 0.169 |
| EnergyConnect | 0.454 | 0.545 |
| NSW1-QLD1 | 0.462 | 0.552 |
| CQ-NQ | 0.254 | 0.165 |
| CQ-GG | 0.140 | 0.089 |
| SQ-CQ | 0.198 | 0.135 |
| CSA-NSA | 0.585 | 0.369 |
| SESA-CSA | 0.225 | 0.147 |
| V-SA | 0.613 | 0.387 |
| SEV-MEL | 0.767 | 0.759 |
| MEL-WNV | 0.182 | 0.177 |
| VIC1-NSW1 | 0.0026 | 0.0023 |

The 330 kV and 220 kV lines rise towards 1; the Queensland and South Australian 275 kV paths fall further
from it. The IASR reference cannot separate intra-node losses from line losses, so this does not contradict
the fit, but it does not support it for the 275 kV class either. Layers 2 and 3 are unchanged (DC flows
and sensitivities do not depend on r): the reports regenerate identically.

To rebuild: `build_grid_cache(config, raw; snapshot, force_new = true)` from the existing raw files (default
`resistance_scale = RESISTANCE_SCALE`); pass `resistance_scale = Dict{String, Float64}()` for the textbook
values. Rerun `scripts/grid_validation/layer4_loss_factors.jl` to refit: it divides the cache's deficits by the
scale stored in `GRID_METADATA`, so the fit does not depend on the scale the cache was built with.

## Step 10: transformers by voltage pair

Step 9 left the transformer factor at its 0.5 lower bound. The cause was the placeholder: every inferred
transformer had x = 0.12 per unit on its own rating, r = x/40 and a rating of the largest low-voltage line (at
least 100 MVA), whatever its voltages, and transformers carried 7% of the pooled loss sensitivity and 19% of
Victoria's.

### Inventory of the placeholder

405 transformers, one per pair of consecutive voltages at a substation (`NETWORK_TRANSFORMER`, before this step):

| HV/LV (kV) | count | HV/LV (kV) | count | HV/LV (kV) | count |
| --- | --- | --- | --- | --- | --- |
| 500/330 | 10 | 330/66 | 2 | 220/132 | 3 |
| 500/275 | 1 | 275/132 | 45 | 220/110 | 11 |
| 500/220 | 19 | 275/110 | 12 | 220/66 | 40 |
| 500/132 | 2 | 275/66 | 12 | 132/110 | 1 |
| 500/66 | 1 | 330/275 | 3 | 132/66 | 195 |
| 330/220 | 5 | 330/132 | 42 | 110/66 | 1 |

The 132/66 kV units (48%) are mostly distribution and lossless in layer 4. The Victorian sensitivity sat in the
500/220 kV (19) and 500/330 kV (10) units, rated by the largest line at the low-voltage bus (up to 2,629 MVA
for one unit) with a single x on that rating: transformer share of Victoria's sensitivity 0.187, against 0.039
after this step.

### Typical values by voltage pair

`_TRANSFORMER_PAIR_TABLE` (in `parameters.jl`) lists 21 pairs (500/330, 500/275, 500/220, 500/132, 500/66, 330/275,
330/220, 330/132, 330/110, 330/66, 275/132, 275/110, 275/66, 220/132, 220/110, 220/66, 132/110, 132/66, 132/33,
110/66, 110/33); another pair uses the nearest row by log voltage ratio. Each row gives the leakage reactance on
the unit's own rating (0.10 to 0.18), the X/R ratio (30 to 60) and a typical unit rating. The reactances follow
IEC 60076-5 (minimum impedance 12.5% from 63 MVA, agreed above 100 MVA) and the usual ranges of power
transformers; the unit ratings are the median normal ratings of AEMO's rated units of the pair in
`NETWORK_STATICRATING` (1,200 MVA at 500/330 kV, 675 MVA at 500/220 kV, 280 MVA at 330/132 kV, 200 MVA at 275/132 kV,
333 MVA at 275/110 kV, 147 MVA at 275/66 kV, 200 MVA at 220/110 kV, 65 MVA at 132/66 kV) and common sizes for the pairs AEMO rates no unit of.
A transformer with a ratio below 3 and both sides at 220 kV or more is taken as an autotransformer and its x is multiplied by
`1 - V_LV/V_HV` clamped to [0.20, 0.65], as in Britto et al. (arXiv 2605.04289, Section 3.4.2, which also gives
Xpu 0.05 to 0.16 and Rpu 0.002 to 0.008 on the own base; its Appendix A table could not be retrieved, so the
values here are not its table). The units in parallel are the connected capacity over the typical unit rating
(rounded, 1 to 8), the rating is units times the typical rating, and `x_pu = x_own * 100 / rating`. These are
typical values, not equipment data.

### AEMO's transformer units

`NETWORK_EQUIPMENTDETAIL` lists 1,410 active `TRANS` units (474 with a substation and a pair of 66 kV or more
after snapping 225, 230, 131.4, 138.6 and similar to the nearest NEM voltage within 6%); `NETWORK_STATICRATING`
gives a normal rating for 88 of them (the sign of a rating is a direction flag and is dropped). Units are
grouped by substation and voltage pair and matched to the grid transformer of that substation and pair through
`match_aemo_substations`, only when one candidate grid substation holds the pair. A matched transformer takes
AEMO's unit count (`units`, `source = "AEMO"`) and, when any unit is rated, the summed normal rating
(`rating_source = "AEMO"`); the others keep the table. The holdout option leaves the same deterministic 20%
(`aemo_holdout` of `substation|hv|lv`) unmatched. Coverage on this cache: 140 of 405 transformers matched, 37 with a rating,
1 AEMO group ambiguous (`aemo_transformers_*` in `NETWORK_BUILD_REPORT`). AEMO lists ratings for only 8% of its units,
so most ratings stay at the table's typical unit times AEMO's count or the inferred count.

### Refit and decision

Refitting Step 9's procedure on the new transformers (transformer share of the pooled sensitivity 1.9%): the
transformer factor leaves its lower bound but goes to the upper one (1.2), a different pin on a class under
the 2% identifiability threshold, so it is fixed at 1 like 500 kV, 66 kV and cables.

The 220 kV factor was then the unstable one: fitted with all classes it was 1.0 to 1.08, but without Victoria
(74% of Tasmania's and most of Victoria's sensitivity sits in 220 kV) it is 0.67. Three fixed values were
compared on the final cache's deficits, the other factors refitted (330, 275, 132, 110 kV), by RMSE of the loss
factor over all intervals (fixed factors) and leave-one-region-out (the four free factors refitted without the
region):

| 220 kV | NSW | QLD | SA | TAS | VIC | sum, fixed | sum, LORO |
| --- | --- | --- | --- | --- | --- | --- | --- |
| textbook (all 1) | 0.0304 | 0.0394 | 0.0217 | 0.0205 | 0.0159 | 0.1279 | |
| 0.91, LORO | 0.0298 | 0.0226 | 0.0142 | 0.0173 | 0.0175 | 0.0958 | 0.1014 |
| 1.00, LORO | 0.0300 | 0.0228 | 0.0140 | 0.0189 | 0.0161 | 0.0961 | 0.1018 |
| 1.02, LORO | 0.0300 | 0.0229 | 0.0140 | 0.0193 | 0.0159 | 0.0963 | 0.1021 |

The rule was that no region's RMSE may exceed the textbook's by more than 5%, then the lowest sum. 0.91 fails in
Victoria (+10%, 0.0175 against 0.0159); 1.00 and 1.02 pass; 1.00 has the lower sum and is the textbook value, so
220 kV is fixed at 1 and, like the transformers, leaves `CALIBRATED_CLASSES` of the layer 4 script and the fit. Fitted on the
odd months, the other classes:

| Class | Step 9 | Step 10 |
| --- | --- | --- |
| 330 kV | 1.20 | 1.20 (upper bound) |
| 275 kV | 0.63 | 0.63 |
| 220 kV | 0.91 | 1 (fixed) |
| 132 kV | 0.82 | 0.84 |
| 110 kV | 0.50 | 0.50 (lower bound) |
| transformer | 0.50 | 1 (fixed) |

Two bound pins remain (330 and 110 kV); 220 kV and the transformers are physical (textbook and typical) values.
Layer 4 by region on all 281 intervals, slope, correlation, RMSE of the loss factor:

| Region | Step 9 | Step 10 |
| --- | --- | --- |
| NSW | 1.04, 0.82, 0.0288 | 1.04, 0.81, 0.0291 |
| QLD | 1.00, 0.86, 0.0192 | 1.00, 0.85, 0.0196 |
| SA | 0.89, 0.91, 0.0126 | 0.88, 0.91, 0.0124 |
| TAS | 0.87, 0.77, 0.0168 | 0.80, 0.76, 0.0189 |
| VIC | 1.02, 0.88, 0.0175 | 1.10, 0.90, 0.0161 |

Tasmania worsens (slope 0.80, RMSE +13%; Step 9's 0.91 for 220 kV favoured it) and Victoria improves. In the
leave-one-region-out check no region is worse than the textbook resistances by more than 1%: QLD 0.0394 to 0.0228 and
SA 0.0217 to 0.0140 improve, NSW ties, TAS improves 0.0205 to 0.0189 and VIC ties (0.0159 to 0.0161).

### Effect on the other layers

Transformer x changes DC flows. Layer 2 (as built, 60 intervals): VIC1-NSW1 correlation 0.94 and V-SA 0.84, both
unchanged; RMSE 165.1 to 169.8 MW (+3%); mean modelled flows 328.7 to 332.3 (metered 338.1) and 52.2 to
48.7 MW (metered 42.9). Layer 3: median R² 0.98 and mean R² 0.92 unchanged; Victorian constraints dip slightly (Moorabool to Geelong 0.942 to 0.926, Waubra to
Ballarat 0.979 to 0.964, South Morang 500/330 0.923 to 0.908). The ISP reduction: x of the cut-sets unchanged to
four digits (SNSW-CNSW 0.0045 to 0.0043), `r_over_iasr_r` within 0.01 (MEL-WNV 0.177 to 0.183, SEV-MEL 0.759 to 0.767,
VIC1-NSW1 0.0023 to 0.0026).

## Step 11: EnergyConnect, interconnector factors and three circuit counts

Layer 2 balances every region on its metered net export and fixes the DC links at their metered flows, so its
one free quantity is the flow E from South Australia to New South Wales across Project EnergyConnect (PEC). AEMO
has no EnergyConnect interconnector (`INTERCONNECTOR` lists `V-SA`, `VIC1-NSW1`, `NSW1-QLD1` and the three MNSPs),
so E is inside the metered `V-SA` and `VIC1-NSW1` flows: South Australia's `TOTALDEMAND` closes with `V-SA` and
Murraylink alone (residual standard deviation 17 MW over the sample). The model's `V-SA` and `VIC1-NSW1` therefore
differ from the metered ones by +E and -E, their RMSE is the RMS of E, and a grid with EnergyConnect open scores
perfectly. The layer cannot judge the split; it can only report E.

### Facts

- Stage 1 (Robertstown to Bundey, a 275 kV double circuit; one circuit of the 330 kV double-circuit line Bundey to
  Buronga; one 330 kV phase shifting transformer (PST) at Buronga "to control the power flow on the single 330 kV
  circuit"; two 220 kV circuits Buronga to Red Cliffs; 150 MW for import and export) is the stage in the market
  during June 2026, the month of the sample (AEMO, "PEC Stage 1 and HIC: Inter-network Test Program Document", 2024,
  section 2.1 and principle 2, which relies on "PST tap settings to achieve desired power transfer":
  <https://aemo.com.au/-/media/files/stakeholder_consultation/consultations/nem-consultations/2023/project-energyconnect-stage-1-and-hic-capacity-release/pec-stage-1-and-hic---final-test-program.pdf>).
- Stage 2 (Buronga to Dinawan to Wagga Wagga, 540 km) "is now being energised following detailed commissioning checks"
  on 10 June 2026 and AEMO "will begin its inter-network testing on stage 2" later in 2026 (Transgrid, "EnergyConnect
  powers up", <https://www.transgrid.com.au/media-publications/news-articles/energyconnect-powers-up-as-clean-energy-transition-forges-ahead/>).
  A search snippet of AEMO's market integration page says stage 2 will be registered as a separate interconnector;
  the page itself returns 403 to automated clients and was not read.
- Black Range has two series capacitors (`BlkRgeSCap 1` and `2`) on the South East to Tailem Bend lines, which AEMO
  lists as two circuits `TABSES_1` and `TABSES_2` (MMSDM `NETWORK_EQUIPMENTDETAIL`, 2025-01). The degree of
  compensation is in none of the documents read, so it is not modelled.
- Robertstown to Tungkillo (`ROBTUN_1`, `ROBTUN_2`) and Tailem Bend to Tungkillo (`TUNTAB_1`, `TUNTAB_2`) are two
  circuits each in the same list; the test program switches "one of the 275 kV lines between Robertstown and Tungkillo".

### Interconnector factors in layer 3

`SPDINTERCONNECTORCONSTRAINT` gives each constraint's weight on each interconnector's metered flow, the one thing
AEMO publishes about how a transfer splits. Layer 3 now scores it. A flow from region A to region B raises A's net
export and lowers B's; at the regional reference nodes that is an injection at A and a withdrawal at B, so the
factor is `sens[A] - sens[B]` (a DC link adds `sens[to end] - sens[from end]`), scaled by the constraint's fitted
slope. AEMO lists no term below 0.068, the smallest factor in the table: an absent term is zero and the model's
counts as zero below that magnitude. The sample is the 800 system-normal thermal constraints dispatched in June
2026 that are in force (229 resolve with R² at least 0.8), up from 34 binding ones.

Three variants, none tuned: the grid as built (all of PEC), stage 1 only (the stage 2 lines out of service: Buronga to
Balranald, Balranald to Dinawan and Dinawan to Wagga Wagga), and stage 1 with the Bundey to Buronga line held by
its PST (a fixed flow, no sensitivity). Interconnectors with a term in the constraint, R² at least 0.8
(before the circuit-count fixes below, then after):

| Interconnector | with term | RMSE as built | RMSE stage 1 | RMSE PST-held | corr as built / stage 1 | terms the model adds, as built / stage 1 / PST-held |
| --- | --- | --- | --- | --- | --- | --- |
| V-SA | 19, then 21 | 0.098, 0.109 | 0.080, 0.093 | 0.262, 0.252 | 0.988, 0.982 / 0.991, 0.985 | 44, 43 / 36, 37 / 3, 5 |
| VIC1-NSW1 | 85 | 0.075, 0.076 | 0.064 | 0.064 | 0.992 / 0.994 | 23 / 8, 10 / 7 |
| V-S-MNSP1 (Murraylink) | 39 | 0.138, 0.137 | 0.109, 0.104 | 0.095, 0.092 | 0.974 / 0.986 | 24, 26 / 21, 25 / 21, 20 |
| NSW1-QLD1 | 27 | 0.032 | 0.032 | 0.032 | 0.999 | 11 |
| N-Q-MNSP1 | 27 | 0.030 | 0.030 | 0.030 | 0.999 | 7 |
| T-V-MNSP1 | 6 | 0.79 | 0.79 | 0.79 | 0.999 | 0 |

Closing the stage 2 lines, which were not in service, improves every row that EnergyConnect touches: V-SA, whose
sample is now 19 constraints instead of 3, 0.098 to 0.080 and false terms 44 to 36; VIC1-NSW1 0.075 to 0.064 and
false terms 23 to 8. NSW1-QLD1 and Directlink are unaffected, as they should be. T-V-MNSP1 is not scored by
the grid: four of its six constraints limit Basslink itself (`T>>T_NIL_BL_EXP_*`), whose factor on its own flow is
plus or minus one. Holding the Bundey to Buronga line at a fixed flow removes the false V-SA terms of the New
South Wales constraints (6 to 0 of 116) but doubles the error on the terms AEMO does list (South Australian
constraints 0.07 to 0.24): the PST is set by operators, and at a fixed tap it is an angle source, whose
sensitivity to other injections equals a line's. The passive stage 1 is therefore the model used by the scripts,
and the held variant a bound. What the fit would want, not adopted for want of a physical fact: reactances of
EnergyConnect and Robertstown to Tungkillo three to five times larger (a factor RMSE of 0.155 against 0.07 over
the three constraints then resolved).

### Layer 2: E

With stage 1 only, RMS E falls from 169.8 to 128.7 MW (166.8 and 130.1 after the circuit fixes) and the share of
intervals above stage 1's 150 MW rating from 0.45 to 0.25 (0.43 and 0.23). A quarter of the intervals still
exceed the 150 MW AEMO releases, which is the model's error and the reason E is reported.
The metered flows give no E; the held variant fixes it at 0 MW and every row scores perfectly by construction.

### Grid changes

`read_aemo_network` ignores the `LINE` named `REACTOR` between South East and Tailem Bend (a series reactor, counted
as a third circuit): the Black Range lines go from 3 circuits to 2. `line_overrides.csv` gains an `action` column
(`add` the default, `set`): a `set` row gives the circuit count of the one grid line between two substations,
rescaling `r`, `x` and `b`. The two rows first added set Robertstown to Tungkillo and Tailem Bend to Tungkillo to two
circuits, where AEMO's list carries one end of the second circuit only; step 12 replaces them with a general rule in
the reader. Effect on the other layers: layer 3's
34-constraint summary and layer 2's other rows are unchanged to rounding; layer 4's South Australian slope moves
from 0.88 to 0.95 (correlation 0.91 to 0.90). The ISP cut-set SESA-CSA gains 615 MW of thermal capacity (798 to 1,413 MW) and its ratio to the
IASR limit moves from 1.01 to 1.79: the earlier match was the single-circuit count, and a thermal sum
above a stability-limited transfer is not wrong, but the check no longer agrees. The grid itself keeps stage 2: it is a December 2026 snapshot; step 12 dates the stage 2 lines so that
`nem_system` leaves them out of an earlier replay.

## Step 12: circuits AEMO lists at one end, and in-service dates

### Parallel circuits listed at one end

In `NETWORK_EQUIPMENTDETAIL` (MMSDM 2025-01) a line circuit is a set of `LINE` rows sharing an `EQUIPMENTID`, one per end
substation. The first circuit of a corridor, registered in 2003 to 2006, has both rows. A later parallel circuit,
registered in 2013 or 2023 (`CULWHY_2`, `PARTUN_2`, `ROBTUN_2`, `TUNTAB_2`), has one row for one end only, with a
description that names both ends and the circuit number (`Tungkillo-Tailem_Bnd 2 275kV LINE`). The reader counted
circuits by distinct end substations, so it saw a one-ended circuit as none. The table has 585 one-ended `LINE` ids of 66 kV and above,
most of them lines whose other end is not a listed substation at all (Queensland's `275KV_<feeder>` ids, Victoria's
`HWTS_SMTS1_500`, the series of wind-farm connections); there the second end is in no other row, and only the
description names it.

`read_aemo_network` now fills the missing end of a one-ended circuit named `<STEM>_<n>` from its siblings: the ids of the
same stem and voltage that carry two ends. It does so only when

- all siblings join the same substation pair, so a stem shared by different corridors fills nothing;
- the known end is one of that pair, so a row that is a different line fills nothing;
- neither end is `N/A`;
- the stem is not just a voltage prefix: Queensland's `110KV_733` and `330KV_9919` share the stem `110KV` and `330KV` across
  unrelated corridors; and
- the equipment is not a `REACTOR` (already excluded).

`circuits.end_inferred` marks the filled circuits. In the 2025-01 tables the rule recovers four circuits and fires on
no ambiguous case:

| circuit | corridor | kV | region |
| --- | --- | --- | --- |
| `PARTUN_2` | Para to Tungkillo | 275 | SA1 |
| `ROBTUN_2` | Robertstown to Tungkillo | 275 | SA1 |
| `TUNTAB_2` | Tailem Bend to Tungkillo | 275 | SA1 |
| `CULWHY_2` | Cultana to Whyalla Terminal | 132 | SA1 |

Against the grid built with the two `set` rows, three corridors change: Para to Tungkillo goes from 1 to 2 circuits
(rating 714 to 1,429 MVA), the Whyalla Terminal to Cultana 132 kV path (two grid lines, through the Whyalla Central
connection point) from 1 to 2 (144 to 270 MVA each), and Tailem Bend to Tungkillo keeps two circuits but takes the sum of AEMO's
two normal ratings (1,230 to 1,103 MVA, where the override had kept the one circuit's rating scaled). Robertstown to
Tungkillo is unchanged. The `set` rows of `line_overrides.csv` are removed (the `set` action stays). Layer 1 of the holdout
build is unchanged: the corridors, ratios and the held-out share are the same, with one more conflated 132 kV corridor.

### In-service dates

The grid is a December 2026 snapshot that a replay of any date used whole. `data/grid/line_in_service.csv` (`grid_from`,
`grid_to`, `voltage_kv`, `in_service_from`, `note` with the source) dates the lines that entered service recently; the
build writes it to `NETWORK_LINE.in_service_from` (`_apply_line_in_service!`, NULL for a line always in service, build
metrics `lines_with_in_service_date` and `in_service_rows_skipped`). The three rows are EnergyConnect stage 2: Buronga to
Balranald (330 kV), Balranald to Dinawan (330 kV) and Dinawan to Wagga 330 STS (500 kV, as OpenStreetMap tags it),
all dated 2026-07-01. The date is a placeholder, not a fact: Transgrid (10 June 2026) says stage 2 "is
being energised following detailed commissioning checks" and that AEMO "will begin its inter-network testing on stage 2"
later in 2026, and no page read gives the date the lines enter market service (AEMO's page returns 403 to automated
clients and was not read). Replace it when AEMO confirms.

The rule: `nem_system` for a `NodalNetworkConfiguration` leaves out a line whose `in_service_from` is after
`Date(first(date_range))`, because a system has one topology and a line energised in the middle of a range cannot be half
present. Buses that the dropped lines leave outside the largest connected component (Dinawan 330 and 500 kV) are
dropped with their transformers and participation rows, and the weights of each region are renormalised; a unit placed
on such a bus throws an `ArgumentError`. The ISP sub-regional configuration builds from the same nodal grid and applies
the same rule to the branches it reduces to ISP lines: a Dinawan bus no label reaches takes the reference node of its region, which
carries no unit. A grid cache built before the column reads as always in service.

The second Bundey to Buronga circuit is not dated: the grid has it as one two-circuit line, so a line date cannot split it, and
no source read says when it entered service. The validation scripts' stage 2 line list (`PEC_STAGE2_ENDS`) is gone; their
`in service at 2026-06-01` variant uses the rule (`Variant.in_service_at`) and the held PST variant is kept.

### Effect on the layers (grid rebuilt from the same raw files, options of `GRID_METADATA`)

| layer | before | after |
| --- | --- | --- |
| 1, corridor recall and circuits equal (holdout build) | held out 30 corridors, circuits equal 76.67 %; conflated 148, 100 % | unchanged held out; conflated 149, 100 % |
| 2, RMS of E, as built / stage 1 | 166.8 / 130.1 MW | 166.8 / 130.0 MW (stage 1 is now the in-service variant) |
| 3, 34 binding constraints, median r of the as-built grid | 0.98 | 0.99 |
| 3, V-SA RMSE as built / in service | 0.109 / 0.093 | 0.110 / 0.094 |
| 3, VIC1-NSW1 RMSE in service, false terms | 0.064, 10 | 0.064, 8 |
| 3, V-S-MNSP1 RMSE in service, false terms | 0.104, 25 | 0.104, 23 |
| 4, SA1 slope | 0.95 | 0.96 |
| ISP sub-regional (2025-01-15), SESA-CSA thermal sum | 1,413 MW | 1,286 MW (ratio to IASR 1.79 to 1.63) |

No regression beyond the third decimal. The in-service variant reproduces the earlier hand-picked stage 1 variant, which
is what it replaces.

## Step 13: circuits whose other end only the description names

### The one-ended lines

After step 12, 561 `LINE` ids of 66 kV and above in `NETWORK_EQUIPMENTDETAIL` (2025-01) still have one end row (565 before the
sibling rule, counting the ids active in the month). Classes, by the resolver of this step:

| class | ids | note |
| --- | --- | --- |
| known end is not in `NETWORK_SUBSTATIONDETAIL` | 169 | `H14_MRDG`, `H13_ROSS` (Queensland element codes) and 49 `N/A`; neither end can be placed, so not attempted |
| line to a tee or through a third substation | 82 | `Cabooltr-T`, `Sydney N-Lane Cove-MacqPark`, the `_T` and `TEE` ids; no second substation |
| other end named, but no substation of the region matches | about 100 | wind-farm and mine connections, Queensland nodes AEMO does not list |
| known end not found in the description | about 50 | run-together names (`DarlngDnPS`), three-name lists |
| two ids of one site | 6 | `Morwell Ps 66kV` to `Morwell 220kV`: a transformer, not a line |
| several substations match | about 5 | two `Yass`, `Western Downs`; rejected |
| resolved | 135 | 29 by the codes of the id, the rest by the description (131 circuits remain after listings of one line per end are merged) |

Description patterns: Queensland `<end>-<end> <feeder> <kV>kV LINE` with truncated names (`Bouldercmb-Pandoin 7115`, `WestrnDwns-Orana`);
NSW `<end>-<end> <line number> <kV>kV LINE` or run together (`Sydney S Canterbury 911`); Victoria `<end> <end> <n> <kV>kV LINE`, whose
id is `<SUBSTATIONID>_<SUBSTATIONID><n>_<kV>` (`HWTS_SMTS1_500`, Hazelwood to South Morang): AusNet's codes are the AEMO substation
ids themselves, so no alias table is needed; South Australia `<end>-<end> <kV>kV LINE` with underscores (`Tailem_Bnd`); Tasmania `<end>-<end> <n>`.

### Resolver

`_aemo_resolve_end` (in `aemo_equipment.jl`) runs for each one-ended circuit of 66 kV and above left by the sibling rule:

1. The known end must be a listed substation. An id `<CODE>_<CODE><n>_<kV>` whose codes are the known end and a substation of its
   region gives the other end directly.
2. Otherwise the description loses its voltage, the word LINE, circuit numbers and digits, and is split at hyphens (two segments) or at every
   word boundary (one segment); three or more segments, a `-T` segment, `tee` or an id ending `_T` is a tee and resolves nothing.
3. One side must match the known end's name (consistency check) and the other the name of exactly one substation of the same region. Names are compared with
   the tokens of `match_aemo_substations` (`_aemo_name_tokens`: abbreviations expanded, stop words dropped); a description word stands for a name token
   when it is equal, its initial (with another word on the side), a prefix of 3 letters or more, or a subsequence of 3 letters or more with the same first
   letter (`Wlkmin`, `Tailem_Bnd`); a single run-together word of 6 letters or more may be a subsequence, with the same first and last letter, of two
   or more tokens (`WestrnDwns`).
4. Several matches are narrowed to those of the line's voltage; still several is ambiguous and nothing is filled.
5. A pair whose tokens are equal (two ids of one site) is not a line.
6. A line AEMO lists once per end (same line number after removing `<kV>KV_` and `/<n>`, or the same description, voltage and pair) is one
   circuit: the first id fills, and none does when a declared circuit of that line number exists.

`circuits.end_source` is `"sibling"`, `"description"` (description or id code) or `""`; `end_inferred` is `end_source != ""`. No alias table was needed.

### Recovered circuits (2025-01 tables)

| region | sibling | description |
| --- | --- | --- |
| VIC1 | 0 | 33 |
| NSW1 | 0 | 34 |
| QLD1 | 0 | 35 |
| SA1 | 4 | 14 |
| TAS1 | 0 | 15 |

By voltage: 500 kV 8, 330 kV 15, 275 kV 23 (3 of them sibling), 220 kV 24, 132 kV 49 (1 sibling), 110 kV 14, 66 kV 2.

### Through circuits

A corridor's circuits count on every line it runs along, and an OSM way often draws two circuits on one line where AEMO lists one
circuit per substation pair: Heywood to Moorabool 500 kV is a double circuit of which Mortlake and Tarrone each cut into one
circuit. Setting each segment to the count of its own corridor would drop the circuit that bypasses the substation. Two rules, both path based
and using the corridor search (`aemo_corridors`, `_conflate_aemo_equipment!`):

1. The corridor walk has a third tier, `through = true`: after the tee and relaxed passes find nothing, the path may also pass through
   matched substations (at most three, within 1.5 times the straight distance plus 5 km). `via = "through"` marks such a corridor.
2. A line takes the value of the corridors that find it by tees or relaxation, as before. A through corridor then adds to that: when the value would lower the
   OSM or GA circuit count of the line, the line takes the sum of the circuits of all corridors that run along it (through corridors included),
   capped at the tag (`aemo_lines_through`, 30 lines). A line only through corridors reach takes the corridor with the most circuits, as the
   relaxed pass did before the matched substations closed it.
3. Guard: circuits recovered from descriptions can be a subset of a corridor's (an unresolved parallel circuit leaves the count short), so a
   line whose corridors all hold such circuits does not lower an OSM or GA tag (`aemo_lines_kept`, 13 lines).

Choice for recall: the layer 1 table gives recall with and without through corridors (`recall_pct`, `recall_without_through_pct`): through corridors are
corridors AEMO lists that the grid holds, but a path through a matched substation is also the one most likely to be a coincidence of geometry.

### Sum rule against a maximum rule

The sum can count a cut-in circuit twice: Elaine cuts into one circuit of Ballarat to Moorabool, and AEMO's Ballarat to Moorabool corridor may list both,
so Elaine to Moorabool towers would carry 2 circuits, not 3. The alternative (B) takes the most circuits of any corridor on the line, never below an OSM or
GA tag when a corridor on the line is a through or description-derived one, and never above the tag unless the line's own direct corridor says so.
Both were built from the same raw files (A is the sum rule with the guard above) and scored; 49 lines differ.

| score | A, sum rule + guard | B, maximum rule |
| --- | --- | --- |
| 3, mean, median r2, share above 0.8 | 0.92, 0.98, 0.94 | 0.92, 0.98, 0.94 |
| 3, constraints whose r2 moves more than 0.05 against a25d91f9 | none | none |
| 3, V>>NIL_ELML_BAML2 r2 | 0.977 | 0.977 |
| 3, V-SA RMSE in service, false terms | 0.093, 21 | 0.097, 22 |
| 3, VIC1-NSW1 RMSE in service, false terms | 0.072, 9 | 0.090, 9 |
| 3, V-S-MNSP1 RMSE in service, false terms | 0.102, 23 | 0.099, 23 |
| 4, loss-factor slope VIC (NSW, QLD, SA, TAS) | 1.23 (1.08, 1.01, 0.99, 0.79) | 1.24 (1.08, 1.01, 0.99, 0.79) |
| 2, RMS of E, as built | 169.9 MW | 171.5 MW |
| 1, holdout build: conflated corridors, circuits equal | 91.53 % | 86.21 % |
| 1, holdout build: held out corridors, circuits equal | 81.25 % | 84.38 % |

B does not fix the cases that prompted it: Elaine to Moorabool and Ballarat stay at 3, Gladstone to Calliope goes to 5, South Morang to Thomastown to 4, and Ararat
(a line only through corridors reach) to 6 circuits. It brings back the Mortlake to Tarrone and Cressy to Mortlake decreases (2 to 1), and lowers some SA 275 kV and
Tasmanian lines to one circuit. On layer 3 the variants tie, and B is worse on VIC1-NSW1, V-SA, layer 2 and layer 1, so A is adopted and B's code removed. The
layer 3 score cannot tell whether Elaine carries 2 or 3 circuits: the constraint's r2 is 0.98 either way. The doubts about Elaine, Gladstone to Calliope and South Morang
to Thomastown stay open (they are listed among the least certain increases below); they need the cut-in structure of the substations, which the corridor search
does not read.

### Result against the cache of a25d91f9

Corridors matched 417 to 511, conflated 388 to 461, grid lines on a conflated corridor 575 to 658. Of the 3,799 grid lines, 94 change (50 their circuit
count, all their rating). At 220 kV and above, 24 lines change rating only; one line decreases and 30 increase.

Decrease (1): Tarrone to Heywood 500 kV, 2 to 1 circuits (6,235 to 2,771 MVA). The OSM tag is 1; AEMO lists `HYTS_TRTS1_500` (1) and the Heywood to
Moorabool corridor (2) runs along it, so the sum is 3 but is capped at the tag. The earlier cache had 2 from the Heywood to Moorabool path claim alone.
The other decreases of the first version (Mortlake to Tarrone, Cressy to Mortlake, Armidale to Dumaresq, Magill to Para, Western Downs to Orana, Mount Lock,
Belalie, Tarong, Liapootah to Waddamana) are gone: the through sum or the guard keeps the tag.

Increases, with the reason: corridors AEMO lists with more circuits than the tag or the earlier cache (new corridors from recovered circuits, their circuits added to
lines the through corridors cross): Alcoa to Heywood and South Morang to Hazelwood 500 kV (1 to 2); Ingleburn to Wallerawang 330 kV (1 to 2, through
Sydney South); SA 275 kV Para to Robertstown, Tungkillo, Davenport, Canowie and Mokota lines (1 to 2, second circuit recovered); Calvale to Stanwell (1 to 3);
Strathmore to Nebo (3 to 4); Gladstone to Calliope River (1 to 4, one direct plus three through circuits); Golden Plains to Cressy (1 to 2);
Glenrowan to Shepparton and Dederang to Glenrowan (2 to 3, the Dederang to Shepparton circuit added); Elaine to Moorabool and Elaine to Ballarat (2 to 3, the
Ballarat to Moorabool double circuit plus the Elaine circuit: the first version cut them to 1); Templestowe to Thomastown, Rowville to Ringwood and
Gardiner and Richmond 220 kV lines (1 to 2); South Morang to Thomastown (2 to 3); Liapootah to Chapel Street (2 to 3). The Gladstone, Calvale, Strathmore and Chapel Street increases are the
least certain.

### Spot checks against public knowledge (no web; confidence in the resolved pair)

High: Hazelwood to South Morang 500 kV (`HWTS_SMTS1_500`), Keilor to Sydenham 500 kV, Dederang to South Morang 330 kV (two circuits), Dederang to Mt Beauty
220 kV, Rowville to Richmond 220 kV, Moorabool to Terang 220 kV, Bendigo to Kerang 220 kV, Waddamana to Lindisfarne 220 kV (two circuits), Para to Robertstown
275 kV, Para to Magill 275 kV, Armidale to Dumaresq 330 kV (`8C`), Stanwell to Calvale 275 kV (`8873`, `8874`). Medium: Blackstone to Greenbank 275 kV
(`8887`, `8888`), Bannaby to Marulan 330 kV (`35`, `36`), Mount Lock to Canowie 275 kV. The circuit counts of the Tasmanian Tungatinah to New Norfolk lines could not be checked from memory.

### Effect on the layers (grid rebuilt from the same raw files; layer 1 on a holdout build of each state, both read with the code of their state)

| layer | before | after |
| --- | --- | --- |
| 1, corridors with both ends matched, found (recall) | 458, 419 (91.5 %) | 541, 513 (94.8 %); without through corridors 483 (89.3 %) |
| 1, holdout build: held out corridors, circuits equal; conflated corridors, circuits equal | 30, 76.67 %; 149, 100 % | 32, 81.25 %; 189, 91.53 % |
| 2, RMS of E, as built | 166.8 MW | 169.9 MW (V-SA 26.6 to 25.6 MW against 42.9; VIC1-NSW1 354 to 355 against 338) |
| 3, mean r2 of the 34 binding constraints, share above 0.8 | 0.92, 0.94 | 0.92, 0.94 (V>>NIL_ELML_BAML2 0.98 to 0.98) |
| 3, V-SA RMSE as built / in service | 0.110 / 0.094 | 0.098 / 0.093 |
| 3, VIC1-NSW1 RMSE in service, false terms | 0.064, 8 | 0.072, 9 |
| 3, V-S-MNSP1 RMSE in service, false terms | 0.104, 23 | 0.102, 23 |
| 4, loss-factor slope NSW, QLD, SA, TAS, VIC | 1.05, 1.00, 0.96, 0.80, 1.12 | 1.08, 1.01, 0.99, 0.79, 1.23 (with 132 kV at 0.92: 1.05, 1.00, 0.93, 0.79, 1.22) |
| 4, refit of the resistance scale (275 kV, 132 kV) | 0.635, 0.871 | 0.641, 0.915 (0.075 above the build factor 0.84: `RESISTANCE_SCALE` 132 kV set to 0.92, see below) |
| ISP sub-regional thermal sum, CSA-NSA, SEV-MEL, MEL-WNV | 1,671, 15,142, 10,477 MW | 2,386, 18,676, 10,147 MW |

Regressions:

- Layer 1, circuits equal of conflated corridors, 100 % to 91.5 %: by design, since a line that carries through circuits or keeps its tag no longer shows the
  count of its own corridor; held out corridors improve (76.67 to 81.25 %).
- Layer 4, VIC1 slope 1.12 to 1.23 and the 132 kV fit 0.871 to 0.915: the Victorian 220 kV and 500 kV circuit counts now follow AEMO's, and the 132 kV fit
  moved 0.075 against the build factor 0.84 (see the refit below).
- ISP: CSA-NSA (1.45 to 2.08 of the IASR limit) and SEV-MEL (2.13 to 2.63) thermal sums rise with the South Australian and Victorian circuit counts; those limits are stability limits, as in step 11.
- VIC1-NSW1 RMSE in service 0.064 to 0.072.

### Refit of the 132 kV factor

The 132 kV fit (odd months) is 0.915 on the adopted cache, 0.075 above the build factor 0.84, so Step 9 and 10's rule was applied. Fitted on the units
of four regions and scored on the fifth, the free factors give no region worse than the textbook resistances (RMSE of the loss factor, textbook to fit without
the region: NSW 0.031 to 0.030, QLD 0.038 to 0.024, SA 0.016 to 0.015, TAS 0.022 to 0.020, VIC 0.018 to 0.018), and the factors fitted without a region lie between
0.78 and 1.03 at 132 kV, around 0.915. `RESISTANCE_SCALE` therefore takes 0.92 for 132 kV and the cache was rebuilt once more. On the rebuilt cache the 132 kV fit is
0.915 again (0.005 from the build factor); 275 kV stays at 0.641 against 0.63. Layer 3, layer 2 and the ISP sums do not depend on the factors and are unchanged.

## Step 14: unit locations from constraint factors

Layers 1b and 4 check where units sit only indirectly. The unit factors of NEMDE's thermal constraints locate them directly: a unit's factor in a
constraint is the sensitivity of the monitored flow to its output, balanced at its regional reference node, so a unit on the wrong bus misses its factors
across every constraint it appears in. `scripts/grid_validation/layer5_unit_locations.jl` takes the 444 system-normal thermal constraints dispatched in
2026-06, evaluated by layer 3 on the network in service on 2026-06-01, keeps the 257 whose factors the grid explains (R² at least 0.8, five placed units),
and for each of the 387 connection points with a factor of at least 0.01 scores every grid bus by the RMS error of its model factors
([report](grid-validation/layer5-unit-locations.md)). A connection point is `consistent` when its placed bus is within 0.25 of the factors' RMS or within
1.25 times the best bus's error; `misplaced` when some bus halves the error over at least four constraints and the near-best buses lie within 50 km
(with two or three constraints, some bus among thousands fits by chance).

### Findings and fixes

| Finding | Cause | Fix |
| --- | --- | --- |
| Tumut 3, Shoalhaven and Kidston pumps at twice the factors' RMS | A scheduled load's factor applies to its consumption, so its sign is opposite to an injection's | Layers 3 and 5 flip the sign of `LOAD` units; layer 3's mean R² 0.92 to 0.94 |
| Ararat Wind Farm (220 kV TNI) on Crowlands 220 kV | The connection-voltage step took the nearest 220 kV bus in a straight line | The step follows lines and transformers first (21 km line and transformer to Ararat Terminal Station), unless that path is more than `UNIT_BUS_CP_DETOUR_KM` (10 km) longer than the straight line to the nearest bus at the voltage, which keeps Snowtown 2 North at its own 275 kV yard instead of a 132 kV walk to Bungama |
| Callide B and C read their loss factors at Calliope River, 79 km away; Mannum 2 Solar at Magill | TNIs QCAB and QCAC have no load location of their own and borrowed the Calliope River name by their first three characters; SMAE borrowed every SA "SMA" location | Borrowed prefix names keep those sharing a word with the station name, and a borrowed substation must lie within `UNIT_BUS_CP_PREFIX_MAX_KM` (60 km) of the TNI's units |
| Crookwell 3 on the Crookwell 1 66 kV yard | Matched by name to the older wind farm | Override to the Crookwell 2 330 kV substation, AEMO's only Crookwell 330 kV yard |
| Bannerton Solar Park and Mt Gellibrand Wind Farm on their own 66 kV buses | The open-data 66 kV network reaches their TNIs (Wemen and Geelong terminal stations) only through long zone-substation chains | Overrides to the TNI's 66 kV bus, where the factors fit (0.27 to 0.06 and 0.61 to 0.23) |

Raising transformer or sub-transmission reactances does not explain the remaining misfits (at most four more consistent connection points under
transformers x0.25 or lines at 132 kV and below x2), nor does opening the Gladstone 275/132 kV transformers or the Spring Hill circuits through Tallawarra.

### Constraint descriptions to grid elements

Layer 5 is only as good as layer 3's reading of the constraint descriptions, so the failures of the 444-constraint sample were sorted by cause:

| Cause | Constraints | Fix |
| --- | --- | --- |
| "Ararat to Waubra" resolved to the 0.1 km stub from Ararat Terminal Station to the tee on the Waubra to Crowlands line, which carries only Ararat's own flow (R² 0.13); likewise Snowtown to Bungama (R² 0.33) | 3 | At a tee, the monitored line continues past a stub whose reactance is under 5% of the next section's |
| "trip of the parallel line" not read as a parallel circuit (a parallel trip scales the monitored branch's sensitivities and leaves their shape) | 10 | `parallel` joins `other` and `remaining` |
| Trailing qualifiers ("considering NCSPS action") left in the tripped element's name, mostly Tasmania, and "Mt Lock" against OpenStreetMap's "Mount Lock" | 15 | Qualifiers dropped like `with ...`; `Mt` reads as `Mount` |

Resolved constraints went from 268 to 293 of 444, and those with R² at least 0.8 from 242 to 273. Still unresolved: Snowy 2.0's Maragle and Ravine, Uungala,
Albury, Boggabri East and Metz Tee are not named in OpenStreetMap, and Uranquinty and Corowa only as zone substations. Three constraints on the Ballarat North,
Buangor, Ararat and Stawell 66 kV lines have no grid sensitivity because the grid's 66 kV chain ends at Stawell; the Powercor line beyond is not mapped. Four
Murray to Dederang constraints (R² 0.65) run with the Dederang bus-splitting scheme enabled, a configuration the system-normal grid does not reproduce; they
had pulled the northern Victorian solar farms towards southern NSW buses until layer 5 adopted layer 3's R² floor of 0.8.

### Result

| Measure | Before | After |
| --- | --- | --- |
| Consistent connection points | 349 of 387 (67.6 GW) | 367 of 387 (70.4 GW) |
| Misplaced | 12 (2.6 GW, five of them fitted on two constraints) | 3 (0.6 GW) |
| Ambiguous | 26 (4.5 GW) | 17 (3.8 GW; 11 of them on four constraints or fewer) |
| Layer 3, 34 constraints: median and mean R² | 0.98, 0.92 | 0.99, 0.96 |
| Layer 3, 444 constraints: resolved, R² at least 0.8 | 268, 242 | 293, 273 |
| Layer 4 QLD1 correlation | 0.87 | 0.88 |

The added constraints carry interconnector terms the grid matches less well: V-SA correlation 0.984 to 0.967 and Basslink RMSE 0.79 to 0.89, as the parsed
Tasmanian constraints bring Basslink terms into the sample.

The three still misplaced are network questions, not matching ones: the Gladstone 132 kV units fit Boyne Island 132 kV better than their own yard, and
Guthega fits the Murray 330 kV side better than its 132 kV bus. The ambiguous ones with ample evidence are Tallawarra (Dapto 330 kV fits better than
its 132 kV yard), Beryl Solar Farm (Beryl 132 kV against 66 kV), The Bluff Wind Farm and Hume (Vic).

## Step 15: a year of constraints, and three switching states

### A wider sample

Layer 5 read only the constraints dispatched in 2026-06, so 11 of its 17 ambiguous connection points rested on two to four constraints. It now reads
every cached month of the year to 2026-06 (nine months: 510 dispatched constraints, 290 kept with R² at least 0.8). The versions of one constraint
(`_R2`, `_R5`, `_T`, `_S`, `_SIP` suffixes) share their factors and count once: their factors and model rows are averaged, so Laverton North's eight
constraints are three families and Yallourn's two are one. Constraint ids whose first letter names no region are reported as such by layer 3.

### Normally open ties

Three connection points kept missing their factors over 10 to 90 constraint families, each where the grid joins two networks that run apart. AEMO
lists the equipment, so the grid is not wrong about what exists, only about what is closed. The build now takes three reviewed files after the
in-service dates:

| File | Row | Evidence |
| --- | --- | --- |
| `transformer_open.csv` | Hume 132/66 kV | The 132 kV side runs to Albury (NSW), the 66 kV side to Wodonga (Victoria). Closed, it loops NSW and Victoria through 66 kV: Hume (Vic) relative error 0.49 closed, 0.21 open; N>>NIL_060 R² 0.92 to 0.998 |
| `bus_split.csv` | Calliope River 275 kV, with Wurdong | AEMO's Gladstone 132 kV (T5_GLAD) has its own 275/132 kV transformers on line 867 from Wurdong, apart from Gladstone 275 kV (H7_GLAD) and its line 818; OSM draws one substation. Gladstone units 3 and 4: 0.61 to 0.32; Q>>NIL_CPWU_CLWU R² 0.85 to 0.98 |
| `line_open.csv` | Guthega to the Munyang junction, 132 kV | Guthega runs radial to Murray: 0.33 to 0.07; N>>NIL_1, N>>NIL_01_62 and N>>NIL_07 R² 0.97 to 0.98, then 0.995 |

Opening the Gladstone power station's own inferred 275/132 kV transformer instead was tried and changed nothing (0.61 to 0.60). Laverton North fits
Geelong better than Altona 220 kV, but on three constraint families; AEMO lists Altona 220 kV with Keilor and Brooklyn lines only, as the grid has it.

### Circuit numbers and two aliases

NSW and Queensland descriptions carry AEMO's circuit number in brackets ("Molong to Orange North (94T)"), and `NETWORK_EQUIPMENTDETAIL` gives
each number's two end substations. Layer 3 now falls back to that circuit, its ends matched to grid substations by `match_aemo_substations`, when the
names fail. It does not override names that resolve: a line cut in at a new substation keeps its number on one section (circuit 01 now runs Canberra to
Stockdill, 62 Walla Walla to Jindera), which would move N>>NIL_01_62 from R² 0.995 to 0.42. Two reviewed aliases in `substation_aliases.csv` join AEMO
substations that OSM names differently: Uranquinty 132 kV is OSM's "Uranquity Switching Station", and Albury 132 kV is "Union Rd ZS" (both with the lines
AEMO lists). The conflation then matches 514 AEMO corridors instead of 511; layer 3's constraints with R² at least 0.8 go from 273 to 280 of 444 and
layer 5 keeps 297 instead of 290, with the same classes. Still absent from OSM: Maragle and Ravine (Snowy 2.0), Uungala, Culcairn 330 kV, Narrandera
132 kV, Metz Tee and Boggabri East.

### Outage constraints

More months add almost no evidence: the system-normal constraints NEMDE dispatched in the twelve months to 2026-06 number 512, against 510 in nine.
Most units sit in outage constraints instead ("Out = Bayswater to Regentville (31), avoid O/L ..."): Rangebank BESS has factors in 427 of them and 4
system-normal ones. Layer 3 now reads the outage element and removes it with the tripped one, by the compensation of the trip generalised to two branches
(`s_m' = s_m + P_mK (I - diag(α) P_KK)⁻¹ diag(α) S_K`, α the share of each branch's circuits out). Layer 5 samples the 2,312 system-normal and outage
thermal constraints dispatched in the year: 1,400 resolve, 1,207 are kept (R² at least 0.8, five placed units), against 297. It evaluates 435 connection
points instead of 403: 416 consistent (78.5 GW), 16 ambiguous, 3 misplaced and 2 unplaced. Layer 3's own system-normal report is unchanged. Reading
outage alternatives ("96L or 96R": the first), "O/S", MWP codes and numbered transformers ("#4 TX") then resolves 1,466 (1,261 kept); circuit
breakers, buses and protection schemes as outages stay unparsed.

The new flags: Summerfield BESS (SA) fell back to the region's main bus, as neither OSM nor the OpenElectricity snapshot holds it; it connects at
ElectraNet's new Tepko 275 kV substation, 17 km of line from Tungkillo (Project Summer), and `unit_bus_overrides.csv` now places both units on Tungkillo
275 kV, where they are consistent (418 of 437 then); Mornington and Rangebank BESS sit just over the line (relative error 0.26 on
five families), not from placement: at Cranbourne 220 kV the model overstates their South Morang transformer factors (0.56 against AEMO's 0.42 on
V>>NIL_SMTX_SMTX_R2) and understates Rowville to Tyabb (0.77 against 1.0), so the best fit drifts to eastern Melbourne 66 kV buses 28 km away. It is the
South Morang transformer misfit of layer 3 again; Newport (0.70 on five) fits Brunswick 66 kV better than its 220 kV junction. Tallawarra now has 85 families and is at 0.27, still best at
Dapto 330 kV.

Tallawarra is not misplaced: every Illawarra 132 kV bus behind Dapto's 330/132 kV transformers fits equally (relative error 0.37), and Dapto 330 kV
itself only to 0.22. On Marulan to Dapto (8) and Marulan to Avon (16) constraints AEMO gives Tallawarra the factors of Kangaroo Valley (-1.0 on
N>>NIL_8_3W against the model's -0.61), with the same Dapto lines (8, 10, 11, 18) in AEMO's list and the grid. Opening Tallawarra to Spring Hill
changes nothing, and scaling Dapto to Kangaroo Valley's reactance by 0.3 moves the error from 0.379 to 0.373 only: the misfit spreads over the southern
Sydney 330 kV ring and is a case for fitting corridor reactances, not for a placement override.

### Result

| Measure | Step 14 (June) | Year, variants counted once | With the switching states |
| --- | --- | --- | --- |
| Connection points evaluated | 387 | 403 | 403 |
| Consistent | 367 (70.4 GW) | 381 (73.5 GW) | 385 (74.1 GW) |
| Misplaced | 3 | 4 | 0 |
| Ambiguous | 17 | 18 | 18 (10 on one constraint family) |

Layers 2 to 4 barely move (interconnector correlations within 0.01, loss-factor fits in the third decimal), and layer 1 loses one matched 132 kV
corridor, Guthega to Munyang, which AEMO lists and the grid now holds open. The ambiguous points left are mostly evidence-poor: Yallourn, Newport,
Somerton, Mornington and Rangebank on one family each. With ample evidence: Tallawarra (Dapto 330 kV fits better than its 132 kV yard), Beryl Solar
Farm, The Bluff and Kingaroy Solar Farm, whose factors look like a 275 kV connection though OSM ties Kingaroy into a 66 kV mesh from Tarong.

### Corridor reactances

`scripts/grid_validation/fit_reactances.jl` fits one reactance multiplier per corridor group (lines by region and voltage, those below 220 kV by
region, transformers by region; 19 groups) to the 1,466 constraints the outage sample resolves, by coordinate search over 0.5 to 2, on 80% of the
constraint families, holding out the rest. Mean 1 - R² falls from 0.0788 to 0.0740 on training and from 0.0736 to 0.0699 on the held-out families: the
gain carries over, but it is small (constraints at R² 0.8 or more: 247 to 248 of 276 held out). Five of the nine multipliers moved sit at the edge of
the search (QLD 275 kV lines 0.5, SA 275 kV lines and transformers 2, Tasmania 220 kV 2, Victoria below 220 kV 2), which no textbook error explains
across a whole region. Layer 5 gains six consistent connection points (Brendale BESS, and the Morwell 66 kV group from 0.25 to 0.22) and loses Kingaroy
to misplaced; Mornington, Rangebank, Newport and Tallawarra do not move. The multipliers stay out of the build: regional scaling is not where the
remaining misfits are, which sit on single corridors (South Morang, the southern Sydney ring) and want topology or rating data, not a fitted scale.
Report: [reactance-fit.md](grid-validation/reactance-fit.md).

### Transformers AEMO files under no substation

The corridor that does move is South Morang 330/220 kV. AEMO lists its H1, H2 and H3 transformers with `SUBSTATIONID` `N/A`, so the build never saw them
and inferred five units from the line ratings. 23 transmission transformers (both windings 110 kV or more) are filed that way. The build now gives
them the substation their description names: the substation of the other units sharing the name prefix ("S Morang" is SMTS), a substation id equal to
the prefix ("ELTS"), or the one substation description that matches. 13 recover (South Morang ×3, Elaine ×3, Cranbourne, Moorabool, Heywood M3,
Tomago, Beaconsfield West, Marulan, Mudgeeraba); Holroyd, Rookwood Road, Yuleba North, Eurobah and Larapinta have no AEMO substation and stay
inferred. South Morang 330/220 kV goes from five units to three, Heywood 500/275 kV from two to three, Moorabool 500/220 kV from one to two. The South
Morang transformer constraint rises from R² 0.922 to 0.949 and Moorabool to Geelong from 0.935 to 0.950; layer 5 has 423 of 437 connection points
consistent (79.1 GW), 11 ambiguous and 3 misplaced (Newport, Mornington and Rangebank, unchanged). The five Morwell 66 kV connection points (Latrobe Valley BESS,
Bald Hills, Bairnsdale, Phillip Island BESS) become consistent, and Somerton and Cherry Tree now fit best at South Morang 220 kV. Correcting Holroyd,
Rookwood Road and Yuleba North to AEMO's unit counts by hand moves nothing, so they stay inferred.

An outage naming several circuits now removes them all: "Out= 8820 and 8864 (Western Downs to Braemar)" took one of the two circuits, which left
Western Downs a second exit, where AEMO's factors (1.0 for every Western Downs unit on Coopers Gap to Halys) show it radial through Coopers Gap.
Coopers Gap's relative error falls from 0.51 to 0.36. The remaining misfit is `Q>WDHA_CGHA_BRTX2`, where AEMO also gives the Western Downs units the
same factor as Coopers Gap with Western Downs to Braemar in service, a simplification of AEMO's equation rather than of the network.

### Cut-in switching stations

The names that match no grid bus were mostly three switching stations cut into existing lines and absent from OSM: Ravine (Upper Tumut to Yass,
Transgrid line 2, now 6X and 2) and Maragle (Upper Tumut to Lower Tumut, line 64, now 64 and 6M), built for Snowy 2.0, and Uungala (Stubbo to
Wellington, Central-West Orana). With Snowy 2.0 and HumeLink not yet connected, nothing else is in service at Ravine or Maragle, so each section
carries the whole line's flow and the validation resolves a section to the grid's original line. Together with "using 15 min ratings" read as noise
(Collector was there all along) and station codes (YPS, HWPS, ROTS, TIPS, Robt, Can, Temp W) and misspellings (Herron, Dumarq, Chinchllia) spelt out,
81 of 82 Ravine and Maragle constraints resolve at median R² 0.997, all 8 Uungala ones at 0.977, and layer 5 keeps 1,359 constraints (from 1,261).
Layer 3's system-normal set at R² 0.8 or more grows from 278 to 287. The connection-point classes do not move: these corridors' units were already
consistent. The cut-ins stay out of the build, which has no coordinates for them; Uungala Wind Farm's own injection sits on a line end.

### Lines passing a substation

Culcairn 330 kV Switching Station and Metz STS are in OSM but never became buses: the Wagga to Jindera line passes 70 m from Culcairn's small ring,
and the Armidale 132 kV line 19 m from Metz, with no vertex in either ring. The build now samples each AC way every 50 m and cuts it at a substation
it passes within 150 m of, when the substation's voltage tag lists the line's voltage (or, untagged, its name says switching station, terminal
station, STS or TS and the line is 110 kV or more). A substation a same-voltage way already reaches is left alone, so a line beside a station other
lines serve does not become a tee; points within 200 m of a way end and ways under 500 m are not cut. Twelve substations join the network (Culcairn,
Canberra STS, Metz, Goorambat East, Berrybank, Karadoc, Blacktown, Ross River and four 66 kV zone substations), with 13 more lines. Culcairn's
constraints resolve (3 of 4, median R² 0.994), Metz's resolve but hold fewer than 3 placed units, and layer 3's system-normal set at R² 0.8 or more
grows from 287 to 289. Narrandera 132 kV and Boggabri East are not in OSM at all.

## Current state and open gaps

```mermaid
flowchart LR
    subgraph done["Built and validated"]
        A["nodal grid: 3,218 buses, 3,797 lines,<br/>405 transformers, 3 HVDC links"]
        B["99.8% of registered MW placed<br/>off the fallback bus"]
        C["layer 3 mean R² 0.94;<br/>layer 4 correlation 0.73 to 0.90;<br/>layer 5: 385 of 403 units consistent"]
        D["ISP sub-regional system:<br/>15 nodes, 18 lines"]
    end
    subgraph open["Open"]
        E["Loss scale: per-class resistance factors fitted;<br/>Powerlink/ElectraNet conductor data would replace them"]
        F["Heywood vs EnergyConnect split:<br/>AEMO publishes only their sum"]
        G["Tasmania north-west mine loads:<br/>confidential"]
        H["NodalACNetworkConfiguration:<br/>not started"]
    end
```

To reproduce the results: build the cache with `populate_grid` (or `scripts/populate_grid.jl`), then run
the layer scripts in order with
`julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/<layer>.jl`.
