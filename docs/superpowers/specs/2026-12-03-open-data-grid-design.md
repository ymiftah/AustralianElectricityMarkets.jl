# Open-data grid: design contract

Status: in implementation on branch `feat/open-data-grid`. Plan rationale is in
`docs/adr/0119-open-data-nodal-network.md`.

The grid cache turns OpenStreetMap (`power=*`, ODbL, mapped in part by the MapYourGrid
campaign) and Geoscience Australia's National Electricity Infrastructure layers (CC BY 4.0)
into a nodal transmission network. AEM builds PowerSystems `System`s from it through
dedicated `NetworkConfiguration`s.

DuckDB.jl bundles a development DuckDB build without the `spatial` extension, so every
geometry operation is plain Julia (`AustralianElectricityMarketsData/src/grid/geometry.jl`) and
geometries are stored as `DOUBLE[]` longitude/latitude arrays.

## Packages and files

| Package | File | Owns |
| --- | --- | --- |
| Cache | `src/grid_cache.jl` | `grid_cache_path(config; snapshot)`, `grid_snapshots(config)`, `GRID_TABLES` |
| Data | `src/grid/download.jl` | Overpass, GA ArcGIS REST and OpenElectricity facility downloads into `<hive>/GRID/<snapshot>/raw/` |
| Data | `src/grid/osm.jl` | Overpass JSON to `OSM_LINE`, `OSM_SUBSTATION`, `OSM_PLANT` |
| Data | `src/grid/ga.jl` | GA GeoJSON to `GA_LINE`, `GA_SUBSTATION`, `GA_POWERSTATION` |
| Data | `src/grid/geometry.jl` | haversine, local projection, point-segment distance, point-in-polygon, grid spatial index |
| Data | `src/grid/topology.jl` | raw tables to `NETWORK_SUBSTATION`, `NETWORK_BUS`, `NETWORK_LINE`, `NETWORK_TRANSFORMER`, `NETWORK_DCLINK`, `NETWORK_BUILD_REPORT` |
| Data | `src/grid/parameters.jl` | per-circuit line parameters, transformer and DC defaults, per-unit conversion |
| Data | `src/grid/participation.jl` | `LOAD_PARTICIPATION` |
| Data | `src/grid/cache.jl` | `populate_grid(config; ...)`, `build_grid_cache(config, raw_dir; ...)`, `grid_cache(config)` |
| AEM | `src/readers/grid.jl` | `read_grid_buses`, `read_grid_lines`, `read_grid_transformers`, `read_grid_dclinks`, `read_load_participation`, `read_grid_facilities` |
| AEM | `src/system/nodal.jl`, `src/system/unit_bus_map.jl` | `nem_system(db, ::NodalNetworkConfiguration; date_range)`, `unit_bus_map` |
| AEM | `src/system/isp_subregional.jl` | `nem_system(db, ::ISPSubregionalConfiguration; date_range)` |

AEM never depends on Data: it opens the `grid.duckdb` file through `grid_cache_path` (Cache).

## Cache layout

`<hive_location>/GRID/<snapshot>/grid.duckdb`, where `<snapshot>` is the `yyyy-mm-dd` date of
the OSM data (`osm3s.timestamp_osm_base` of the Overpass answer). Raw downloads are kept in
`<hive_location>/GRID/<snapshot>/raw/` (`osm_<STATE>.json`, `ga_<layer>.geojson`,
`facilities_nem.parquet`). `grid_snapshots(config)` lists the snapshot dates present, sorted;
`grid_cache_path(config)` without `snapshot` resolves the latest one.

## Raw tables (written by `osm.jl`, `ga.jl`, `download.jl`)

All coordinates are WGS84 longitude/latitude degrees. `state` is one of `QLD`, `NSW`, `ACT`,
`VIC`, `SA`, `TAS`: OSM features are queried per state area (`ISO3166-2=AU-<STATE>`), which also
scopes the build to NEM states; a feature returned by two states keeps the first.

`OSM_LINE`: one row per `power=line|cable` way.

| column | type | note |
| --- | --- | --- |
| osm_id | BIGINT | way id |
| power | VARCHAR | `line` or `cable` |
| name, ref, operator | VARCHAR | tags, NULL if absent |
| voltage, circuits, cables, frequency | VARCHAR | raw tag text, e.g. `275000;132000` |
| location | VARCHAR | e.g. `underground` |
| node_ids | BIGINT[] | way node ids, in order |
| lons, lats | DOUBLE[] | vertex coordinates, same length as `node_ids` |
| state | VARCHAR | |

`OSM_SUBSTATION`: one row per `power=substation` node, closed way or multipolygon relation.

| column | type | note |
| --- | --- | --- |
| feature_id | VARCHAR | `n<id>`, `w<id>` or `r<id>` |
| name, ref, operator, voltage, substation | VARCHAR | tags (`substation` is the tag value, e.g. `transmission`, `converter`) |
| lon, lat | DOUBLE | node position or ring centroid |
| ring_lons, ring_lats | DOUBLE[] | outer ring for ways/relations (first outer ring), empty for nodes |
| state | VARCHAR | |

`OSM_PLANT`: `power=plant` features, same shape as `OSM_SUBSTATION` plus `source VARCHAR`
(`plant:source`) and `output_mw DOUBLE` (parsed `plant:output:electricity`).

`GA_LINE`: one row per part of a GA transmission line feature: `ga_guid VARCHAR, part INTEGER,
name VARCHAR, capacitykv DOUBLE, operationalstatus VARCHAR, state VARCHAR, class VARCHAR,
lons DOUBLE[], lats DOUBLE[]`.

`GA_SUBSTATION`: `ga_guid, name, voltagekv DOUBLE, operationalstatus, state, class, lon, lat`.

`GA_POWERSTATION`: `ga_guid, name, generationtype, primaryfueltype, generationmw DOUBLE,
operationalstatus, state, lon, lat`.

`OE_FACILITY`: OpenElectricity units with coordinates: `facility_code VARCHAR, unit_code
VARCHAR` (the DUID), `facility_name VARCHAR, fueltech VARCHAR, status VARCHAR, capacity_mw
DOUBLE, lon DOUBLE, lat DOUBLE`.

`GRID_METADATA`: `key VARCHAR, value VARCHAR` with at least `layout_version`, `osm_snapshot`
(ISO timestamp), `ga_fetched`, `min_voltage_kv`, `built_at`.

## Network tables (written by `topology.jl`, `parameters.jl`, `participation.jl`)

Per-unit values use a 100 MVA system base and the line's own nominal voltage.

`NETWORK_SUBSTATION`: `substation_id VARCHAR` (OSM feature id, `J<osm node id>` for a junction,
`G<ga_guid>` for a GA-only endpoint), `name VARCHAR, osm_feature_id VARCHAR, ga_guid VARCHAR,
lon, lat DOUBLE, state VARCHAR, region VARCHAR, kind VARCHAR` (`substation`, `junction`,
`converter`).

`NETWORK_BUS`: `bus_id INTEGER` (1-based, dense), `bus_name VARCHAR` (unique,
`<substation_id>_<kv>kV`, kv printed without decimals when integral), `substation_id VARCHAR,
voltage_kv DOUBLE, lon, lat DOUBLE, state VARCHAR, region VARCHAR` (`QLD1`, `NSW1`, `VIC1`,
`SA1`, `TAS1`; ACT is `NSW1`), `synchronous_area VARCHAR` (`MAINLAND` or `TASMANIA`).

`NETWORK_LINE`: `line_id VARCHAR` (unique), `name VARCHAR, from_bus INTEGER, to_bus INTEGER,
voltage_kv DOUBLE, length_km DOUBLE, circuits INTEGER, is_cable BOOLEAN, r_pu, x_pu, b_pu
DOUBLE` (whole branch, all circuits in parallel), `rating_mva DOUBLE` (thermal, all circuits,
no security factor), `source VARCHAR` (`OSM` or `GA`), `osm_ids BIGINT[], ga_guid VARCHAR,
voltage_source VARCHAR` (`OSM` or `GA`).

`NETWORK_TRANSFORMER`: `transformer_id VARCHAR, from_bus INTEGER` (higher voltage), `to_bus
INTEGER, primary_kv, secondary_kv, r_pu, x_pu, rating_mva DOUBLE, source VARCHAR` (`INFERRED`).

`NETWORK_DCLINK`: `dclink_id VARCHAR, name VARCHAR, from_bus INTEGER, to_bus INTEGER,
voltage_kv, length_km DOUBLE, interconnector_id VARCHAR` (`T-V-MNSP1` Basslink, `V-S-MNSP1`
Murraylink, `N-Q-MNSP1` Directlink, NULL if unknown), `rating_mw DOUBLE` (placeholder; AEM
replaces it with the NEMWEB interconnector limit), `osm_ids BIGINT[]`.

`NETWORK_BUILD_REPORT`: `metric VARCHAR, value DOUBLE, note VARCHAR`. Metrics include
`osm_lines_read`, `lines_without_voltage`, `voltage_filled_from_ga`, `ga_lines_added`,
`dangling_ends_snapped`, `dangling_ends_unresolved`, `components_dropped`, `buses_dropped`,
`buses`, `lines`, `transformers`, `dclinks`, `circuit_km_<kv>`.

`LOAD_PARTICIPATION`: `bus_id INTEGER, region VARCHAR, weight DOUBLE, method VARCHAR`; weights
sum to 1 per region.

## Topology rules (topology.jl)

1. Voltage tags split on `;` into one line per voltage. When `circuits` (or `cables`) has as
   many `;` values as `voltage`, they pair up; otherwise the total is shared equally, at least
   one each. `circuits = coalesce(circuits, cables ÷ 3, 1)`. `frequency = 0`, `line=dc` or a
   known DC link name makes the line DC.
2. Lines below `min_voltage_kv` (default 66) are dropped. A line without a voltage takes the
   voltage of the GA line that covers at least 60% of its length within 200 m; otherwise it is
   dropped and counted.
3. A vertex inside a substation ring buffered by 50 m, or within 100 m of a point substation,
   belongs to that substation. A way node id shared by two or more lines, or a line end not in
   a substation, is a junction.
4. Lines split at every substation or junction vertex; segments entirely inside one
   substation are removed. Junctions of degree 2 between segments of the same voltage are
   contracted (lengths add, `osm_ids` merge).
5. A dangling end (degree-1 junction) snaps to the nearest substation within 500 m, else stays
   and is counted as unresolved.
6. One bus per (substation, voltage). At a substation with several voltages, one inferred
   transformer joins each consecutive pair.
7. GA lines of at least 220 kV covered by OSM lines over less than 40% of their length within
   200 m are added with `source = "GA"`; their ends snap to the nearest substation within
   1 km, else the line is dropped and counted. An unnamed OSM substation takes the name of the
   nearest GA substation within 1 km.
8. Connected components are computed over lines, transformers and DC links. The component
   with the largest bus count is kept (Tasmania joins it through Basslink); others are
   dropped and counted. `synchronous_area` is `TASMANIA` for `state = TAS`, else `MAINLAND`.
9. Lengths are geodesic (haversine on vertices). Distances below 5 km use a local
   equirectangular projection around the query point. No global planar CRS is used.

## Parameters (parameters.jl)

Per circuit, overhead, by the nearest voltage in the table:

| kV | r Ω/km | x Ω/km | c nF/km | I_max kA |
| --- | --- | --- | --- | --- |
| 500 | 0.020 | 0.280 | 12.0 | 3.000 |
| 330 | 0.030 | 0.320 | 11.0 | 2.000 |
| 275 | 0.040 | 0.330 | 11.0 | 1.500 |
| 220 | 0.059 | 0.285 | 10.0 | 0.960 |
| 132 | 0.100 | 0.400 | 9.0 | 0.600 |
| 110 | 0.157 | 0.400 | 8.8 | 0.535 |
| 66 | 0.180 | 0.440 | 8.0 | 0.400 |

Underground cable (any voltage): r 0.030, x 0.120 Ω/km, c 250 nF/km, I_max 0.800 kA. These are
textbook placeholders (220 and 110 kV rows are pandapower standard types).

A branch of `n` circuits and length `L`: `r = r_km L / n`, `x = x_km L / n`,
`b = 2π·50·c_km·1e-9·L·n` (siemens), converted with `Z_base = V²/100`;
`rating_mva = n·√3·V·I_max`. Inferred transformers: `rating_mva` is the largest rating of the
lines at the lower-voltage bus, at least 100 MVA; `x` is 0.12 on its own rating
(`x_pu = 0.12·100/rating_mva`), `r_pu = x_pu/40`.

## Load participation (participation.jl)

Placeholder method `transformer_capacity`: a bus gets weight proportional to the summed rating
of inferred transformers stepping down into it, for buses at most 132 kV; when a region has no
such bus, every bus of the region at its lowest voltage shares equally (`method = "equal"`).
Weights are normalised per region. A connection-point forecast method replaces it later.

## AEM configurations

`NodalNetworkConfiguration(; snapshot = nothing, security_factor = 0.7,
overrides = <pkgdir>/data/grid/unit_bus_overrides.csv)`: one `Area` per region; `ACBus` per
`NETWORK_BUS` (`base_voltage = voltage_kv`, REF bus per synchronous area: the highest-voltage
bus at the substation named `Sydney West` on the mainland and `George Town` in Tasmania, else
the highest-voltage bus with the most branches); `Line` per `NETWORK_LINE` with
`rating = security_factor · rating_mva / 100`; `Transformer2W` per `NETWORK_TRANSFORMER`;
`TwoTerminalGenericHVDCLine` per `NETWORK_DCLINK` with limits from `read_interconnectors`
(`MAXMWIN`/`MAXMWOUT` of its `interconnector_id`); no `AreaInterchange`. Generators, batteries
and scheduled loads are the regional builders' rows placed on `unit_bus_map` buses. One
`PowerLoad` per `LOAD_PARTICIPATION` bus carries regional demand times its weight.

`unit_bus_map`: for each DUID, candidate buses within 15 km of its OpenElectricity coordinates
in its region, scored on distance, voltage match with `VOLTLEVEL` and the name similarity of
the station and substation names; the best candidate wins when it clears the acceptance score.
`data/grid/unit_bus_overrides.csv` (`DUID,bus_name,note`) takes precedence. Unmatched units go
to the region's REF-area highest-voltage bus and are reported in a `@warn` with their count.

`ISPSubregionalConfiguration(; snapshot = nothing, scenario = :step_change)`: one `ACBus` per
ISP Node, one `Line` per ISP Line with the reactance equivalent of the nodal branches that cross
between the two nodes (`x_eq = 1 / Σ 1/x`), units placed through `unit_bus_map` and
`ISP_NODE_BUS_MAP`. Flow limits stay with Portfolio (`resolve_properties`).
