# ── Load participation: allocation of regional demand to buses ───────────────────────────────

const _PARTICIPATION_MAX_KV = 132.0

"""
    MAJOR_INDUSTRIAL_LOADS

Transmission-connected loads that population does not locate: region, grid substation name and
typical demand in MW. Queensland's are Powerlink's 2025 Transmission Annual Planning Report
forecasts for winter 2026 (central scenario): its industrial group shared between the sites it
names, and its coal seam gas, mining and rail groups split equally between their named
substations found in the grid. Cadia takes the rest of Transgrid's 2025 Transmission Annual Planning
Report total for its major industrial customers (1,081 MW, Table A2.11) after Tomago. Snuggery is
ElectraNet's 2011/12 forecast for its Snuggery Industrial connection point (revised 2012 connection point
forecasts, Appendix G). The others are approximate public figures for each site.
"""
const MAJOR_INDUSTRIAL_LOADS = [
    (region = "NSW1", substation = "Tomago", mw = 930.0),
    (region = "NSW1", substation = "Cadia Zone Substation", mw = 151.0),
    (region = "QLD1", substation = "Boyne Island", mw = 850.0),
    (region = "QLD1", substation = "Townsville Zinc", mw = 120.0),
    (region = "QLD1", substation = "Yarwun", mw = 128.0),
    (region = "QLD1", substation = "Gladstone South", mw = 128.0),
    [(region = "QLD1", substation = s, mw = 898.0 / 4) for s in ("Columboola", "Orana Substation", "Wandoan South", "Kumbarilla Park")]...,
    [(region = "QLD1", substation = s, mw = 79.0 / 2) for s in ("North Goonyella", "Eagle Downs")]...,
    [
        (region = "QLD1", substation = s, mw = 112.0 / 15) for s in (
                "Bolingbroke", "Coppabella", "Mackay Ports Substation", "Mindi", "Mt McLaren", "Peak Downs", "Wandoo", "Wotonga",
                "Blackwater Transmission Substation", "Bluff", "Duaringa", "Grantleigh", "Gregory Substation", "Norwich Park", "Wycarbah",
            )
    ]...,
    (region = "VIC1", substation = "Alcoa Portland Aluminium Switchyard", mw = 480.0),
    (region = "TAS1", substation = "George Town Substation", mw = 300.0),
    (region = "TAS1", substation = "Risdon Substation", mw = 120.0),
    (region = "TAS1", substation = "Boyer Substation", mw = 70.0),
    (region = "SA1", substation = "Olympic Dam West", mw = 130.0),
    (region = "SA1", substation = "Snuggery", mw = 17.2),
]

"""
    REGION_MEAN_DEMAND_MW

Mean operational demand of each region (MW, 2024-25), which turns an industrial load's MW into
its share of regional demand.
"""
const REGION_MEAN_DEMAND_MW = Dict("NSW1" => 7500.0, "QLD1" => 6300.0, "VIC1" => 4600.0, "SA1" => 1400.0, "TAS1" => 1150.0)

# OpenStreetMap substation tags of sites that serve no distributed load.
const _NO_LOAD_TAGS = ("generation", "traction", "rail", "compensation", "converter", "switching", "transition", "switchyard")

# Distribution voltages (V) that mark a transmission-only substation of the grid as supplying load below it.
const _DISTRIBUTION_VOLTAGES = ("19100", "22000", "66000")

"""
    build_load_participation!(con::DuckDB.DB) -> Nothing

Write `LOAD_PARTICIPATION`, the share of each region's demand at each bus. The
[`MAJOR_INDUSTRIAL_LOADS`](@ref) found in the grid take their share of
[`REGION_MEAN_DEMAND_MW`](@ref) at their substation's highest-voltage bus (method `industrial`). The rest
goes to load sites: substations that serve load (not tagged as a generation, traction,
compensation or switching site in OpenStreetMap), at their lowest bus of at most 132 kV, or at their lowest
bus when OpenStreetMap tags them with a distribution voltage (19.1, 22 or 66 kV) below the grid. The
zone substations of `DNSP_SUBSTATION` located in a region place the located share of the region's
reported zone substation demand at the site nearest each (method `dnsp`); census persons in
`POSTCODE_AREA` place the remainder, each postcode at its nearest site (method `population`).
Without either, a bus of at most 132 kV gets a weight proportional to the summed rating of the
inferred transformers stepping down into it (`transformer_capacity`), and a region with no such
bus shares its demand equally across its lowest-voltage buses (`equal`). Weights sum to 1 per
region; buses without a region are skipped. Replaces an existing table.

# Arguments
- `con`: open DuckDB database holding the network tables, and `POSTCODE_AREA` and
  `DNSP_SUBSTATION` when built.

# Returns
- `nothing`.
"""
function build_load_participation!(con::DuckDB.DB)
    buses = DataFrame(
        DuckDB.execute(con, "SELECT bus_id, region, voltage_kv FROM NETWORK_BUS ORDER BY bus_id")
    )
    rows = _population_weights(con)
    covered = Set(r.region for r in rows)
    for (reg, ids, w, label) in _transformer_capacity_weights(con, buses)
        reg in covered && continue
        total = sum(w)
        append!(rows, [(; bus_id = id, region = reg, weight = x / total, method = label) for (id, x) in zip(ids, w)])
    end
    # One row per bus: an industrial load's bus also takes the zone substations and persons nearest to it.
    merged = combine(
        groupby(DataFrame(rows), :bus_id; sort = true), :region => first => :region, :weight => sum => :weight,
        :method => (m -> "industrial" in m ? "industrial" : "dnsp" in m ? "dnsp" : first(m)) => :method,
    )
    bus_id, region, weight, method = merged.bus_id, merged.region, merged.weight, merged.method
    frame = DataFrame(bus_id = bus_id, region = region, weight = weight, method = method)
    DuckDB.register_data_frame(con, frame, "_grid_stage")
    try
        DuckDB.execute(
            con,
            """
            CREATE OR REPLACE TABLE LOAD_PARTICIPATION AS
            SELECT CAST(bus_id AS INTEGER) AS bus_id, CAST(region AS VARCHAR) AS region,
                   CAST(weight AS DOUBLE) AS weight, CAST(method AS VARCHAR) AS method
            FROM _grid_stage
            ORDER BY region, bus_id
            """,
        )
    finally
        DuckDB.unregister_table(con, "_grid_stage")
    end
    return nothing
end

# Regions' weights by transformer capacity (or equal at the lowest voltage): (region, bus ids, weights, method).
function _transformer_capacity_weights(con::DuckDB.DB, buses::DataFrame)
    transformers = DataFrame(DuckDB.execute(con, "SELECT to_bus, rating_mva FROM NETWORK_TRANSFORMER"))
    capacity = Dict{Int, Float64}()
    for r in 1:nrow(transformers)
        b = Int(transformers.to_bus[r])
        capacity[b] = get(capacity, b, 0.0) + Float64(transformers.rating_mva[r])
    end
    out = Tuple{String, Vector{Int}, Vector{Float64}, String}[]
    for rows in groupby(dropmissing(buses, :region), :region)
        ids = Int.(rows.bus_id)
        stepped = [
            (id, get(capacity, id, 0.0)) for (id, kv) in zip(ids, rows.voltage_kv) if
                kv <= _PARTICIPATION_MAX_KV && get(capacity, id, 0.0) > 0
        ]
        label = "transformer_capacity"
        if isempty(stepped)
            lowest = minimum(rows.voltage_kv)
            stepped = [(id, 1.0) for (id, kv) in zip(ids, rows.voltage_kv) if kv == lowest]
            label = "equal"
        end
        push!(out, (String(first(rows.region)), first.(stepped), last.(stepped), label))
    end
    return out
end

_has_table(con, name) = !isempty(
    DataFrame(DuckDB.execute(con, "SELECT 1 FROM information_schema.tables WHERE table_name = ?", [name])),
)

# Industrial, zone substation and population weights of every region with census persons or located
# zone substations; empty without either.
function _population_weights(con::DuckDB.DB)
    Row = @NamedTuple{bus_id::Int, region::String, weight::Float64, method::String}
    rows = Row[]
    areas = DataFrame(lon = Float64[], lat = Float64[], population = Float64[])
    if _has_table(con, "POSTCODE_AREA") && "population" in DataFrame(DuckDB.execute(con, "DESCRIBE POSTCODE_AREA")).column_name
        areas = DataFrame(DuckDB.execute(con, "SELECT lon, lat, population FROM POSTCODE_AREA WHERE population > 0"))
    end
    zones = _has_table(con, "DNSP_SUBSTATION") ?
        DataFrame(DuckDB.execute(con, "SELECT region, mw, lon, lat FROM DNSP_SUBSTATION WHERE mw > 0")) :
        DataFrame(region = String[], mw = Float64[], lon = Float64[], lat = Float64[])
    isempty(areas) && isempty(zones) && return rows
    has_osm = _has_table(con, "OSM_SUBSTATION")
    osm_voltage = has_osm && "voltage" in DataFrame(DuckDB.execute(con, "DESCRIBE OSM_SUBSTATION")).column_name ?
        "any_value(voltage)" : "CAST(NULL AS VARCHAR)"
    tags = has_osm ?
        "LEFT JOIN (SELECT feature_id, any_value(substation) AS tag, $(osm_voltage) AS osm_voltage FROM OSM_SUBSTATION GROUP BY feature_id) o " *
        "ON s.osm_feature_id = o.feature_id" :
        "LEFT JOIN (SELECT CAST(NULL AS VARCHAR) AS feature_id, CAST(NULL AS VARCHAR) AS tag, CAST(NULL AS VARCHAR) AS osm_voltage) o ON false"
    # Each substation's lowest bus, with its name, position, kind and OpenStreetMap tag.
    sites = DataFrame(
        DuckDB.execute(
            con, """
            SELECT s.substation_id, s.name, s.lon, s.lat, s.kind, o.tag, o.osm_voltage,
                   arg_min(b.bus_id, b.voltage_kv * 1e9 + b.bus_id) AS bus_id,
                   arg_max(b.bus_id, b.voltage_kv * 1e9 - b.bus_id) AS top_bus_id,
                   arg_min(b.region, b.voltage_kv * 1e9 + b.bus_id) AS region,
                   min(b.voltage_kv) AS voltage_kv
            FROM NETWORK_SUBSTATION s JOIN NETWORK_BUS b USING (substation_id) $(tags)
            WHERE b.region IS NOT NULL
            GROUP BY ALL ORDER BY s.substation_id"""
        )
    )
    steps_down(r) = any(in(_DISTRIBUTION_VOLTAGES), split(coalesce(r.osm_voltage, ""), ';'))
    serves(r) = r.kind == "substation" && (r.voltage_kv <= _PARTICIPATION_MAX_KV || steps_down(r)) &&
        !any(t -> occursin(t, lowercase(coalesce(r.tag, ""))), _NO_LOAD_TAGS)
    load_sites = filter(serves, sites)
    isempty(load_sites) && return rows
    nearest(lon, lat) = argmin(i -> _haversine_km(lon, lat, load_sites.lon[i], load_sites.lat[i]), 1:nrow(load_sites))
    tally!(d, k, x) = (d[k] = get(d, k, 0.0) + x)
    persons, region_persons = Dict{Int, Float64}(), Dict{String, Float64}()
    for a in eachrow(areas)
        k = nearest(a.lon, a.lat)
        tally!(persons, k, a.population)
        tally!(region_persons, load_sites.region[k], a.population)
    end
    # Zone substation demand at the load site nearest each located substation of the same region.
    zone_mw, located, reported = Dict{Int, Float64}(), Dict{String, Float64}(), Dict{String, Float64}()
    for z in eachrow(zones)
        tally!(reported, z.region, z.mw)
        isnan(z.lon) && continue
        k = nearest(z.lon, z.lat)
        load_sites.region[k] == z.region || continue
        tally!(zone_mw, k, z.mw)
        tally!(located, z.region, z.mw)
    end
    regions = union(keys(region_persons), keys(located))
    industrial_share = Dict{String, Float64}()
    for load in MAJOR_INDUSTRIAL_LOADS
        load.region in regions && haskey(REGION_MEAN_DEMAND_MW, load.region) || continue
        k = findfirst(i -> coalesce(sites.name[i], "") == load.substation && sites.region[i] == load.region, 1:nrow(sites))
        isnothing(k) && continue
        share = load.mw / REGION_MEAN_DEMAND_MW[load.region]
        tally!(industrial_share, load.region, share)
        push!(rows, (; bus_id = Int(sites.top_bus_id[k]), region = load.region, weight = share, method = "industrial"))
    end
    # The located share of the reported zone substation demand is spread by it, the rest by persons.
    zone_part = Dict(
        reg => haskey(region_persons, reg) ? get(located, reg, 0.0) / reported[reg] : 1.0 for reg in keys(located)
    )
    for (counts, total, method, part) in (
            (zone_mw, located, "dnsp", reg -> get(zone_part, reg, 0.0)),
            (persons, region_persons, "population", reg -> 1 - get(zone_part, reg, 0.0)),
        )
        for k in sort!(collect(keys(counts)))
            reg = load_sites.region[k]
            scale = (1 - get(industrial_share, reg, 0.0)) * part(reg) / total[reg]
            scale > 0 && push!(rows, (; bus_id = Int(load_sites.bus_id[k]), region = reg, weight = counts[k] * scale, method))
        end
    end
    return rows
end
