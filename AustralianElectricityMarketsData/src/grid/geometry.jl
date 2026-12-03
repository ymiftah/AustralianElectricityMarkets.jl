# ── Grid geometry: plain-Julia distances, point-in-polygon and a uniform spatial index ───────

const _EARTH_RADIUS_KM = 6371.0088
const _KM_PER_DEGREE = _EARTH_RADIUS_KM * pi / 180

"""
    _haversine_km(lon1, lat1, lon2, lat2) -> Float64

Great-circle distance in kilometres between two longitude/latitude points in degrees.

# Arguments
- `lon1`, `lat1`: first point.
- `lon2`, `lat2`: second point.

# Returns
- `Float64` distance in km.
"""
function _haversine_km(lon1::Real, lat1::Real, lon2::Real, lat2::Real)::Float64
    φ1 = deg2rad(lat1)
    φ2 = deg2rad(lat2)
    a = sin((φ2 - φ1) / 2)^2 + cos(φ1) * cos(φ2) * sin(deg2rad(lon2 - lon1) / 2)^2
    return 2 * _EARTH_RADIUS_KM * asin(min(1.0, sqrt(a)))
end

"""
    _polyline_length_km(lons, lats) -> Float64

Geodesic length of a polyline: the sum of the haversine distance between consecutive vertices.

# Arguments
- `lons`, `lats`: vertex coordinates in degrees.

# Returns
- `Float64` length in km, zero for fewer than two vertices.
"""
function _polyline_length_km(lons::AbstractVector, lats::AbstractVector)::Float64
    total = 0.0
    for i in 2:length(lons)
        total += _haversine_km(lons[i - 1], lats[i - 1], lons[i], lats[i])
    end
    return total
end

"""
    _project_km(lon, lat, lon0, lat0) -> Tuple{Float64, Float64}

Local equirectangular projection around `(lon0, lat0)`, returning east and north offsets in km.
Valid for distances of a few kilometres.

# Arguments
- `lon`, `lat`: point to project, in degrees.
- `lon0`, `lat0`: projection origin, in degrees.

# Returns
- `Tuple{Float64, Float64}` of `(x_km, y_km)`.
"""
function _project_km(lon::Real, lat::Real, lon0::Real, lat0::Real)::Tuple{Float64, Float64}
    return (
        deg2rad(lon - lon0) * _EARTH_RADIUS_KM * cos(deg2rad(lat0)),
        deg2rad(lat - lat0) * _EARTH_RADIUS_KM,
    )
end

"""
    _point_segment_distance_km(plon, plat, lon1, lat1, lon2, lat2) -> Float64

Distance in km from a point to a segment, in the local projection around the point.

# Arguments
- `plon`, `plat`: query point.
- `lon1`, `lat1`, `lon2`, `lat2`: segment ends.

# Returns
- `Float64` distance in km.
"""
function _point_segment_distance_km(
        plon::Real, plat::Real, lon1::Real, lat1::Real, lon2::Real, lat2::Real
    )::Float64
    x1, y1 = _project_km(lon1, lat1, plon, plat)
    x2, y2 = _project_km(lon2, lat2, plon, plat)
    dx = x2 - x1
    dy = y2 - y1
    len2 = dx * dx + dy * dy
    len2 == 0 && return hypot(x1, y1)
    t = clamp(-(x1 * dx + y1 * dy) / len2, 0.0, 1.0)
    return hypot(x1 + t * dx, y1 + t * dy)
end

"""
    _point_polyline_distance_km(plon, plat, lons, lats) -> Float64

Distance in km from a point to a polyline; `Inf` for an empty polyline.

# Arguments
- `plon`, `plat`: query point.
- `lons`, `lats`: polyline vertices.

# Returns
- `Float64` distance in km.
"""
function _point_polyline_distance_km(
        plon::Real, plat::Real, lons::AbstractVector, lats::AbstractVector
    )::Float64
    isempty(lons) && return Inf
    length(lons) == 1 && return _haversine_km(plon, plat, lons[1], lats[1])
    best = Inf
    for i in 2:length(lons)
        d = _point_segment_distance_km(plon, plat, lons[i - 1], lats[i - 1], lons[i], lats[i])
        d < best && (best = d)
    end
    return best
end

"""
    _point_in_ring(lon, lat, ring_lons, ring_lats) -> Bool

Even-odd point-in-polygon test; the ring may or may not repeat its first vertex.

# Arguments
- `lon`, `lat`: query point.
- `ring_lons`, `ring_lats`: ring vertices.

# Returns
- `Bool` true when the point lies inside the ring.
"""
function _point_in_ring(
        lon::Real, lat::Real, ring_lons::AbstractVector, ring_lats::AbstractVector
    )::Bool
    n = length(ring_lons)
    inside = false
    j = n
    for i in 1:n
        if (ring_lats[i] > lat) != (ring_lats[j] > lat)
            x = (ring_lons[j] - ring_lons[i]) * (lat - ring_lats[i]) /
                (ring_lats[j] - ring_lats[i]) + ring_lons[i]
            lon < x && (inside = !inside)
        end
        j = i
    end
    return inside
end

"""
    _point_ring_distance_km(lon, lat, ring_lons, ring_lats) -> Float64

Distance in km from a point to a polygon: zero inside, else the distance to the nearest edge.

# Arguments
- `lon`, `lat`: query point.
- `ring_lons`, `ring_lats`: ring vertices.

# Returns
- `Float64` distance in km.
"""
function _point_ring_distance_km(
        lon::Real, lat::Real, ring_lons::AbstractVector, ring_lats::AbstractVector
    )::Float64
    isempty(ring_lons) && return Inf
    _point_in_ring(lon, lat, ring_lons, ring_lats) && return 0.0
    best = Inf
    n = length(ring_lons)
    for i in 1:n
        j = i == n ? 1 : i + 1
        d = _point_segment_distance_km(lon, lat, ring_lons[i], ring_lats[i], ring_lons[j], ring_lats[j])
        d < best && (best = d)
    end
    return best
end

"""
    _GridIndex{T}(cell_deg = 0.01)

Uniform grid spatial index that buckets items of type `T` by longitude/latitude cell. Items
inserted along a segment appear in every cell it crosses, so a radius query returns every item
within the radius plus some neighbours that the caller filters by exact distance.

# Fields
- `cell`: cell size in degrees.
- `cells`: items by integer cell coordinates.
"""
struct _GridIndex{T}
    cell::Float64
    cells::Dict{Tuple{Int, Int}, Vector{T}}
end

_GridIndex{T}(cell_deg::Real = 0.01) where {T} =
    _GridIndex{T}(Float64(cell_deg), Dict{Tuple{Int, Int}, Vector{T}}())

"""
    _cell_of(index::_GridIndex, lon, lat) -> Tuple{Int, Int}

Integer cell coordinates of a point.

# Arguments
- `index`: the grid index.
- `lon`, `lat`: point in degrees.

# Returns
- `Tuple{Int, Int}` of cell coordinates.
"""
function _cell_of(index::_GridIndex, lon::Real, lat::Real)::Tuple{Int, Int}
    return (floor(Int, lon / index.cell), floor(Int, lat / index.cell))
end

"""
    _insert_point!(index::_GridIndex{T}, item::T, lon, lat)

Add an item at a point.

# Arguments
- `index`: the grid index.
- `item`: item to store.
- `lon`, `lat`: its position in degrees.

# Returns
- `nothing`.
"""
function _insert_point!(index::_GridIndex{T}, item::T, lon::Real, lat::Real) where {T}
    push!(get!(index.cells, _cell_of(index, lon, lat), T[]), item)
    return nothing
end

"""
    _insert_segment!(index::_GridIndex{T}, item::T, lon1, lat1, lon2, lat2)

Add an item to every cell a segment crosses, sampled at half a cell.

# Arguments
- `index`: the grid index.
- `item`: item to store.
- `lon1`, `lat1`, `lon2`, `lat2`: segment ends in degrees.

# Returns
- `nothing`.
"""
function _insert_segment!(
        index::_GridIndex{T}, item::T, lon1::Real, lat1::Real, lon2::Real, lat2::Real
    ) where {T}
    steps = max(1, ceil(Int, max(abs(lon2 - lon1), abs(lat2 - lat1)) / (index.cell / 2)))
    last_cell = (typemin(Int), typemin(Int))
    for k in 0:steps
        t = k / steps
        c = _cell_of(index, lon1 + t * (lon2 - lon1), lat1 + t * (lat2 - lat1))
        c == last_cell && continue
        push!(get!(index.cells, c, T[]), item)
        last_cell = c
    end
    return nothing
end

"""
    _insert_bbox!(index::_GridIndex{T}, item::T, lons, lats)

Add an item to every cell of a bounding box, so that polygon interiors are indexed.

# Arguments
- `index`: the grid index.
- `item`: item to store.
- `lons`, `lats`: polygon vertices in degrees.

# Returns
- `nothing`.
"""
function _insert_bbox!(
        index::_GridIndex{T}, item::T, lons::AbstractVector, lats::AbstractVector
    ) where {T}
    x0, y0 = _cell_of(index, minimum(lons), minimum(lats))
    x1, y1 = _cell_of(index, maximum(lons), maximum(lats))
    for x in x0:x1, y in y0:y1
        push!(get!(index.cells, (x, y), T[]), item)
    end
    return nothing
end

"""
    _candidates(index::_GridIndex{T}, lon, lat, radius_km) -> Vector{T}

Items stored in the cells around a point that can lie within `radius_km` of it. The cell range
is widened by one cell, so the caller must filter by exact distance.

# Arguments
- `index`: the grid index.
- `lon`, `lat`: query point in degrees.
- `radius_km`: search radius.

# Returns
- `Vector{T}` of distinct candidate items.
"""
function _candidates(index::_GridIndex{T}, lon::Real, lat::Real, radius_km::Real) where {T}
    dlat = radius_km / _KM_PER_DEGREE
    dlon = radius_km / (_KM_PER_DEGREE * max(cos(deg2rad(lat)), 0.01))
    x0, y0 = _cell_of(index, lon - dlon, lat - dlat)
    x1, y1 = _cell_of(index, lon + dlon, lat + dlat)
    found = T[]
    for x in (x0 - 1):(x1 + 1), y in (y0 - 1):(y1 + 1)
        bucket = get(index.cells, (x, y), nothing)
        bucket === nothing || append!(found, bucket)
    end
    return unique!(found)
end

"""
    _PolylineIndex(lons, lats; cell_deg = 0.01)

Spatial index over a set of polylines, answering nearest-polyline queries within a radius.

# Arguments
- `lons`, `lats`: one vector of vertex coordinates per polyline.
- `cell_deg`: grid cell size in degrees.

# Fields
- `lons`, `lats`: the polylines.
- `grid`: items are `(polyline, segment)` pairs.
"""
struct _PolylineIndex
    lons::Vector{Vector{Float64}}
    lats::Vector{Vector{Float64}}
    grid::_GridIndex{Tuple{Int, Int}}
end

function _PolylineIndex(
        lons::Vector{Vector{Float64}}, lats::Vector{Vector{Float64}}; cell_deg::Real = 0.01
    )
    grid = _GridIndex{Tuple{Int, Int}}(cell_deg)
    for k in eachindex(lons)
        lo = lons[k]
        la = lats[k]
        if length(lo) == 1
            _insert_point!(grid, (k, 0), lo[1], la[1])
        end
        for j in 2:length(lo)
            _insert_segment!(grid, (k, j - 1), lo[j - 1], la[j - 1], lo[j], la[j])
        end
    end
    return _PolylineIndex(lons, lats, grid)
end

"""
    _nearest_polyline(index::_PolylineIndex, lon, lat, radius_km) -> Tuple{Float64, Int}

Nearest indexed polyline to a point within a radius.

# Arguments
- `index`: the polyline index.
- `lon`, `lat`: query point in degrees.
- `radius_km`: search radius.

# Returns
- `Tuple{Float64, Int}` of the distance in km and the polyline number; `(Inf, 0)` when none lies
  within the radius.
"""
function _nearest_polyline(
        index::_PolylineIndex, lon::Real, lat::Real, radius_km::Real
    )::Tuple{Float64, Int}
    best = Inf
    best_k = 0
    for (k, j) in _candidates(index.grid, lon, lat, radius_km)
        lo = index.lons[k]
        la = index.lats[k]
        d = j == 0 ? _haversine_km(lon, lat, lo[1], la[1]) :
            _point_segment_distance_km(lon, lat, lo[j], la[j], lo[j + 1], la[j + 1])
        if d < best
            best = d
            best_k = k
        end
    end
    best > radius_km && return (Inf, 0)
    return (best, best_k)
end

"""
    _sample_polyline(lons, lats, step_km) -> Tuple{Vector{Float64}, Vector{Float64}}

Points spaced evenly along a polyline, at most `step_km` apart, including both ends.

# Arguments
- `lons`, `lats`: polyline vertices in degrees.
- `step_km`: maximum spacing in km.

# Returns
- `Tuple` of sample longitudes and latitudes.
"""
function _sample_polyline(
        lons::AbstractVector, lats::AbstractVector, step_km::Real
    )::Tuple{Vector{Float64}, Vector{Float64}}
    n = length(lons)
    n == 0 && return (Float64[], Float64[])
    total = _polyline_length_km(lons, lats)
    if n == 1 || total == 0
        return ([Float64(lons[1])], [Float64(lats[1])])
    end
    cum = zeros(n)
    for i in 2:n
        cum[i] = cum[i - 1] + _haversine_km(lons[i - 1], lats[i - 1], lons[i], lats[i])
    end
    count = max(1, ceil(Int, total / step_km))
    slons = Float64[]
    slats = Float64[]
    seg = 2
    for k in 0:count
        target = total * k / count
        while seg < n && cum[seg] < target
            seg += 1
        end
        span = cum[seg] - cum[seg - 1]
        t = span == 0 ? 0.0 : clamp((target - cum[seg - 1]) / span, 0.0, 1.0)
        push!(slons, lons[seg - 1] + t * (lons[seg] - lons[seg - 1]))
        push!(slats, lats[seg - 1] + t * (lats[seg] - lats[seg - 1]))
    end
    return (slons, slats)
end

"""
    _coverage_fraction(sample_lons, sample_lats, index::_PolylineIndex, radius_km) -> Float64

Fraction of sample points that lie within `radius_km` of an indexed polyline.

# Arguments
- `sample_lons`, `sample_lats`: sample points, typically from [`_sample_polyline`](@ref).
- `index`: the target polylines.
- `radius_km`: coverage radius.

# Returns
- `Float64` fraction in `[0, 1]`; zero for no samples.
"""
function _coverage_fraction(
        sample_lons::AbstractVector, sample_lats::AbstractVector,
        index::_PolylineIndex, radius_km::Real
    )::Float64
    isempty(sample_lons) && return 0.0
    covered = count(eachindex(sample_lons)) do i
        return _nearest_polyline(index, sample_lons[i], sample_lats[i], radius_km)[2] != 0
    end
    return covered / length(sample_lons)
end
