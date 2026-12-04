# ── Areas joined to the network: ABS postcode areas (ASGS 2021 POA, CC BY 4.0) and plant boundaries ──

const POSTCODE_LAYER_URL = "https://geo.abs.gov.au/arcgis/rest/services/ASGS2021/POA/MapServer/0"
const POSTCODE_PAGE_SIZE = 2000
# Postcodes of the NEM states: ACT 02xx, NSW and ACT 2xxx, VIC 3xxx, QLD 4xxx, SA 5xxx, TAS 7xxx.
const _NEM_POSTCODE_FILTER = "(POA_CODE_2021 >= '0200' AND POA_CODE_2021 < '0300') OR " *
    "(POA_CODE_2021 >= '2000' AND POA_CODE_2021 < '6000') OR " *
    "(POA_CODE_2021 >= '7000' AND POA_CODE_2021 < '8000')"
# Boundary simplification tolerance of the download, in degrees (about 200 m).
const _POSTCODE_SIMPLIFY_DEG = 0.002

"""
    POSTCODE_BUS_RADIUS_KM

Buses within this distance of a postcode area are listed for it in `POSTCODE_BUS`.
"""
const POSTCODE_BUS_RADIUS_KM = 15.0

"""
    _postcode_page_url(offset::Integer)::String

URL of one page of NEM postcode areas from the ABS ASGS 2021 POA layer, as simplified GeoJSON.

# Arguments
- `offset`: index of the first record of the page.

# Returns
- `String`: the URL.
"""
function _postcode_page_url(offset::Integer)::String
    query = [
        "where" => _NEM_POSTCODE_FILTER, "outFields" => "POA_CODE_2021", "returnGeometry" => "true",
        "maxAllowableOffset" => string(_POSTCODE_SIMPLIFY_DEG), "outSR" => "4326",
        "orderByFields" => "POA_CODE_2021", "resultOffset" => string(offset),
        "resultRecordCount" => string(POSTCODE_PAGE_SIZE), "f" => "geojson",
    ]
    return "$(POSTCODE_LAYER_URL)/query?" * join(("$(k)=$(_percent_encode(v))" for (k, v) in query), "&")
end

# Percent-encode a query value: every byte outside the RFC 3986 unreserved set.
_percent_encode(s::AbstractString) = join(
    (c in UInt8.(collect("-._~")) || UInt8('0') <= c <= UInt8('9') || UInt8('A') <= c <= UInt8('Z') || UInt8('a') <= c <= UInt8('z') ? string(Char(c)) : "%" * uppercase(string(c; base = 16, pad = 2)) for c in codeunits(s)),
)

"""
    _download_postcodes(dest; http_get = HTTP.get)

Page through the NEM postcode areas of the ABS POA layer and write one GeoJSON FeatureCollection.

# Arguments
- `dest`: output file path; its directory is created.
- `http_get`: request function, `http_get(url; kwargs...)` returning a response with `status`
  and `body`.

# Returns
- `String`: `dest`.
"""
function _download_postcodes(dest::AbstractString; http_get = HTTP.get)::String
    features = String[]
    offset = 0
    while true
        response = http_get(
            _postcode_page_url(offset);
            headers = ["User-Agent" => _GRID_USER_AGENT], status_exception = false,
            retry = false, readtimeout = 300,
        )
        response.status == 200 ||
            throw(MissingDataError("ABS postcode layer answered HTTP $(response.status)"))
        page = JSON3.read(response.body)
        found = get(page, :features, nothing)
        isnothing(found) && throw(MissingDataError("ABS postcode layer returned no features field"))
        append!(features, JSON3.write(feature) for feature in found)
        length(found) < POSTCODE_PAGE_SIZE && break
        offset += length(found)
    end
    mkpath(dirname(dest))
    write(dest, """{"type":"FeatureCollection","features":[""" * join(features, ",") * "]}")
    return String(dest)
end

"""
    POPULATION_URL

ABS data API query of the 2021 Census total persons (`G01`, `SEXP=3`, `PCHAR=P_1`) of every
postcode area, as SDMX CSV.
"""
const POPULATION_URL = "https://data.api.abs.gov.au/rest/data/ABS,C21_G01_POA/3.P_1..POA."

"""
    _download_population(dest; http_get = HTTP.get)

Download the 2021 Census persons of every postcode area from the ABS data API and write the
SDMX CSV answer (`REGION` is the postcode, `OBS_VALUE` the persons).

# Arguments
- `dest`: output file path; its directory is created.
- `http_get`: request function, `http_get(url; kwargs...)` returning a response with `status`
  and `body`.

# Returns
- `String`: `dest`.
"""
function _download_population(dest::AbstractString; http_get = HTTP.get)::String
    response = http_get(
        POPULATION_URL;
        headers = ["User-Agent" => _GRID_USER_AGENT, "Accept" => "application/vnd.sdmx.data+csv"],
        status_exception = false, retry = false, readtimeout = 300,
    )
    response.status == 200 ||
        throw(MissingDataError("ABS census data API answered HTTP $(response.status)"))
    body = String(copy(response.body))
    header = split(first(eachline(IOBuffer(body))), ',')
    ("REGION" in header && "OBS_VALUE" in header) ||
        throw(MissingDataError("ABS census answer has no REGION and OBS_VALUE columns"))
    mkpath(dirname(dest))
    write(dest, body)
    return String(dest)
end

"""
    _postcode_population(path::AbstractString)::Dict{String, Float64}

Persons by postcode from a file written by [`_download_population`](@ref); empty when the file
is absent.

# Arguments
- `path`: SDMX CSV path.

# Returns
- `Dict{String, Float64}`: persons of each four-digit postcode.
"""
function _postcode_population(path::AbstractString)::Dict{String, Float64}
    isfile(path) || return Dict{String, Float64}()
    rows = DataFrame(
        DuckDB.execute(
            DuckDB.DB(), "SELECT lpad(CAST(REGION AS VARCHAR), 4, '0') AS postcode, " *
                "CAST(OBS_VALUE AS DOUBLE) AS persons FROM read_csv(?, all_varchar = true)", [path],
        ),
    )
    return Dict{String, Float64}(zip(rows.postcode, coalesce.(rows.persons, 0.0)))
end

"""
    _geojson_parts(geometry) -> Vector{Vector{Tuple{Vector{Float64}, Vector{Float64}}}}

The polygons of a GeoJSON `Polygon` or `MultiPolygon` geometry, each as its rings (outer ring
first) of `(lons, lats)`; empty for any other geometry type.

# Arguments
- `geometry`: parsed GeoJSON geometry with `type` and `coordinates`.

# Returns
- One entry per polygon.
"""
function _geojson_parts(geometry)
    ring(coords) = (Float64[c[1] for c in coords], Float64[c[2] for c in coords])
    kind = get(geometry, :type, nothing)
    polygons = kind == "Polygon" ? [geometry.coordinates] : kind == "MultiPolygon" ? collect(geometry.coordinates) : []
    return Vector{Tuple{Vector{Float64}, Vector{Float64}}}[[ring(r) for r in polygon] for polygon in polygons]
end

"""
    _postcode_polygons(path::AbstractString) -> Vector{Tuple{String, Vector{Vector{Tuple{Vector{Float64}, Vector{Float64}}}}}}

Read a postcode GeoJSON into `(postcode, parts)` pairs, each part being the rings of one polygon
(outer ring first) as `(lons, lats)`.

# Arguments
- `path`: GeoJSON file written by [`_download_postcodes`](@ref).

# Returns
- One entry per feature with a postcode and a polygon geometry.
"""
function _postcode_polygons(path::AbstractString)
    out = Tuple{String, Vector{Vector{Tuple{Vector{Float64}, Vector{Float64}}}}}[]
    for feature in JSON3.read(read(path)).features
        properties = get(feature, :properties, nothing)
        geometry = get(feature, :geometry, nothing)
        (isnothing(properties) || isnothing(geometry)) && continue
        code = get(properties, :POA_CODE_2021, get(properties, :poa_code_2021, nothing))
        isnothing(code) && continue
        parts = _geojson_parts(geometry)
        isempty(parts) || push!(out, (String(code), parts))
    end
    return out
end

# Even-odd membership over all rings of a part, so holes are excluded.
_in_part(lon, lat, part) = isodd(count(r -> _point_in_ring(lon, lat, r[1], r[2]), part))

# Distance in km from a point to a polygon set: zero inside, else to the nearest ring edge.
function _polygon_distance_km(lon, lat, parts)::Float64
    any(p -> _in_part(lon, lat, p), parts) && return 0.0
    best = Inf
    for part in parts, (lons, lats) in part
        n = length(lons)
        for i in 1:n
            j = i == n ? 1 : i + 1
            best = min(best, _point_segment_distance_km(lon, lat, lons[i], lats[i], lons[j], lats[j]))
        end
    end
    return best
end

# Area in km² and area-weighted centroid of a polygon set's outer rings, on a local projection.
function _polygon_area_centroid(parts)
    lon0, lat0 = parts[1][1][1][1], parts[1][1][2][1]
    area, cx, cy = 0.0, 0.0, 0.0
    for part in parts
        lons, lats = part[1]
        xy = [_project_km(lons[i], lats[i], lon0, lat0) for i in eachindex(lons)]
        n = length(xy)
        for i in 1:n
            (x1, y1), (x2, y2) = xy[i], xy[i == n ? 1 : i + 1]
            cross = x1 * y2 - x2 * y1
            area += cross / 2
            cx += (x1 + x2) * cross / 6
            cy += (y1 + y2) * cross / 6
        end
    end
    abs(area) < 1.0e-9 && return (0.0, lon0, lat0)
    x, y = cx / area, cy / area
    lat = lat0 + y / _KM_PER_DEGREE
    lon = lon0 + x / (_KM_PER_DEGREE * cos(deg2rad(lat0)))
    return (abs(area), lon, lat)
end

"""
    PLACE_RANK_WEIGHTS

Weight of an OpenStreetMap place node without a `population` tag, by its `place` value; a tagged
node weighs its population in thousands.
"""
const PLACE_RANK_WEIGHTS = Dict("city" => 50.0, "town" => 10.0, "suburb" => 5.0, "village" => 1.0, "hamlet" => 0.1)

"""
    _read_places(path::AbstractString) -> Vector{Tuple{Float64, Float64, Float64}}

`(lon, lat, weight)` of the place nodes of an Overpass answer written by [`_download_places`](@ref),
weighted by [`PLACE_RANK_WEIGHTS`](@ref); empty when the file is absent.

# Arguments
- `path`: Overpass JSON path.

# Returns
- One entry per weighted place node.
"""
function _read_places(path::AbstractString)::Vector{Tuple{Float64, Float64, Float64}}
    out = Tuple{Float64, Float64, Float64}[]
    isfile(path) || return out
    for e in get(JSON3.read(read(path)), :elements, [])
        (haskey(e, :lat) && haskey(e, :lon)) || continue
        tags = get(e, :tags, Dict())
        population = tryparse(Float64, replace(string(get(tags, :population, "")), "," => ""))
        weight = isnothing(population) ? get(PLACE_RANK_WEIGHTS, string(get(tags, :place, "")), 0.0) : population / 1000
        weight > 0 && push!(out, (Float64(e.lon), Float64(e.lat), weight))
    end
    return out
end

# Weighted centre of the `places` inside a polygon set, or `nothing` when none lies inside.
function _place_centre(parts, places)
    lon_lo, lon_hi = extrema(reduce(vcat, (r[1] for p in parts for r in p)))
    lat_lo, lat_hi = extrema(reduce(vcat, (r[2] for p in parts for r in p)))
    total, x, y = 0.0, 0.0, 0.0
    for (lon, lat, w) in places
        (lon_lo <= lon <= lon_hi && lat_lo <= lat <= lat_hi) || continue
        any(p -> _in_part(lon, lat, p), parts) || continue
        total += w
        x += w * lon
        y += w * lat
    end
    return total > 0 ? (x / total, y / total) : nothing
end

# `(bus_id, distance_km)` of the buses within `radius_km` of a polygon set, zero inside it.
function _buses_near(buses::DataFrame, parts, radius_km::Real)::Vector{Tuple{Int, Float64}}
    all_lats = reduce(vcat, (r[2] for p in parts for r in p))
    all_lons = reduce(vcat, (r[1] for p in parts for r in p))
    margin_lat = radius_km / _KM_PER_DEGREE
    margin_lon = margin_lat / max(cos(deg2rad(sum(extrema(all_lats)) / 2)), 0.01)
    lon_lo, lon_hi = extrema(all_lons) .+ (-margin_lon, margin_lon)
    lat_lo, lat_hi = extrema(all_lats) .+ (-margin_lat, margin_lat)
    found = Tuple{Int, Float64}[]
    for b in eachrow(buses)
        (lon_lo <= b.lon <= lon_hi && lat_lo <= b.lat <= lat_hi) || continue
        d = _polygon_distance_km(b.lon, b.lat, parts)
        d <= radius_km && push!(found, (Int(b.bus_id), d))
    end
    return found
end

# Replace `table` with `frame`, creating it from the column types when `frame` is empty.
function _replace_grid_table!(db::DuckDB.DB, table::AbstractString, frame::DataFrame)
    conn = DuckDB.connect(db)
    try
        DuckDB.execute(conn, "DROP TABLE IF EXISTS $(table)")
        if isempty(frame)
            sql_type(T) = T <: AbstractString ? "VARCHAR" : T <: Integer ? "BIGINT" : "DOUBLE"
            columns = join(("$(n) $(sql_type(eltype(frame[!, n])))" for n in names(frame)), ", ")
            DuckDB.execute(conn, "CREATE TABLE $(table) ($(columns))")
        else
            _write_grid_frame!(conn, frame, table)
        end
    finally
        DuckDB.disconnect(conn)
    end
    return
end

"""
    build_postcode_buses!(db::DuckDB.DB, raw_dir::AbstractString)

Write `POSTCODE_AREA` (postcode, location of its persons, area and 2021 Census persons) and
`POSTCODE_BUS` (each bus of `NETWORK_BUS` within $(Int(POSTCODE_BUS_RADIUS_KM)) km of a postcode
area, with its distance, zero inside) from `raw_dir/postcodes.geojson`,
`raw_dir/postcode_population.csv` and `raw_dir/osm_places.json`. A postcode's persons are located at
the weighted centre of the OpenStreetMap places inside it (see [`PLACE_RANK_WEIGHTS`](@ref)), else at
its centroid. Both tables are created empty when the areas file is absent; persons are `NaN`
without the population file. Replaces existing tables.

# Arguments
- `db`: grid cache database holding `NETWORK_BUS`.
- `raw_dir`: directory of the raw downloads.
"""
function build_postcode_buses!(db::DuckDB.DB, raw_dir::AbstractString)
    path = joinpath(raw_dir, "postcodes.geojson")
    areas = DataFrame(postcode = String[], lon = Float64[], lat = Float64[], area_km2 = Float64[], population = Float64[])
    links = DataFrame(postcode = String[], bus_id = Int[], distance_km = Float64[])
    if isfile(path)
        persons = _postcode_population(joinpath(raw_dir, "postcode_population.csv"))
        buses = DataFrame(DuckDB.execute(db, "SELECT bus_id, lon, lat FROM NETWORK_BUS"))
        places = _read_places(joinpath(raw_dir, "osm_places.json"))
        for (code, parts) in _postcode_polygons(path)
            area, clon, clat = _polygon_area_centroid(parts)
            centre = _place_centre(parts, places)
            isnothing(centre) || ((clon, clat) = centre)
            push!(areas, (code, clon, clat, area, isempty(persons) ? NaN : get(persons, code, 0.0)))
            for (bus_id, d) in _buses_near(buses, parts, POSTCODE_BUS_RADIUS_KM)
                push!(links, (code, bus_id, d))
            end
        end
    end
    _replace_grid_table!(db, "POSTCODE_AREA", areas)
    _replace_grid_table!(db, "POSTCODE_BUS", links)
    return
end

"""
    FACILITY_BUS_RADIUS_KM

Buses within this distance of a facility's OpenStreetMap plant boundary are listed for it in
`FACILITY_BUS`.
"""
const FACILITY_BUS_RADIUS_KM = 15.0

"""
    build_facility_buses!(db::DuckDB.DB)

Write `FACILITY_BUS`: each bus of `NETWORK_BUS` within $(Int(FACILITY_BUS_RADIUS_KM)) km of the
boundary of a facility of `OE_FACILITY`, with its distance (zero inside the boundary). Facilities
without a boundary have no rows. Replaces an existing table.

# Arguments
- `db`: grid cache database holding `NETWORK_BUS` and `OE_FACILITY`.
"""
function build_facility_buses!(db::DuckDB.DB)
    links = DataFrame(facility_code = String[], bus_id = Int[], distance_km = Float64[])
    facilities = DataFrame(
        DuckDB.execute(
            db, "SELECT facility_code, any_value(boundary) AS boundary FROM OE_FACILITY " *
                "WHERE boundary IS NOT NULL GROUP BY facility_code ORDER BY facility_code",
        ),
    )
    if !isempty(facilities)
        buses = DataFrame(DuckDB.execute(db, "SELECT bus_id, lon, lat FROM NETWORK_BUS"))
        for r in eachrow(facilities)
            parts = _geojson_parts(JSON3.read(r.boundary))
            isempty(parts) && continue
            for (bus_id, d) in _buses_near(buses, parts, FACILITY_BUS_RADIUS_KM)
                push!(links, (String(r.facility_code), bus_id, d))
            end
        end
    end
    _replace_grid_table!(db, "FACILITY_BUS", links)
    return
end
