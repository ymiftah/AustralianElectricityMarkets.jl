# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Version 0.2 is a rewrite. The package becomes four registered packages and gains a replica of
AEMO's NEM dispatch engine (NEMDE) in PowerSimulations.jl. The entries below describe the change
against 0.1.3.

### Breaking

- The project is split into four packages in peer subdirectories (`AustralianElectricityMarkets/`,
  `AustralianElectricityMarketsCache/`, `AustralianElectricityMarketsData/`,
  `AustralianElectricityMarketsSimulations/`) sharing a root Julia workspace and nested per-package
  `test/` workspaces:
  `AustralianElectricityMarketsCache` (configuration, DuckDB connection, cache metadata),
  `AustralianElectricityMarketsData` (NEMWEB download and cache population),
  `AustralianElectricityMarkets` (readers and PowerSystems.jl system construction) and
  `AustralianElectricityMarketsSimulations` (NEMDE formulations and runs in PowerSimulations.jl).
- All four packages require Julia 1.13 or later.
- The Python `nemdb` dependency, `PyHiveConfiguration` and `fetch_table_data` are removed. NEMWEB
  MMSDM archives are downloaded natively with `populate(db, table, start, stop)` from
  `AustralianElectricityMarketsData`, which is idempotent per archive month (pass
  `force_new = true` to refresh). `populate_legacy_archive` covers months before 2015.
- `HiveConfiguration(; hive_location, filesystem)` is the only configuration and reads no
  environment variables; `filesystem` is `"file"`, `"s3"` or `"gs"`. `aem_connect` returns an
  `AEMDB`. `list_available_tables` moves to `AustralianElectricityMarketsData` and is no longer
  exported by `AustralianElectricityMarkets`.
- Readers query the parquet cache through DuckDB instead of TidierDB, and live in the `Readers`
  submodule, re-exported at the top level. They take the range of interval-ending
  `SETTLEMENTDATE` stamps they read, and `as_of` and `resolution` as keywords:
  - `read_units`, `read_interconnectors` and `read_demand` take `date_range`.
  - `read_energy_bids` is removed: `read_offers` returns every bid row, `read_bids` the energy
    bids and `read_fcas_bids` the FCAS bids, with flat `PRICEBAND1`-`PRICEBAND10` and
    `BANDAVAIL1`-`BANDAVAIL10` columns.
  - `read_demand` returns `TOTALDEMAND`, `LOSSDEMAND` and the regional semi-scheduled UIGF.
- `nem_system(db, config; date_range)` takes the dispatch range as a keyword, and
  `nem_network(db; date_range)` builds the base network alone.
- `set_renewable_pv!`, `set_renewable_wind!` and `set_hydro_limits!` are replaced by
  `set_regional_availability!(sys, db, date_range; resolution = Minute(5))`, which attaches
  per-unit availability from UIGF and dispatch limits.
- `set_demand!` attaches `TOTALDEMAND` as `max_active_power` and `LOSSDEMAND` as `loss_demand`,
  throws on missing or non-finite demand, and replaces both series on a repeat call.
- `set_market_bids!` stores each unit's offer in a `NEMUnitData` supplemental attribute
  (`NEMOfferCost`, one `NEMEnergyBid` per side, `NEMFCASBid`s), as series keys, instead of a
  `MarketBidCost` alone.
- The cached table schemas changed. Repopulate an 0.1 cache with `populate(...; force_new = true)`.
- The NEMDE pipeline stages that `nem_system` runs (`set_unit_conditions!`, `add_nem_constraints!`,
  `attach_mnsp_offers!`, `attach_interconnector_flow_limits!`, `attach_interconnector_losses!`) are
  declared `public` rather than exported. So are the constraint violation penalty factors
  (`*_CVP_FACTOR`), the NEMDE input series names (`NEM_*_SERIES`, `*_series_name`), and the
  scalar derivation kernels. Qualify them, e.g. `AustralianElectricityMarkets.ENERGY_UIGF_CVP_FACTOR`.

### Added

- **IASR workbook readers** (`AustralianElectricityMarketsData`): `read_iasr_transfer_capability`, `read_iasr_loss_equations`, `read_iasr_flow_paths` and `read_iasr_reference_nodes` read the flow path transfer capability, the existing flow path loss equations (parsed to linear and quadratic coefficients), the flow path definitions and the sub-regional reference nodes from the 2026 ISP Inputs and Assumptions workbook, locating each table by its title and header cells. The ISP sub-regional validation script compares line limits, resistances and the reference-node bus labels against them.
- **`populate_iasr`** (`AustralianElectricityMarketsData`): stores the four IASR tables (`transfer_capability`, `loss_equations`, `flow_paths`, `reference_nodes`) and the map from PLEXOS line names to IASR flow paths (`line_flow_paths`, `iasr_line_flow_paths`) as the schema `iasr` of the ISP cache, with the workbook name, SHA-256 and load time in `cache_meta.iasr_source`. It writes in one transaction and is idempotent unless `force_new = true`; `build_isp_cache(...; force_new = true)` drops the schema. `AustralianElectricityMarketsCache` gains the name `ISP_IASR_SCHEMA`.
- **`ISPSubregionalConfiguration` takes line limits and losses from the IASR**: the keywords `line_limits` (`:iasr` or `:thermal`), `condition` (`:peak_demand`, `:summer_typical`, `:winter_reference`) and `losses` (`:iasr` or `:reduced`) choose them. By default an AC line is rated at the larger of the IASR forward and reverse limits of one static condition (both directional limits are kept in the line's `ext`), its resistance is the quadratic coefficient of the IASR loss equation times the system base power, and a DC link's active power limits are the IASR forward and reverse limits. A line with no IASR value (Marinus) keeps the thermal rating and reduced resistance, with a warning. The IASR tables must be loaded with `populate_iasr`; `line_limits = :thermal, losses = :reduced` reproduces the former behaviour.
- **ISP lines sharing a node pair, and DC link attachment**: `ISPSubregionalConfiguration` gains `line_cutsets` (default `data/grid/isp_line_cutsets.csv`, `isp_line,substation_id,note`). Where several ISP lines join the same two nodes (NNSW-SQ: NSW1-QLD1 and the Terranora line N-Q-MNSP1) each crossing nodal branch goes to the line whose cut-set holds one of its end substations, instead of every line sharing every branch; an unmatched branch goes to the only AC line without a cut-set entry, else the only AC line, else stays on the first AC line with a warning. A nodal DC link joins the ISP line named like its interconnector (Basslink to T-V-MNSP1, Murraylink to V-S-MNSP1), not the first parallel line by name; a DC link with both ends in one ISP node (Directlink) is internal and not built. An ISP line with neither a crossing branch nor a DC link (Marinus) is not built, with a warning, instead of becoming an `x = 0.1` stub. An ISP line named like a NEMWEB MNSP interconnector (`ICTYPE` `MNSP` or a link in `MNSP_INTERCONNECTOR`: N-Q-MNSP1, V-S-MNSP1, T-V-MNSP1) is built as a controllable `TwoTerminalGenericHVDCLine` from the ISP line's node to its other node, with its IASR limits, whether or not a nodal DC link joins it; the AC branches its cut-set claims are absorbed by it (counted as `n_absorbed`) and a branch that matches no cut-set never goes to an MNSP line.
- **`populate_grid`/`build_grid_cache`/`grid_cache`** (`AustralianElectricityMarketsData`): download OpenStreetMap power infrastructure per NEM state from Overpass, Geoscience Australia's National Electricity Infrastructure layers, OpenElectricity facilities (from its API with `oe_api_key`, with plant boundaries, else a published snapshot) and ABS postcode areas, and build a nodal transmission network in a standalone `~/.nemdb_cache/GRID/<snapshot>/grid.duckdb`: substations, buses per voltage, lines with per-circuit impedances and thermal ratings, inferred transformers, HVDC links, a build report and load participation weights. `grid_cache_path` and `grid_snapshots` (`AustralianElectricityMarketsCache`) locate it. The database derives from OpenStreetMap and is ODbL.
  A node shared by OpenStreetMap ways is a junction only where one of them ends (shared towers and crossings are not); parallel ways between the same nodes merge with their circuits summed; a way end within 50 m of another way of its voltage joins it; and a degree-two junction between spans of different circuit counts keeps the longer side's count. A vertex inside a way joins only a substation that operates at the way's voltage (by its `voltage` tag, or a way of that voltage ending there), so lines passing over lower-voltage substations are no longer cut. A multi-circuit way passing a substation of its voltage takes one circuit into it and bypasses it with the others (`substations_bypassed`). A line that passes within 150 m of the polygon of a substation tagged with its voltage (or of an untagged switching station, switchyard, terminal station, STS or TS, for lines of 110 kV or more), with no vertex in it and no line of that voltage already there, is cut at the substation, and a way end within 100 m of such a polygon joins it (`substations_passed_through`, `pass_through_vertices`).
  Geoscience Australia lines named after an HVDC link, or ending within 1 km of a converter station (GA tags Murraylink as a 220 kV AC line), are left out of the conflation, as are GA lines ending at an OpenStreetMap substation whose voltage tag excludes the line's voltage; GA's underground lines become cables. A DC link end at a converter station that no AC line reaches moves to the nearest AC substation within 2 km (`dc_ends_attached`). `scripts/ga_geodatabase.py` writes GA's file geodatabase as the build's GA layers when GA's map service is unreachable. Per-circuit currents from 110 to 500 kV are AEMO's median normal rating per circuit. The build report adds `way_ends_joined`, `parallel_segments_merged` and `circuit_gaps_bridged`.
- **Load participation by population**: `LOAD_PARTICIPATION` spreads each region's demand by 2021 Census persons per postcode (downloaded from the ABS data API into the grid snapshot as `postcode_population.csv`, column `POSTCODE_AREA.population`) at the nearest substation that serves load, after the transmission-connected industrial loads of `_MAJOR_INDUSTRIAL_LOADS` take their share of `_REGION_MEAN_DEMAND_MW` (methods `population` and `industrial`); transformer capacity remains the fallback without census data. `populate_grid`'s `fetch` takes a `population` downloader. A postcode's persons sit at the weighted centre of the OpenStreetMap city, town, suburb, village and hamlet nodes inside it (`osm_places.json` in the snapshot, `_PLACE_RANK_WEIGHTS`, `fetch` key `places`), else at its centroid.
- **More direct-connect loads**: `_MAJOR_INDUSTRIAL_LOADS` adds Powerlink's 2025 TAPR forecasts of Queensland's coal seam gas compression, industrial, mining and rail supply loads at their named substations, 151 MW at Cadia Zone Substation (the rest of Transgrid's 2025 TAPR major industrial total of 1,081 MW after Tomago) and 17.2 MW at Snuggery (ElectraNet's Snuggery Industrial connection point forecast); industrial loads sit on their substation's highest-voltage bus.
- **`unit_bus_map` connection bus**: the result gains `connection_bus_name`, the bus of the unit's connection point (TNI) when its load location, or that of its code's substation prefix, is found in the grid; layer 4 reads loss factors there. A `tni_sites` CSV (default `data/grid/tni_sites.csv`) gives the bus of TNIs that have no load location (Lilyvale, Columboola, Darlington Point).
- **Load sites above 132 kV**: a substation whose OpenStreetMap voltage tag includes 19.1, 22 or 66 kV serves load at its lowest bus even when the grid holds only its transmission voltage (Broken Hill STS at 220/22 kV).
- **Lines sharing towers into a substation**: the grid build separates a junction where two lines join double-circuit towers carrying both into a substation, so each runs on to the substation instead of being tied to the other (build metric `shared_tower_junctions_separated`).
- **Grid circuit corrections**: `_OSM_CIRCUIT_CORRECTIONS` sets the circuit count of OSM ways whose tags predate a rebuild; the Eyre Peninsula Link's three 132 kV sections are double circuits.
- **OSM voltage parsing**: a `voltage` value below 1000 is kV only when it is a nominal network voltage, so `415` (volts) no longer makes a 415 kV bus.
- **Load participation by zone substation demand**: `populate_grid` downloads the 2023-24 AER Category Analysis RIN responses of the networks in `_RIN_DNSPS` (`rin_<key>.xlsx`, `fetch.rin`); `DNSP_SUBSTATION` holds each zone substation's coincident raw adjusted maximum demand from template 5.4, located on an OpenStreetMap substation by code or name. `LOAD_PARTICIPATION` places the located share of each region's reported demand at the load site nearest each zone substation (method `dnsp`) and the rest by population; Queensland and Tasmania stay on population.
- **Units at their connection voltage**: `unit_bus_map` moves a unit placed more than 10% below its AEMO connection point voltage to a bus at that voltage, at its own substation or the nearest within `UNIT_BUS_CP_VOLTAGE_MAX_KM` (method `connection_voltage`); overrides and the TNIs they fix stay.
  The bus at that voltage is the first reached along the lines and transformers within that distance when the path is at most `UNIT_BUS_CP_DETOUR_KM` longer than the straight line to the nearest one (Ararat Wind Farm to its 220 kV terminal station), else that nearest one.
- **Neighbouring TNI names**: a TNI named by the load locations of its code's first three characters keeps those sharing a word with the station name when any do, and takes a substation only within `UNIT_BUS_CP_PREFIX_MAX_KM` of its units (Callide B and C no longer sit at Calliope River); `unit_bus_overrides.csv` places Crookwell 3 Wind Farm.
- **`scripts/grid_validation/layer4_loss_factors.jl`**: compares the replay's marginal loss factors with AEMO's transmission loss factors (`DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR`) by region. It samples every cached month of the financial year the factors apply to, and leaves distribution branches lossless (OpenStreetMap `operator` of a distribution network, else below the region's transmission voltage), since AEMO's transmission factor excludes distribution losses.
- **`scripts/grid_validation/layer5_unit_locations.jl`**: locates each connection point by the unit factors of the NEMDE thermal constraints the grid explains, scoring every bus by the RMS error of its model factors, and classes the placed bus `consistent`, `misplaced` or `ambiguous`. Layer 3 and layer 5 flip the factor of a scheduled `LOAD`, which applies to its consumption; `unit_bus_overrides.csv` places Bannerton Solar Park and Mt Gellibrand Wind Farm at their TNI's 66 kV bus on its evidence. Layer 3 reads more constraint descriptions (a parallel-line trip, trailing qualifiers, `Mt` as `Mount`) and takes the line past a short stub at a tee as the monitored element: 293 of its 444 dispatched constraints resolve, against 268. Layer 5 samples the constraints of every cached month of the year to 2026-06 and counts the versions of one constraint once (385 of 403 connection points consistent, none misplaced, with the switching-state files). Layer 3 falls back to AEMO's circuit of a bracketed number ("(94T)") when the names of its ends fail, and `substation_aliases.csv` gains Uranquinty and Albury 132 kV. Layer 3 reads the outage element of "Out = ..." constraints and removes it with the tripped one (`binding_constraints(...; outages = true)`); layer 5 uses the 2,312 system-normal and outage constraints of the year (1,207 kept): 416 of 435 connection points consistent. `unit_bus_overrides.csv` places Summerfield BESS on Tungkillo 275 kV (it connects at the new Tepko substation, not in OSM). `scripts/grid_validation/fit_reactances.jl` fits reactance multipliers per corridor group with held-out constraint families; the gain is small (held-out mean R² 0.926 to 0.930) and the multipliers are not applied. The AEMO equipment conflation recovers the substation of transformer units AEMO files under `N/A` from their description (build report `aemo_transformers_recovered`); South Morang 330/220 kV takes AEMO's three units, and layer 5 has 423 of 437 connection points consistent. Layer 3 resolves sections of the Ravine, Maragle and Uungala cut-ins to the original grid line, spells out station codes, and removes every circuit an outage names; layer 5 keeps 1,359 constraints.
- **`scripts/grid_validation/isp_subregional.jl`**: validates `ISPSubregionalConfiguration` against the 2026 ISP PLEXOS cache: the structure of the line reduction, line ratings against `Max Flow` and `Min Flow`, node demand shares against `Load`, node capacities against ISP generators and batteries, loss coefficients beside the reduced resistances, and the node labelling of held-out seed units. It resolves PLEXOS properties with the precedence of the Portfolio package.
- **Grid conflation with AEMO's equipment list** (`AustralianElectricityMarketsData`): `build_grid_cache` and `populate_grid` take `conflate_aemo = true` and `holdout = false`. After `_build_network!`, `_conflate_aemo_equipment!` matches AEMO's `NETWORK_*` substations, line circuits and normal ratings (CSVs `NETWORK_<TABLE>_YYYYMM.csv` in the snapshot's `raw/`, downloaded by `download_aemo_network` or `fetch.aemo_network`) to grid corridors and sets `circuits` and `rating_mva` on the lines of a matched corridor, rescaling `r_pu`, `x_pu` and `b_pu`. `NETWORK_LINE` gains `circuits_source` and `rating_source`; transformers take AEMO's unit counts and ratings (see below); the counts go to `NETWORK_BUILD_REPORT` (`aemo_*`). `holdout` leaves a deterministic 20% of corridors unconflated to measure the OSM and GA values. The reviewed `data/grid/substation_aliases.csv` pairs AEMO substations the name matcher misses, and `data/grid/line_overrides.csv` adds AEMO circuits that OSM and GA lack. `match_aemo_substations`, `aemo_corridors`, `read_aemo_network` and `aemo_holdout` are public.
- **EnergyConnect, interconnector factors and circuit counts in the grid validation** (`scripts/grid_validation/`, `AustralianElectricityMarketsData`): layer 3 scores the interconnector factors of `SPDINTERCONNECTORCONSTRAINT` (V-SA, VIC1-NSW1, NSW1-QLD1 and the three MNSPs) against the grid's sensitivities over up to 800 dispatched constraints, per interconnector and for the grid as built, stage 1 of Project EnergyConnect only (`pec_variants`), and stage 1 with its phase shifting transformer holding a fixed flow; layer 2 reports the modelled South Australia to New South Wales flow E. `Variant` takes `open_lines`, `controlled` and `controlled_mw`. `read_aemo_network` no longer counts AEMO's `REACTOR` line between South East and Tailem Bend as a circuit, and `line_overrides.csv` gains an `action` column (`add`, the default, or `set` a circuit count; `NETWORK_BUILD_REPORT` gains `aemo_override_lines_set`) that sets Robertstown to Tungkillo and Tailem Bend to Tungkillo to two circuits. Rebuild the grid cache to pick the circuit counts up.
- **Grid resistance scale** (`AustralianElectricityMarketsData`): `build_grid_cache`, `populate_grid` and `_build_network!` take `resistance_scale`, a factor per resistance class (overhead voltage `"500"` to `"66"`, `"cable"`, `"transformer"`) on the textbook resistances; the default is the public `RESISTANCE_SCALE` (330 kV 1.2, 275 kV 0.63, 220 kV 1, 132 kV 0.92, 110 kV 0.5, others 1 including transformers), fitted on the odd months of 2025-07 to 2026-06 against AEMO's marginal loss factors and held out on the even months and checked leave-one-region-out against a uniform 0.90 temperature basis. Pass `Dict{String, Float64}()` for the textbook values. `GRID_METADATA` stores the scale; layer 4 gains the loss share by class, the train and holdout fit and the leave-one-region-out table.
- **Grid transformers by voltage pair** (`AustralianElectricityMarketsData`): inferred transformers take their leakage reactance on the unit's rating, X/R and typical unit rating from a table by voltage pair (500/330 to 110/33 kV, nearest pair otherwise), with the autotransformer reduction `1 - V_LV/V_HV` clamped to [0.20, 0.65] at ratio below 3 and both sides at 220 kV or more, and the units in parallel counted from the connected capacity. The values are typical, not equipment data. `read_aemo_network` also returns `transformers`, AEMO's `TRANS` units by substation and voltage pair; `_conflate_aemo_equipment!` matches them to grid transformers and takes AEMO's unit count and summed normal rating (`source`, `rating_source` of `AEMO`; the holdout option applies; build metrics `aemo_transformers_matched`, `_rated`, `_ambiguous`, `_held_out`). `NETWORK_TRANSFORMER` gains `units` and `rating_source`. The transformer and 220 kV resistance factors are no longer fitted (1; Victoria and Tasmania disagree on 220 kV) and the 132 kV factor is refitted (0.92); a cache built before needs a rebuild.
- **Circuits AEMO lists at one end** (`AustralianElectricityMarketsData`): `read_aemo_network` fills the missing end of a parallel circuit named `<STEM>_<n>` from sibling circuits of the same stem and voltage, when they all join one substation pair that contains the known end and the stem is not a voltage prefix (`circuits.end_inferred`). It recovers `PARTUN_2`, `ROBTUN_2`, `TUNTAB_2` and `CULWHY_2` in the 2025-01 tables, so Para to Tungkillo and Cultana to Whyalla Terminal gain a second circuit, and the two `set` rows of `line_overrides.csv` are removed (the `set` action stays). Rebuild the grid cache to pick it up.
- **Circuits AEMO names only in the description** (`AustralianElectricityMarketsData`): `read_aemo_network` fills the missing end of any other one-ended `LINE` of 66 kV and above from the other end named in its description, or from the AusNet codes of its id (`HWTS_SMTS1_500`), when the known end is named too, the other end matches exactly one substation of the region, and the line is not a tee, a transformer between two ids of one site or a second listing of the same line (`circuits.end_source` is `"sibling"`, `"description"` or empty). It recovers 131 circuits in the 2025-01 tables beside the 4 siblings; the conflation matches 511 corridors instead of 417 and changes 94 grid lines. `aemo_corridors` takes `through = true`: a corridor may also pass through matched substations (`via = "through"`), and `_conflate_aemo_equipment!` gives a line whose OSM or GA tag counts more circuits than its corridors the sum of the circuits of all corridors along it, through ones included, capped at the tag, and never lowers a tag by circuits recovered from descriptions alone (a maximum-over-corridors rule was scored against this one on layers 2 to 4 and 1 and dropped). The 132 kV resistance factor is refitted to 0.92. `layer1_static.jl` reports recall with and without through corridors. Rebuild the grid cache to pick it up.
- **Normally open transformers** (`AustralianElectricityMarketsData`): the reviewed `data/grid/transformer_open.csv` removes from `NETWORK_TRANSFORMER` the transformers it lists between two voltages of a substation, applied by `build_grid_cache` after the in-service dates. Hume's 132/66 kV tie is open: its 132 kV side runs to Albury (NSW) and its 66 kV side to Wodonga (Victoria), and AEMO's constraint factors place Hume on a radial 66 kV connection (N>>NIL_060 R² 0.92 closed against 0.998 open). The reviewed `data/grid/bus_split.csv` likewise splits a bus that OSM merges but AEMO lists as two: Gladstone 132 kV (OSM Calliope River Substation) gets its own 275 kV bus, with the 275/132 kV transformers and a copy of the Wurdong line (AEMO's line 867) on it, apart from Gladstone 275 kV and its line 818 (Q>>NIL_CPWU_CLWU R² 0.85 to 0.98). The reviewed `data/grid/line_open.csv` likewise removes the grid lines between two substations at a voltage that run normally open: Guthega runs radial to Murray, with its 132 kV side to Munyang open (N>>NIL_1 R2 0.97 closed against 0.995 open).
- **In-service dates of grid lines** (`AustralianElectricityMarketsData`, `AustralianElectricityMarkets`): the reviewed `data/grid/line_in_service.csv` is written by `build_grid_cache` to the new `NETWORK_LINE.in_service_from` column (NULL for a line always in service), and `nem_system` for `NodalNetworkConfiguration` and `ISPSubregionalConfiguration` leaves out lines dated after `Date(first(date_range))`, with the buses they strand in the nodal case. The file dates the three EnergyConnect stage 2 lines at the placeholder 2026-07-01 (Transgrid, 10 June 2026: energising; AEMO's market date not found). The grid validation scripts use the rule in place of their stage 2 line list (`Variant.in_service_at`).
- **Layer 1 corridor check**: a corridor path may also pass through at most three grid substations that match no AEMO name, and the report separates held-out from conflated corridors and counts substation coverage with and without tees and power-station nodes.
- **`scripts/populate_grid.jl`**: builds the grid cache, reading `OPENELECTRICITY_API_KEY` from a git-ignored `.env` (template `.env.example`); `--refresh-facilities` refetches only the OpenElectricity facilities into the latest snapshot.
- **`NodalNetworkConfiguration`**: `nem_system(db, NodalNetworkConfiguration(); date_range)` builds a `System` on the nodal grid, with `Line`, `Transformer2W` and `TwoTerminalGenericHVDCLine` branches, units placed by `unit_bus_map` (coordinates, voltage and name similarity, with `data/grid/unit_bus_overrides.csv`) and regional demand spread over load buses.
  Units are placed on the substation of their AEMO connection point (TNI) when its location is known, from the marginal loss factor report (`data/grid/mlf_connection_points_2024_25.csv`, `unit_bus_map` keyword `connection_points` and field of both network configurations); an override also fixes its TNI's bus.
  A DUID that OpenElectricity codes differently takes its facility from `data/grid/duid_facility_crosswalk.csv` (`unit_bus_map` keyword `crosswalk`), else the facility coded as its MMS `STATIONID`; buses at line tees score lower than named substations. A unit whose OpenElectricity facility has an OpenStreetMap plant boundary takes candidates near that boundary (`FACILITY_BUS`), which reaches the switchyard of large wind and solar farms. A unit without coordinates is located by its MMS `STATION` postcode: the grid cache joins the ABS postcode areas of the NEM states (`POSTCODE_AREA`, `POSTCODE_BUS`) to the buses within 15 km, and a candidate in the area must share its station's name. Readers `read_grid_buses`, `read_grid_lines`, `read_grid_transformers`, `read_grid_dclinks`, `read_grid_substations`, `read_load_participation` and `read_grid_facilities` expose the cache.
- **`ISPSubregionalConfiguration`**: builds one bus per ISP node and one line per ISP flow path from the nodal grid; buses are assigned to ISP nodes from unit seeds and electrical distance, and each flow path takes the parallel reactance of the nodal branches crossing it. Readers `read_isp_lines` and `read_isp_unit_nodes` read the ISP cache topology.
- **`template_nodal_dispatch`** (`AustralianElectricityMarketsSimulations`): an economic dispatch template for nodal systems, with `PTDFPowerModel` or `DCPPowerModel`, static branch flow limits and lossless HVDC links. It is not the NEMDE replica, and hydro and storage are not yet modelled in it.
- **`build_isp_cache`/`resolve_properties`**: New parsing layer for AEMO's ISP PLEXOS model (`AustralianElectricityMarketsData/src/isp2026/`). The model's XML export is a flat relational dump of 27 uniformly-shaped `t_*` tables, so one table-agnostic reader turns it into a `DataFrame` per table; those load into DuckDB under one schema per ISP scenario, since PLEXOS `object_id`s are per-file and sharing a table set would let a missing `scenario` predicate silently cross-join scenarios. `resolve_properties` implements PLEXOS property precedence: date scoping (latest `date_from` wins among overlapping open-ended records), band selection, timeslice matching against the horizon month (honouring each Timeslice's `Include` flag), and fallback to the property default.
- **`populate_isp`/`build_isp_cache`/`isp_cache`**: The 2026 ISP model is stored in a standalone `~/.nemdb_cache/ISP/2026/isp.duckdb`, one schema per scenario holding all 27 PLEXOS tables, with a `cache_meta` record of each table's source XML, SHA-256, columns and record count. Record counts taken from the XML are compared with the parsed and the stored counts, and stored column sets must match. The database is built beside the target and renamed over it only after validation, so a failed build leaves the previous database in place. `isp_cache` opens read-only by default. `populate_isp` obtains the release archives from a local folder or the cache, matching them by SHA-256 so a browser's suggested filename does not matter.
- **Complete ISP cache extraction**: Added a standalone extractor for every PLEXOS XML table and CSV trace, with persistent DuckDB storage, source provenance, trace-file mappings and source-count validation. Documented the extracted September 2026 release in `docs/analysis/isp2026-cache.md`.
- **ISP 2026 data inventory**: Documented all 27 XML tables, populated object classes and relationships, and external trace files in the local three-scenario model package, with a machine-readable catalogue in `docs/analysis/`.
- **ISP trace cache**: `build_isp_cache` loads the trace CSVs into `traces` tables keyed by SHA-256, so files with identical content share one table, and records every file and Data File reference in `cache_meta`. Each scenario gains a `trace_bindings` view joining property records to their trace table, and the build fails when a reference does not resolve or resolves ambiguously. The cache layout version is 2; a database built before traces were loaded is rejected and must be rebuilt with force_new = true.
- **`AustralianElectricityMarketsPortfolio`**: new package for the 2026 ISP PLEXOS portfolio, pinned to `PowerSystemsInvestmentsPortfolios` revision `c1150d6eadaa3d28f36575e7232d8d77dc722cca`, with its own test project and CI workflow. It resolves in its own environment rather than the root workspace, because PSIP requires HTTP 1.x while the workspace resolves 2.7.1; its PowerSystems and InfrastructureSystems pins are the same revisions the workspace uses.
- `isp_cache_path` and `isp_scenario_schema` moved to `AustralianElectricityMarketsCache`. `AustralianElectricityMarketsData` still exports both.
- `resolve_properties` moved from `AustralianElectricityMarketsData` to `AustralianElectricityMarketsPortfolio`, where it resolves on `property_id` (`resolve_property` for one property) and throws an `ArgumentError` when a property name is ambiguous within a class unless `collection_id` picks one. `AustralianElectricityMarketsData` no longer exports `resolve_properties`. A property with no declared default and no applicable record now resolves to `missing` instead of `0.0`.

- `NEMDEConfiguration`: `nem_system(db, NEMDEConfiguration(); date_range)` builds a NEMDE replica
  of the dispatch intervals in `date_range`: unit registrations and loss factors, energy and FCAS
  bids, telemetry and observed state, generic constraints with their CVPs, interconnector loss
  models, MNSP offers, fast-start profiles and the energy tie-break. It writes every derived NEMDE
  input once and records the availability it was derived for.
- NEM domain types, each a PowerSystems supplemental attribute, service or device parameter:
  `NEMUnitData` (`NEMRegistration`, `NEMTelemetry`, `NEMObservedState`, `NEMOfferCost`),
  `FCASService`, `FCASTrapezium`, `GenericConstraint` with `UnitTerm`, `RegionTerm`,
  `InterconnectorTerm` and `FCASRequirement`, `InterconnectorLossModel`, `NEMMNSPLink`,
  `NEMMNSPBid`, `NEMInterconnectorLimits` and `EnergyTieBreak`, with typed accessors.
- Readers for the NEMDE inputs and outcomes: offers, FCAS bids and requirements, invoked
  constraints and their definitions and terms, interconnector loss models and limits, MNSP links
  and offers, unit conditions and UIGF, fixed loadings, and published prices, dispatch and FCAS
  outcomes (`read_prices`, `read_fcas_prices`, `read_fcas_dispatch`, `read_published_interval`).
  Readers of dispatch inputs and outcomes select the pricing or physical run with `intervention`.
- `NEMBuildReport` and `get_build_report` record what a NEMDE build left out: skipped and
  unavailable constraints, dropped terms, missing intervals and defaulted constraint weights.
- `AustralianElectricityMarketsSimulations`:
  - `NEMDispatchProblem` and `NEMClosedLoopDispatchProblem` for
    `DecisionModel(problem, template, sys)`, with the dispatch interval fixed at five minutes, and
    pre-flight checks in `PSI.validate_template`.
  - The `NEMDispatch` device formulation for generators, loads and batteries: per-band offers,
    MaxAvail and UIGF limits, ramp rates and fixed loadings, each elastic at its CVP.
  - `FCASMarket`: co-optimisation of the ten FCAS markets with trapezium scaling, joint capacity
    and joint ramping rows.
  - `LinearFactorLimit`: elastic generic constraints, including FCAS terms.
  - `NEMInterconnectorLoss` and `NEMInterconnectorLossless` interconnector formulations, with
    piecewise demand-dependent losses, and MNSP link offers.
  - The energy tie-break and NEMDE's two-run fast-start dispatch (`nem_dispatch_sequence`).
  - `template_nemde` and its presets (`template_energy_only`, `template_interconnected`,
    `template_losses`, `template_fcas`, `template_constraints`), and `nemde_optimizer`.
  - Result readers: `read_solved_interval`, `read_solved_prices`, `read_solved_fcas_prices`,
    `read_constraint_violations`, `read_interconnector_loss_gaps`, and `compare_intervals` /
    `comparison_summary` against the published outcome, with the share of values within tolerance
    and the gap to the published `RRP`.
- The `benchmarks/` workspace subproject (`--project=benchmarks`) holds the NEMDE validation and
  benchmarking tooling: `benchmarks/batch_run.jl` runs trading days or sampled intervals on the run
  API, `benchmarks/simulation_statistics.jl` summarises saved runs, `benchmarks/nempy_benchmark.jl`
  reproduces nempy's 1000-interval price benchmark, and `benchmarks/report/` renders the Quarto
  benchmark reports.
- `is_non_scheduled` tests any unit, generator or load, for a non-scheduled registration. A
  non-scheduled generator that offers FCAS is dispatched for FCAS with its energy held at 0 MW, as
  a non-scheduled load is.
- Wholesale demand response units (`DISPATCHTYPE = LOAD`, `DISPATCHSUBTYPE = WDR`) are built as
  generators and dispatched as load reduction on their `GEN` bid (`is_wholesale_demand_response`).
  `DUDETAILSUMMARY` gains the `DISPATCHSUBTYPE` column; repopulate it with `force_new = true`.
- AEMO's fast-start pre-processing resets a unit changing from slow-start to fast-start, or offered
  unavailable, to mode 4 or mode 0 before dispatch (`fast_start_reset_state`). `NEMObservedState`
  gains `previous_target`, and `read_unit_conditions` returns `TOTALCLEARED`.
- A battery's zero AGC regulation enablement limit is applied, as NEMDE does, instead of being read
  as absent (`scale_fcas_trapezium(...; zero_enablement_limits)`).
- `check_fcas_requirement_factors` refuses, before a build, an FCAS requirement constraint whose
  regional FCAS term has a factor other than 1, which NEMDE does not allow and
  `read_solved_fcas_prices` does not weight.
- `OfferBandWidthConstraint` registers the band-width bounds of energy, FCAS and MNSP offers in PSI
  constraint containers, so PSI duals, conflict reports and numerical-bounds checks see them.
- `Base.close(::AEMDB)` closes the DuckDB connection of an `AEMDB` (Cache package).
- Tests for models built with `rebuild_model = true`, wholesale demand response units, and the
  state a closed-loop fast-start run carries between intervals.

### Changed

- The `"segment_order|ub"` and `"segment_order|lb"` rows of `InterconnectorLossConstraint` are indexed
  `("<interconnector>|<s>", t)`, one row per interconnector and segment boundary, so interconnectors
  with different numbers of loss segments leave no unassigned cells. The model is unchanged.
- `read_solved_prices` takes a `resolution` keyword, and it and `read_solved_interval` use the
  resolution recorded on the results instead of a fixed five minutes.
- A closed-loop or other model built with `rebuild_model = true` now fails with an `ArgumentError`
  for the constraint coefficient and bound parameters.
- A rebuild of a NEM dispatch model after changing the `"area_balance_slacks"` setting follows the
  setting; PSI's own balance slacks are no longer left off by an earlier build.
- The per-build scratch of the formulations is a typed struct, and reads of PowerSimulations
  parameter attributes use its accessors where it has them.
- `AustralianElectricityMarketsSimulations` runs on the registered PowerSimulations 0.38.5 release
  instead of a fork, with its compat held at that version, and InfrastructureSystems is taken from
  its upstream repository.
- A NEM dispatch `DecisionModel` defaults `warm_start` to `false` and does not run PowerSimulations'
  numerical-bounds check; `check_numerical_bounds = true` throws an `ArgumentError`. A solve whose
  pricing run fails is a failed solve, and its integer variables are made integer again.
- `PSI.serialize_optimization_model(model, path, format)` of a NEM dispatch model writes JSON with
  its infinite row bounds one-sided or left out.
- A stock PowerSimulations problem type that carries NEM formulations must be built with
  `check_numerical_bounds = false` and solved with `export_optimization_problem = false`.
- Internal cleanup of `src/system`: one dispatch-grid and device-loop helper, and the large builders
  split into smaller steps. NEMDE system output is unchanged.
- `AustralianElectricityMarketsSimulations` is dual-licensed under GNU `AGPL-3.0-or-later`
  (`AustralianElectricityMarketsSimulations/LICENSE`) or a separate commercial license;
  `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`, and
  `AustralianElectricityMarketsData` remain licensed under BSD-3-Clause.

### Fixed

- The ISP OPEX fill of `RegionalNetworkConfiguration` generators overwrote every unit of a
  `(kind, isp_technology)` group with the group median instead of filling only the missing
  values, flattening the variable, fixed and thermal cost parameters. Present values are now kept
  and missing ones are filled by prime-mover median, then group median, then kind median.
- Registration tables (`DUDETAILSUMMARY`, `DUDETAIL`, `GENUNITS`, `DUALLOC`, `STATION`,
  `STATIONOPERATINGSTATUS`, `INTERCONNECTOR`, and `INTERCONNECTORCONSTRAINT` in `read_interconnectors`)
  are read from the archive of the `date_range` instead of the newest cached archive, so a build of
  a past period no longer depends on archives published after it. A reader throws an `ArgumentError`
  naming the `populate` call when no archive of the range is cached.
- `read_constraint_terms` and `read_uigf` read `DUDETAILSUMMARY` from every cached archive, so a
  registration row that a later archive closed could still map a connection point to a unit.
  `read_constraint_terms` now uses the registration predicate of `read_units`.

### Documentation

- The documentation follows the Explanation, Tutorials, How-to and Reference layout. It adds an
  introduction to the NEM, NEMDE formulation chapters (energy, FCAS, interconnectors, fast start,
  pricing), toy-market tutorials in JuMP, PowerSimulations.jl and AEM/AEMSim, and how-to pages for
  each NEMDE template preset.
- Literate pages are pre-rendered into `docs/frozen/`, so the docs build runs no Literate code.
- Exported names are documented and checked in the docs build.
- Added AEMO data attribution and BSD-3-Clause software vs. bundled data license-scope notices in
  `README.md`, `docs/src/index.md`, and `AustralianElectricityMarkets/data/isp2025/README.md`, and
  removed unused `docs/data/` Git LFS snapshots.

## [0.1.3] - 2026-03-09

### Added

- **Literate.jl Documentation**: Switched all documentation examples from hand-written Markdown to [Literate.jl](https://fredrikekre.github.io/Literate.jl/v2/), enabling executable, tested documentation notebooks (#61).

### Changed

- **nemdb v0.4.0**: Bumped the `nemdb` Python dependency to v0.4.0, updating API call signatures in `AustralianElectricityMarketsData.jl` and `configurations.jl` accordingly (#60).
- **Build System**: Streamlined the documentation CI workflow and added Git LFS tracking for test Parquet fixtures (#59).
- **CI Rollback**: Restored stable CI/CD configuration for Documentation and TagBot workflows (#56).

### Fixed

- Removed stale fetch test helper calls in `test/fetch_data.jl` (#57).

## [0.1.2] - 2026-01-31

### Added

- **Storage Model Support**: Introduced full support for battery storage components (`EnergyReservoirStorage`).
- **Bi-directional Bidding**: Added automated handling of both generation ("GEN") and load ("LOAD") market bids for storage units.
- **New Documentation**: Added a comprehensive "Clearing with Batteries" example (`docs/src/examples/clearing-with-batteries.md`).
- **Decremental Cost Curves**: Added support for concave decremental variable cost curves derived from load bids.

### Changed

- **Parser Refactoring**: Significant overhaul of `set_market_bids!` in `src/parser.jl` to handle storage components separately from standard generators.
- **Bid Extraction Logic**: Improved `PiecewiseStepData` extraction to correctly handle the directionality of bids.
- **Documentation Updates**: Updated multiple existing examples (`economic_dispatch.md`, `market_bids.md`, `interchanges.md`) to reflect the new storage model capabilities.

### Fixed

- **Storage Capacity Scaling**: Fixed an issue where storage capacity was not correctly scaled by `base_power` during component addition in `region_model.jl`.

## [0.1.1] - 2026-01-27

### Added

- New project roadmap documentation (`docs/src/roadmap.md`).

### Changed

- **CI/CD Overhaul**: Streamlined GitHub Actions workflows, merging test and CI scripts into a unified `Test.yml`.
- **Quality Control**: Add hooks to `pre-commit` for automated linting and formatting.
- **Documentation**: Cleanup of examples, fixing typos, and improving cross-linking.
- **Project Structure**: Removed deprecated `geoutils.jl` and simplified `Project.toml` dependencies.

### Fixed

- Link duplication and typos in documentation examples (#44).

## [0.1.0] - 2026-01-26

### Added

- **Mock Testing Framework**: Introduced `test/mock_data.jl` for generating Hive-partitioned Parquet datasets, enabling offline and fast testing.
- **Comprehensive Testing**: Added extensive unit tests for `RegionModel`, `DataReader`, and time-series setters.
- **New Examples**: Added "Gathering Data" example documentation.
- **Cloud Support**: Enhanced database reader and parsers for better compatibility with cloud storage (S3/GCS) and Hive-partitioned layouts.

### Changed

- **Licensing**: Formalized the project under the BSD 3-Clause license.
- **Interconnector Logic**: Refactored `region_model.jl` to correctly handle interconnector constraints and directionality.

### Fixed

- Bug in interface definitions and interchange examples (#42).
- Date range ceiling and boundary issues in data parsers (#38).
- Various minor fixes in `parser.jl` for 5-minute vs 30-minute resolution handling.

---

[Unreleased]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.3...HEAD
[0.1.3]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/releases/tag/v0.1.0
