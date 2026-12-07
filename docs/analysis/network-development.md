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
    C --> F["AEM: read_isp_nodes,<br/>read_isp_unit_nodes"]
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
    OSMT --> BN["build_network!<br/>(topology.jl, parameters.jl)"]
    GAT --> BN
    BN --> NT["NETWORK_SUBSTATION, NETWORK_BUS, NETWORK_LINE,<br/>NETWORK_TRANSFORMER, NETWORK_DCLINK, NETWORK_BUILD_REPORT"]
    ABS --> PB["build_postcode_buses!<br/>(areas.jl)"]
    PL --> PB
    RIN --> DS["build_dnsp_substations!<br/>(rin.jl)"]
    NT --> PB --> LP
    NT --> DS --> LP["build_load_participation!<br/>(participation.jl)<br/>LOAD_PARTICIPATION"]
    OE --> FB["build_facility_buses!<br/>OE_FACILITY, FACILITY_BUS"]
    NT --> FB
    LP --> V{"_validate_grid_tables"}
    FB --> V
    V --> DB[("grid.duckdb")]
```

### Topology (`build_network!`)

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
ratings. `conflate_aemo_equipment!` (`AustralianElectricityMarketsData`, `src/grid/aemo_equipment.jl`) matches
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
conflate_aemo = true, holdout = false)` runs it after `build_network!`; the `holdout` option leaves a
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
    D["regional demand"] --> I["MAJOR_INDUSTRIAL_LOADS take their share first<br/>(Tomago, Cadia, Boyne Island, Sun Metals,<br/>Powerlink CSG, mining and rail groups, Portland,<br/>Bell Bay, Risdon, Boyer, Olympic Dam, Snuggery)"]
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
    RD --> NM["isp_node_bus_map<br/>seed buses by ISP unit memberships,<br/>propagate by reactance distance"]
    ISPDB[("isp.duckdb")] --> NM
    NM --> LE["isp_line_equivalents<br/>parallel x and r of crossing branches,<br/>summed ratings"]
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
| 4 | modelled loss factors against AEMO's | correlation 0.82 to 0.91 by region |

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
| Uniform or per-voltage resistance scaling | fixes one region's slope, breaks another's |
| Denser layer 4 sampling | no region moves by more than 0.01 |
| Opening the Darling Downs 110 kV loop | Queensland 0.85 to 0.83 |
| Tasmanian west coast mine loads | 0.004 per unit, no sourced figure |
| Black Range series compensation (50%) | layer 3 mean 0.9229 to 0.9231 |
| Energex and Ergon zone substation demand | spreadsheets answer 403 to scripts |

## Current state and open gaps

```mermaid
flowchart LR
    subgraph done["Built and validated"]
        A["nodal grid: 3,218 buses, 3,797 lines,<br/>405 transformers, 3 HVDC links"]
        B["99.8% of registered MW placed<br/>off the fallback bus"]
        C["layer 3 mean R² 0.92;<br/>layer 4 correlation 0.82 to 0.91"]
        D["ISP sub-regional system:<br/>15 nodes, 18 lines"]
    end
    subgraph open["Open"]
        E["Queensland loss scale (slope 0.65):<br/>needs Energex/Ergon zone substation demand<br/>or Powerlink line data"]
        F["Heywood vs EnergyConnect split:<br/>AEMO publishes only their sum"]
        G["Tasmania north-west mine loads:<br/>confidential"]
        H["NodalACNetworkConfiguration:<br/>not started"]
    end
```

To reproduce the results: build the cache with `populate_grid` (or `scripts/populate_grid.jl`), then run
the layer scripts in order with
`julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/<layer>.jl`.
