# 0119 A nodal network from OpenStreetMap and Geoscience Australia data

## Status

Accepted. Adds network configurations next to the regional and NEMDE ones; does not change
[0022](0022-interconnector-loss-formulation.md), which keeps the NEMDE replica regional.

## What

- The regional system has two buses per region with placeholder lines. Nodal pricing,
  congestion studies and the ISP subregional expansion model need a physical network: buses
  at substations with their voltages, lines with impedances and ratings, transformers, HVDC
  links, units on their connection bus and demand spread over load buses.
- No public NEM network model with impedances exists. AEMO's PSS/E model is confidential. The
  open sources are:
  - OpenStreetMap `power=*` data (ODbL), where the MapYourGrid campaign maps transmission
    grids. On 2026-12-03, Overpass held 19,785 `power=line` ways in Australia: 4,081 tagged
    220 to 500 kV, 7,704 at 110 or 132 kV and 4,733 at 66 kV. 12,629 have no `circuits` tag.
    4,471 substations, 518 tagged `substation=transmission`.
  - Geoscience Australia's National Electricity Infrastructure layers (CC BY 4.0): lines of at
    least 66 kV with one `capacitykv`, substations and power stations as points, digitised in
    2011 and revised in 2017.
- The Python `nemdb` package built a pandapower network from the GA layers alone. GA lines are
  free-standing polylines, so its buses came from clustering line ends within 500 m and its
  islands were closed by synthetic lines and transformers of unbounded length. It had no
  circuit counts and placed units at the nearest bus without a distance limit.
- OSM carries the topology GA lacks: lines that meet share node ids, substations are polygons
  that line ends fall inside, and lines carry `circuits`, `cables`, multi-voltage and DC tags.
  OSM is therefore the primary source and GA fills gaps: missing voltages, 220 kV and above
  lines absent from OSM, and substation names.
- `earth-osm` is an extractor of the same OSM data; Overpass returns the same features with
  node ids and geometry, so it is not a dependency.

## How

- `AustralianElectricityMarketsData` downloads per-state Overpass answers, the GA layers and
  the OpenElectricity unit coordinates into `<hive>/GRID/<snapshot>/raw/` and builds the
  standalone `<hive>/GRID/<snapshot>/grid.duckdb`, the snapshot being the OSM data date. The
  derived database is ODbL: it is never committed and the precompile hive does not use it.
- DuckDB.jl ships a development DuckDB without the `spatial` extension, so geometry is plain
  Julia: haversine lengths, local projections below 5 km and a grid index. No single planar CRS
  is used, since one MGA zone distorts distances across the NEM.
- Topology rules (snapping radii, junctions, degree-2 contraction, GA coverage thresholds,
  component selection) and the parameter table are specified in
  `docs/superpowers/specs/2026-12-03-open-data-grid-design.md`. Dangling ends snap only within
  500 m and GA-only lines within 1 km; nothing is bridged beyond that, and every unresolved
  case is counted in `NETWORK_BUILD_REPORT`.
- Electrical parameters are per-circuit textbook values by nominal voltage. Ratings are thermal
  for all circuits; the configuration applies a security factor of 0.7 by default, as
  PyPSA-Eur does for N-1. HVDC limits come from the NEMWEB interconnector limits.
- Units are placed by OpenElectricity coordinates, voltage level and name similarity, with a
  committed override file for the cases the score cannot settle. With an API key the facilities
  come from the OpenElectricity v4 API, which also gives each facility its OpenStreetMap plant
  id and boundary; distance is then measured to the boundary, not the point. Without a key the
  published snapshot (points only) is used. The key is passed to `populate_grid`; only
  `scripts/populate_grid.jl` reads it, from a git-ignored `.env`. A unit without coordinates
  is located by its MMS `STATION` postcode, joined to ABS postcode areas in the grid cache;
  since many station postcodes are a head-office address, a candidate in the area must also
  share the station's name (findings in [0120](0120-open-data-network-validation.md)). Demand is regional demand
  times per-bus participation weights. A short list of transmission-connected loads (Queensland's
  from Powerlink's planning report: industry, coal seam gas compression, mines and rail) takes its
  share first, at its substation's highest-voltage bus. Zone substation maximum demand from the distribution networks' AER
  Category Analysis RIN responses places the share of demand located in OSM, each zone
  substation at the nearest substation that serves load; 2021 Census persons per postcode, located
  at the centre of the OpenStreetMap places inside the postcode, place the rest, and all of Queensland and Tasmania, whose responses withhold substation names
  (transformer capacity when neither is available). AEMO's connection point forecasts would
  replace them; they are not machine-readable.
- Loss factors stay attached to units and are unused: a nodal model computes its own flows.
- `ISPSubregionalConfiguration` aggregates the nodal grid to the 15 ISP nodes. Each of the 18
  ISP lines takes the parallel reactance of the nodal branches crossing between its two nodes.
  Flow limits, losses and augmentation options stay with the Portfolio package, which resolves
  them from the ISP PLEXOS model.

## Result

- Three configurations are planned: `NodalNetworkConfiguration` (DC nodal dispatch),
  `ISPSubregionalConfiguration` (expansion topology) and, later,
  `NodalACNetworkConfiguration`. The first two are implemented.
- The 2026-12-03 Overpass snapshot, without GA (its server answered 403), builds in 421 s, almost
  all of it download: 20,160 OSM lines read, 6,201 buses (NSW1 3,162, QLD1 1,355, VIC1 1,134, SA1
  307, TAS1 247), 9,510 lines, 438 inferred transformers and 3 DC links (Basslink 367 km,
  Directlink 61 km, Murraylink 173 km). 1,328 lines without a voltage tag are dropped, which GA
  would partly fill; 55 small components (200 buses) are dropped; 167 dangling ends are snapped
  and 257 stay unresolved.
- With GA conflated from its geodatabase download (`scripts/ga_geodatabase.py`) and the topology
  revisions of ADR 0120, the snapshot builds 3,532 buses and 4,198 lines; GA fills 329 voltages and adds
  the three Sydney 330 kV cables that OSM lacks.
- Circuit-km by voltage: 500 kV 2,821, 330 kV 8,551, 275 kV 12,600, 220 kV 6,478, 132 kV 23,153,
  110 kV 3,579, 66 kV 21,590.
- The nodal System for 2025-01-15 12:05 to 13:00 builds in 38 s. Units are placed for 511 of 648
  registered units (excluding the dummy generators and reserve traders), 93% of registered MW.
  The rest are the Basslink MNSP units, units without coordinates and no located sibling, and
  farms whose private connection runs beyond 15 km; they go in the override file.
- Market regions do not follow state borders: Murray is in NSW and in `VIC1`. Unit candidates are
  therefore searched across regions.
- Open questions: circuit-km against the AER RIN per TNSP and voltage, and interconnector flows
  of a DC dispatch against `DISPATCHINTERCONNECTORRES`. These are the acceptance checks before
  the network is used for studies.
