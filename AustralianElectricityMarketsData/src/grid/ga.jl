# ── Geoscience Australia GeoJSON to raw GA tables ────────────────────────────

"""
    _ga_attributes(feature)::Dict{String, Any}

Attributes of a GeoJSON feature keyed by lowercase field name.

# Arguments
- `feature`: GeoJSON feature.

# Returns
- `Dict{String, Any}`: the `properties` object, with lowercased keys.
"""
function _ga_attributes(feature)::Dict{String, Any}
    properties = get(feature, :properties, nothing)
    attributes = Dict{String, Any}()
    isnothing(properties) && return attributes
    for (key, value) in pairs(properties)
        attributes[lowercase(String(key))] = value
    end
    return attributes
end

"""
    _ga_text(attributes, key)::Union{Missing, String}

Text attribute `key`, `missing` when absent, null or empty.
"""
function _ga_text(attributes::Dict{String, Any}, key::String)::Union{Missing, String}
    value = get(attributes, key, nothing)
    (isnothing(value) || isempty(string(value))) && return missing
    return String(string(value))
end

"""
    _ga_number(attributes, key)::Union{Missing, Float64}

Numeric attribute `key`, `missing` when absent, null or not a number.
"""
function _ga_number(attributes::Dict{String, Any}, key::String)::Union{Missing, Float64}
    value = get(attributes, key, nothing)
    isnothing(value) && return missing
    value isa Real && return Float64(value)
    parsed = tryparse(Float64, strip(string(value)))
    return isnothing(parsed) ? missing : parsed
end

"""
    _ga_coordinates(coordinates)::Tuple{Vector{Float64}, Vector{Float64}}

Longitudes and latitudes of a GeoJSON position array (`[[lon, lat(, z)], ...]`).
"""
function _ga_coordinates(coordinates)::Tuple{Vector{Float64}, Vector{Float64}}
    lons = Float64[Float64(c[1]) for c in coordinates]
    lats = Float64[Float64(c[2]) for c in coordinates]
    return lons, lats
end

"""
    _ga_point(geometry)::Tuple{Float64, Float64}

Position of a GeoJSON geometry: the point itself, or the vertex mean of the first part of a
multi-point, line or polygon ring. `NaN`s when there is no geometry.
"""
function _ga_point(geometry)::Tuple{Float64, Float64}
    isnothing(geometry) && return (NaN, NaN)
    kind = String(get(geometry, :type, ""))
    coordinates = get(geometry, :coordinates, nothing)
    isnothing(coordinates) && return (NaN, NaN)
    kind == "Point" && return (Float64(coordinates[1]), Float64(coordinates[2]))
    kind == "MultiPoint" && return (Float64(coordinates[1][1]), Float64(coordinates[1][2]))
    if kind == "LineString" || kind == "Polygon" || kind == "MultiPolygon"
        part = kind == "LineString" ? coordinates :
            kind == "Polygon" ? coordinates[1] : coordinates[1][1]
        return _ring_centroid(_ga_coordinates(part)...)
    end
    return (NaN, NaN)
end

"""
    _ga_line_parts(geometry)::Vector{Tuple{Vector{Float64}, Vector{Float64}}}

Parts of a `LineString` or `MultiLineString` geometry as longitude and latitude vectors.
"""
function _ga_line_parts(geometry)::Vector{Tuple{Vector{Float64}, Vector{Float64}}}
    parts = Tuple{Vector{Float64}, Vector{Float64}}[]
    isnothing(geometry) && return parts
    kind = String(get(geometry, :type, ""))
    coordinates = get(geometry, :coordinates, nothing)
    isnothing(coordinates) && return parts
    if kind == "LineString"
        push!(parts, _ga_coordinates(coordinates))
    elseif kind == "MultiLineString"
        for part in coordinates
            push!(parts, _ga_coordinates(part))
        end
    end
    return parts
end

"""
    _ga_features(path::AbstractString)

Features of a GeoJSON FeatureCollection file.
"""
function _ga_features(path::AbstractString)
    document = JSON3.read(read(path))
    return get(document, :features, ())
end

"""
    _ga_tables(paths::Dict{Int, String})

Read the Geoscience Australia GeoJSON layers (`layer => file`, with 0 substations, 1 power
stations and 2 transmission lines) into the raw GA tables. A missing layer gives an empty table.

# Arguments
- `paths`: GeoJSON file of each layer.

# Returns
- `NamedTuple`: `(GA_LINE, GA_SUBSTATION, GA_POWERSTATION)` as `DataFrame`s; `GA_LINE` has one
  row per part of a (multi-)line feature, numbered from 1.
"""
function _ga_tables(paths::Dict{Int, String})
    lines = DataFrame(
        ga_guid = Union{Missing, String}[], part = Int32[], name = Union{Missing, String}[],
        capacitykv = Union{Missing, Float64}[], operationalstatus = Union{Missing, String}[],
        state = Union{Missing, String}[], class = Union{Missing, String}[],
        lons = Vector{Float64}[], lats = Vector{Float64}[],
    )
    substations = DataFrame(
        ga_guid = Union{Missing, String}[], name = Union{Missing, String}[],
        voltagekv = Union{Missing, Float64}[], operationalstatus = Union{Missing, String}[],
        state = Union{Missing, String}[], class = Union{Missing, String}[],
        lon = Float64[], lat = Float64[],
    )
    powerstations = DataFrame(
        ga_guid = Union{Missing, String}[], name = Union{Missing, String}[],
        generationtype = Union{Missing, String}[], primaryfueltype = Union{Missing, String}[],
        generationmw = Union{Missing, Float64}[], operationalstatus = Union{Missing, String}[],
        state = Union{Missing, String}[], lon = Float64[], lat = Float64[],
    )
    if haskey(paths, 2)
        for feature in _ga_features(paths[2])
            a = _ga_attributes(feature)
            for (part, (lons, lats)) in enumerate(_ga_line_parts(get(feature, :geometry, nothing)))
                push!(
                    lines, (
                        ga_guid = _ga_text(a, "ga_guid"), part = Int32(part),
                        name = _ga_text(a, "name"), capacitykv = _ga_number(a, "capacitykv"),
                        operationalstatus = _ga_text(a, "operationalstatus"),
                        state = _ga_text(a, "state"), class = _ga_text(a, "class"), lons, lats,
                    )
                )
            end
        end
    end
    if haskey(paths, 0)
        for feature in _ga_features(paths[0])
            a = _ga_attributes(feature)
            lon, lat = _ga_point(get(feature, :geometry, nothing))
            isnan(lon) && continue
            push!(
                substations, (
                    ga_guid = _ga_text(a, "ga_guid"), name = _ga_text(a, "name"),
                    voltagekv = _ga_number(a, "voltagekv"),
                    operationalstatus = _ga_text(a, "operationalstatus"),
                    state = _ga_text(a, "state"), class = _ga_text(a, "class"), lon, lat,
                )
            )
        end
    end
    if haskey(paths, 1)
        for feature in _ga_features(paths[1])
            a = _ga_attributes(feature)
            lon, lat = _ga_point(get(feature, :geometry, nothing))
            isnan(lon) && continue
            push!(
                powerstations, (
                    ga_guid = _ga_text(a, "ga_guid"), name = _ga_text(a, "name"),
                    generationtype = _ga_text(a, "generationtype"),
                    primaryfueltype = _ga_text(a, "primaryfueltype"),
                    generationmw = _ga_number(a, "generationmw"),
                    operationalstatus = _ga_text(a, "operationalstatus"),
                    state = _ga_text(a, "state"), lon, lat,
                )
            )
        end
    end
    return (GA_LINE = lines, GA_SUBSTATION = substations, GA_POWERSTATION = powerstations)
end
