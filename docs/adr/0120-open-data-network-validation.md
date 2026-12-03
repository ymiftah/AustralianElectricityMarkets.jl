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

## Next

- Layer 2: DC flow replay with `DISPATCHLOAD` injections at mapped buses, DC links fixed to
  metered flows, region-boundary flows against `METEREDMWFLOW`.
- Layer 3: grid PTDF against `SPDCONNECTIONPOINTCONSTRAINT` and `SPDINTERCONNECTORCONSTRAINT`
  coefficients of thermal constraints, compared scale-free.
