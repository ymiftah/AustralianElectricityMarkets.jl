# ── Postcode areas (ABS ASGS 2021 POA, CC BY 4.0) ─────────────────────────────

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
    _postcode_polygons(path::AbstractString) -> Vector{Tuple{String, Vector{Vector{Tuple{Vector{Float64}, Vector{Float64}}}}}}

Read a postcode GeoJSON into `(postcode, parts)` pairs, each part being the rings of one polygon
(outer ring first) as `(lons, lats)`.

# Arguments
- `path`: GeoJSON file written by [`_download_postcodes`](@ref).

# Returns
- One entry per feature with a postcode and a polygon geometry.
"""
function _postcode_polygons(path::AbstractString)
    ring(coords) = (Float64[c[1] for c in coords], Float64[c[2] for c in coords])
    out = Tuple{String, Vector{Vector{Tuple{Vector{Float64}, Vector{Float64}}}}}[]
    for feature in JSON3.read(read(path)).features
        properties = get(feature, :properties, nothing)
        geometry = get(feature, :geometry, nothing)
        (isnothing(properties) || isnothing(geometry)) && continue
        code = get(properties, :POA_CODE_2021, get(properties, :poa_code_2021, nothing))
        isnothing(code) && continue
        polygons = if geometry.type == "Polygon"
            [geometry.coordinates]
        elseif geometry.type == "MultiPolygon"
            collect(geometry.coordinates)
        else
            continue
        end
        parts = [[ring(r) for r in polygon] for polygon in polygons]
        push!(out, (String(code), parts))
    end
    return out
end

# Even-odd membership over all rings of a part, so holes are excluded.
_in_part(lon, lat, part) = isodd(count(r -> _point_in_ring(lon, lat, r[1], r[2]), part))

# Distance in km from a point to a postcode area: zero inside, else to the nearest ring edge.
function _postcode_distance_km(lon, lat, parts)::Float64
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

# Area in km² and area-weighted centroid of a postcode's outer rings, on a local projection.
function _postcode_area_centroid(parts)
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
    build_postcode_buses!(db::DuckDB.DB, raw_dir::AbstractString)

Write `POSTCODE_AREA` (postcode, centroid and area) and `POSTCODE_BUS` (each bus of `NETWORK_BUS`
within $(Int(POSTCODE_BUS_RADIUS_KM)) km of a postcode area, with its distance, zero inside) from
`raw_dir/postcodes.geojson`. Both tables are created empty when the file is absent. Replaces
existing tables.

# Arguments
- `db`: grid cache database holding `NETWORK_BUS`.
- `raw_dir`: directory of the raw downloads.
"""
function build_postcode_buses!(db::DuckDB.DB, raw_dir::AbstractString)
    path = joinpath(raw_dir, "postcodes.geojson")
    areas = DataFrame(postcode = String[], lon = Float64[], lat = Float64[], area_km2 = Float64[])
    links = DataFrame(postcode = String[], bus_id = Int[], distance_km = Float64[])
    if isfile(path)
        buses = DataFrame(DuckDB.execute(db, "SELECT bus_id, lon, lat FROM NETWORK_BUS"))
        margin_lat = POSTCODE_BUS_RADIUS_KM / _KM_PER_DEGREE
        for (code, parts) in _postcode_polygons(path)
            area, clon, clat = _postcode_area_centroid(parts)
            push!(areas, (code, clon, clat, area))
            all_lons = reduce(vcat, (r[1] for p in parts for r in p))
            all_lats = reduce(vcat, (r[2] for p in parts for r in p))
            margin_lon = margin_lat / max(cos(deg2rad(clat)), 0.01)
            lon_lo, lon_hi = extrema(all_lons) .+ (-margin_lon, margin_lon)
            lat_lo, lat_hi = extrema(all_lats) .+ (-margin_lat, margin_lat)
            for b in eachrow(buses)
                (lon_lo <= b.lon <= lon_hi && lat_lo <= b.lat <= lat_hi) || continue
                d = _postcode_distance_km(b.lon, b.lat, parts)
                d <= POSTCODE_BUS_RADIUS_KM && push!(links, (code, Int(b.bus_id), d))
            end
        end
    end
    conn = DuckDB.connect(db)
    try
        for (table, frame) in (("POSTCODE_AREA", areas), ("POSTCODE_BUS", links))
            DuckDB.execute(conn, "DROP TABLE IF EXISTS $(table)")
            if isempty(frame)
                columns = join(
                    ("$(n) $(eltype(frame[!, n]) <: AbstractString ? "VARCHAR" : eltype(frame[!, n]) <: Integer ? "BIGINT" : "DOUBLE")" for n in names(frame)), ", ",
                )
                DuckDB.execute(conn, "CREATE TABLE $(table) ($(columns))")
            else
                _write_grid_frame!(conn, frame, table)
            end
        end
    finally
        DuckDB.disconnect(conn)
    end
    return
end
