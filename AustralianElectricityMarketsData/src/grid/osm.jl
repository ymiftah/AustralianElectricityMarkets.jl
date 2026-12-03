# ── Overpass JSON to raw OSM tables ──────────────────────────────────────────

"""
    _osm_tag(tags, key::Symbol)::Union{Missing, String}

Read the tag `key` of an Overpass element, `missing` when absent or empty.

# Arguments
- `tags`: the element's `tags` object, or `nothing`.
- `key`: tag name.

# Returns
- `Union{Missing, String}`: the tag text.
"""
function _osm_tag(tags, key::Symbol)::Union{Missing, String}
    isnothing(tags) && return missing
    value = get(tags, key, nothing)
    (isnothing(value) || isempty(string(value))) && return missing
    return String(string(value))
end

"""
    _parse_output_mw(text)::Union{Missing, Float64}

Parse an OSM `plant:output:electricity` value (`150 MW`, `1.2 GW`, `500 kW`, `150`) to MW.
Values without a number (`yes`) give `missing`; a bare number is read as MW.

# Arguments
- `text`: the tag text, or `missing`.

# Returns
- `Union{Missing, Float64}`: output in MW.
"""
function _parse_output_mw(text)::Union{Missing, Float64}
    ismissing(text) && return missing
    found = match(r"^\s*([0-9]*\.?[0-9]+)\s*([kKmMgG]?[wW])?", text)
    isnothing(found) && return missing
    value = parse(Float64, found.captures[1])
    unit = isnothing(found.captures[2]) ? "mw" : lowercase(found.captures[2])
    scale = unit == "w" ? 1.0e-6 : unit == "kw" ? 1.0e-3 : unit == "gw" ? 1.0e3 : 1.0
    return value * scale
end

"""
    _osm_geometry(points)::Tuple{Vector{Float64}, Vector{Float64}}

Longitudes and latitudes of an Overpass `geometry` array.

# Arguments
- `points`: array of objects with `lon` and `lat`.

# Returns
- `Tuple{Vector{Float64}, Vector{Float64}}`: longitudes and latitudes.
"""
function _osm_geometry(points)::Tuple{Vector{Float64}, Vector{Float64}}
    lons = Float64[Float64(p.lon) for p in points]
    lats = Float64[Float64(p.lat) for p in points]
    return lons, lats
end

"""
    _ring_centroid(lons, lats)::Tuple{Float64, Float64}

Vertex mean of a ring, without its repeated closing vertex.

# Arguments
- `lons`, `lats`: ring vertex coordinates.

# Returns
- `Tuple{Float64, Float64}`: mean longitude and latitude, `NaN` for an empty ring.
"""
function _ring_centroid(lons::Vector{Float64}, lats::Vector{Float64})::Tuple{Float64, Float64}
    n = length(lons)
    if n > 1 && lons[1] == lons[n] && lats[1] == lats[n]
        n -= 1
    end
    n == 0 && return (NaN, NaN)
    return (sum(view(lons, 1:n)) / n, sum(view(lats, 1:n)) / n)
end

"""
    _relation_outer_ring(element)::Tuple{Vector{Float64}, Vector{Float64}}

First outer ring of a multipolygon relation. The outer member ways are chained in order until
the ring closes, which joins an outer ring split across several ways.

# Arguments
- `element`: Overpass relation with member geometry.

# Returns
- `Tuple{Vector{Float64}, Vector{Float64}}`: ring longitudes and latitudes, empty when the
  relation has no outer member with geometry.
"""
function _relation_outer_ring(element)::Tuple{Vector{Float64}, Vector{Float64}}
    lons = Float64[]
    lats = Float64[]
    for member in get(element, :members, ())
        get(member, :role, "") == "outer" || continue
        points = get(member, :geometry, nothing)
        isnothing(points) && continue
        mlons, mlats = _osm_geometry(points)
        isempty(mlons) && continue
        if isempty(lons)
            append!(lons, mlons)
            append!(lats, mlats)
        elseif lons[1] != lons[end] || lats[1] != lats[end]
            append!(lons, mlons)
            append!(lats, mlats)
        else
            break
        end
    end
    return lons, lats
end

"""
    _osm_feature(element)::Union{Nothing, NamedTuple}

Position of a substation or plant element: its id, centroid and outer ring.

# Arguments
- `element`: Overpass node, way or relation.

# Returns
- `Union{Nothing, NamedTuple}`: `(feature_id, lon, lat, ring_lons, ring_lats)`, or `nothing`
  when the element has no usable geometry.
"""
function _osm_feature(element)::Union{Nothing, NamedTuple}
    kind = String(element.type)
    id = Int(element.id)
    if kind == "node"
        (haskey(element, :lon) && haskey(element, :lat)) || return nothing
        return (
            feature_id = "n$(id)", lon = Float64(element.lon), lat = Float64(element.lat),
            ring_lons = Float64[], ring_lats = Float64[],
        )
    end
    if kind == "way"
        points = get(element, :geometry, nothing)
        isnothing(points) && return nothing
        lons, lats = _osm_geometry(points)
        prefix = "w"
    elseif kind == "relation"
        lons, lats = _relation_outer_ring(element)
        prefix = "r"
    else
        return nothing
    end
    isempty(lons) && return nothing
    lon, lat = _ring_centroid(lons, lats)
    return (feature_id = "$(prefix)$(id)", lon, lat, ring_lons = lons, ring_lats = lats)
end

const _OSM_LINE_COLUMNS = (
    :osm_id => Int64, :power => String, :name => String, :ref => String, :operator => String,
    :voltage => String, :circuits => String, :cables => String, :frequency => String,
    :location => String,
)

"""
    _empty_osm_line()::DataFrame

An `OSM_LINE` frame with no rows.
"""
function _empty_osm_line()::DataFrame
    frame = DataFrame()
    for (name, type) in _OSM_LINE_COLUMNS
        frame[!, name] = name == :osm_id ? Int64[] : Union{Missing, String}[]
    end
    frame.node_ids = Vector{Int64}[]
    frame.lons = Vector{Float64}[]
    frame.lats = Vector{Float64}[]
    frame.state = String[]
    return frame
end

"""
    _osm_tables(json_paths::Dict{String, String})

Read the Overpass answers (`state => file`) into the raw OSM tables of the grid cache.
A feature returned for several states is kept once, for the first of `QLD, NSW, ACT, VIC, SA,
TAS`.

# Arguments
- `json_paths`: Overpass JSON file of each state.

# Returns
- `NamedTuple`: `(OSM_LINE, OSM_SUBSTATION, OSM_PLANT)` as `DataFrame`s.
"""
function _osm_tables(json_paths::Dict{String, String})
    states = String[s for s in NEM_STATES if haskey(json_paths, s)]
    append!(states, sort!(String[s for s in keys(json_paths) if !(s in NEM_STATES)]))
    lines = _empty_osm_line()
    feature_columns = (
        :feature_id => String, :name => Union{Missing, String}, :ref => Union{Missing, String},
        :operator => Union{Missing, String}, :voltage => Union{Missing, String},
    )
    substations = DataFrame()
    plants = DataFrame()
    for frame in (substations, plants)
        for (name, type) in feature_columns
            frame[!, name] = type[]
        end
    end
    substations.substation = Union{Missing, String}[]
    plants.source = Union{Missing, String}[]
    plants.output_mw = Union{Missing, Float64}[]
    for frame in (substations, plants)
        frame.lon = Float64[]
        frame.lat = Float64[]
        frame.ring_lons = Vector{Float64}[]
        frame.ring_lats = Vector{Float64}[]
        frame.state = String[]
    end
    seen_lines = Set{Int64}()
    seen_substations = Set{String}()
    seen_plants = Set{String}()
    for state in states
        document = JSON3.read(read(json_paths[state]))
        for element in get(document, :elements, ())
            tags = get(element, :tags, nothing)
            power = _osm_tag(tags, :power)
            ismissing(power) && continue
            if power in ("line", "cable")
                String(element.type) == "way" || continue
                id = Int64(element.id)
                id in seen_lines && continue
                geometry = get(element, :geometry, nothing)
                isnothing(geometry) && continue
                push!(seen_lines, id)
                lons, lats = _osm_geometry(geometry)
                push!(
                    lines, (
                        osm_id = id, power, name = _osm_tag(tags, :name),
                        ref = _osm_tag(tags, :ref), operator = _osm_tag(tags, :operator),
                        voltage = _osm_tag(tags, :voltage), circuits = _osm_tag(tags, :circuits),
                        cables = _osm_tag(tags, :cables), frequency = _osm_tag(tags, :frequency),
                        location = _osm_tag(tags, :location),
                        node_ids = Int64[Int64(n) for n in get(element, :nodes, ())],
                        lons, lats, state,
                    )
                )
            elseif power == "substation" || power == "plant"
                feature = _osm_feature(element)
                isnothing(feature) && continue
                seen = power == "substation" ? seen_substations : seen_plants
                feature.feature_id in seen && continue
                push!(seen, feature.feature_id)
                common = (
                    feature_id = feature.feature_id, name = _osm_tag(tags, :name),
                    ref = _osm_tag(tags, :ref), operator = _osm_tag(tags, :operator),
                    voltage = _osm_tag(tags, :voltage),
                )
                position = (
                    lon = feature.lon, lat = feature.lat, ring_lons = feature.ring_lons,
                    ring_lats = feature.ring_lats, state,
                )
                if power == "substation"
                    push!(
                        substations,
                        merge(common, (substation = _osm_tag(tags, :substation),), position)
                    )
                else
                    output = _parse_output_mw(_osm_tag(tags, Symbol("plant:output:electricity")))
                    push!(
                        plants,
                        merge(
                            common, (
                                source = _osm_tag(tags, Symbol("plant:source")),
                                output_mw = output,
                            ), position,
                        )
                    )
                end
            end
        end
    end
    return (OSM_LINE = lines, OSM_SUBSTATION = substations, OSM_PLANT = plants)
end
