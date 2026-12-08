# ── Grid topology: raw OSM and GA tables to a nodal network ─────────────────────────────────

const _GRID_VERTEX_STEP_KM = 0.1
const _GRID_COVER_RADIUS_KM = 0.2
const _GRID_RING_BUFFER_KM = 0.05
const _GRID_POINT_RADIUS_KM = 0.1
const _GRID_SNAP_DANGLING_KM = 0.5
const _GRID_JOIN_END_KM = 0.05
const _GRID_PARALLEL_LENGTH_RATIO = 1.2
const _GRID_SNAP_GA_KM = 1.0
const _GRID_DC_ATTACH_KM = 2.0
const _GRID_VOLTAGE_FILL_COVER = 0.6
const _GRID_GA_ADD_MIN_KV = 220.0
const _GRID_GA_ADD_COVER = 0.4
const _GRID_PASS_KM = 0.15
const _GRID_PASS_STEP_KM = 0.05
const _GRID_PASS_END_KM = 0.2
const _GRID_PASS_END_REACH_KM = 0.1
const _GRID_PASS_WAY_KM = 0.5
const _GRID_PASS_MIN_KV = 110.0
const _PASS_NAME = r"switching|switchyard|terminal station|\bSTS\b|\bTS\b"i

const _KNOWN_DC_LINKS = [
    "basslink" => "T-V-MNSP1",
    "murraylink" => "V-S-MNSP1",
    "directlink" => "N-Q-MNSP1",
]

const _STATE_REGION = Dict(
    "QLD" => "QLD1", "NSW" => "NSW1", "ACT" => "NSW1", "VIC" => "VIC1", "SA" => "SA1",
    "TAS" => "TAS1",
)

const _NETWORK_SCHEMAS = Dict(
    "NETWORK_SUBSTATION" => [
        "substation_id" => "VARCHAR", "name" => "VARCHAR", "osm_feature_id" => "VARCHAR",
        "ga_guid" => "VARCHAR", "lon" => "DOUBLE", "lat" => "DOUBLE", "state" => "VARCHAR",
        "region" => "VARCHAR", "kind" => "VARCHAR",
    ],
    "NETWORK_BUS" => [
        "bus_id" => "INTEGER", "bus_name" => "VARCHAR", "substation_id" => "VARCHAR",
        "voltage_kv" => "DOUBLE", "lon" => "DOUBLE", "lat" => "DOUBLE", "state" => "VARCHAR",
        "region" => "VARCHAR", "synchronous_area" => "VARCHAR",
    ],
    "NETWORK_LINE" => [
        "line_id" => "VARCHAR", "name" => "VARCHAR", "from_bus" => "INTEGER",
        "to_bus" => "INTEGER", "voltage_kv" => "DOUBLE", "length_km" => "DOUBLE",
        "circuits" => "INTEGER", "is_cable" => "BOOLEAN", "r_pu" => "DOUBLE",
        "x_pu" => "DOUBLE", "b_pu" => "DOUBLE", "rating_mva" => "DOUBLE",
        "source" => "VARCHAR", "osm_ids" => "BIGINT[]", "ga_guid" => "VARCHAR",
        "voltage_source" => "VARCHAR", "circuits_source" => "VARCHAR", "rating_source" => "VARCHAR",
        "in_service_from" => "DATE",
    ],
    "NETWORK_TRANSFORMER" => [
        "transformer_id" => "VARCHAR", "from_bus" => "INTEGER", "to_bus" => "INTEGER",
        "primary_kv" => "DOUBLE", "secondary_kv" => "DOUBLE", "r_pu" => "DOUBLE",
        "x_pu" => "DOUBLE", "rating_mva" => "DOUBLE", "source" => "VARCHAR",
        "units" => "INTEGER", "rating_source" => "VARCHAR",
    ],
    "NETWORK_DCLINK" => [
        "dclink_id" => "VARCHAR", "name" => "VARCHAR", "from_bus" => "INTEGER",
        "to_bus" => "INTEGER", "voltage_kv" => "DOUBLE", "length_km" => "DOUBLE",
        "interconnector_id" => "VARCHAR", "rating_mw" => "DOUBLE", "osm_ids" => "BIGINT[]",
    ],
    "NETWORK_BUILD_REPORT" => [
        "metric" => "VARCHAR", "value" => "DOUBLE", "note" => "VARCHAR",
    ],
)

# ── Raw table readers ────────────────────────────────────────────────────────────────────────

"""
    _read_raw_table(con::DuckDB.DB, table::AbstractString) -> DataFrame

Read a raw grid table, or an empty frame when the table does not exist.

# Arguments
- `con`: open DuckDB database.
- `table`: table name.

# Returns
- `DataFrame` of the table rows.
"""
function _read_raw_table(con::DuckDB.DB, table::AbstractString)::DataFrame
    _has_table(con, table) || return DataFrame()
    return DataFrame(DuckDB.execute(con, "SELECT * FROM $table"))
end

_raw_column(frame::DataFrame, name::AbstractString) =
    hasproperty(frame, name) ? frame[!, name] : fill(missing, nrow(frame))

_text(x)::Union{Missing, String} =
    (ismissing(x) || x === nothing) ? missing :
    (s = strip(String(x)); isempty(s) ? missing : String(s))

_number(x)::Float64 = (ismissing(x) || x === nothing) ? NaN : Float64(x)

_float_list(x)::Vector{Float64} =
    (ismissing(x) || x === nothing) ? Float64[] : Float64[Float64(v) for v in x if !ismissing(v)]

_int_list(x)::Vector{Int64} =
    (ismissing(x) || x === nothing) ? Int64[] : Int64[Int64(v) for v in x if !ismissing(v)]

# ── Line attributes ──────────────────────────────────────────────────────────────────────────

mutable struct _Way
    osm_id::Int64
    name::Union{Missing, String}
    voltage_kv::Float64
    circuits::Int
    is_cable::Bool
    is_dc::Bool
    node_ids::Vector{Int64}
    lons::Vector{Float64}
    lats::Vector{Float64}
    state::Union{Missing, String}
    voltage_source::String
    ga_guid::Union{Missing, String}
end

# Nominal network voltages (kV) that OSM tags sometimes give without converting to volts.
const _NOMINAL_KV = (6.6, 11.0, 12.7, 19.1, 22.0, 33.0, 44.0, 66.0, 88.0, 110.0, 132.0, 220.0, 275.0, 330.0, 500.0)

"""
    _parse_voltages(text) -> Vector{Float64}

Voltages in kV from an OSM `voltage` tag such as `275000;132000`. Values of 1000 or more are
volts; a smaller value is kV when it is a nominal network voltage (`132`, `66`), and volts
otherwise (`415`, `240`). Unparseable parts are skipped.

# Arguments
- `text`: raw tag text, or `missing`.

# Returns
- `Vector{Float64}` of voltages in kV.
"""
function _parse_voltages(text)::Vector{Float64}
    ismissing(text) && return Float64[]
    out = Float64[]
    for part in split(String(text), ';')
        v = tryparse(Float64, strip(part))
        v === nothing || v <= 0 || push!(out, v >= 1000 || !(v in _NOMINAL_KV) ? v / 1000 : v)
    end
    return out
end

"""
    _parse_counts(text) -> Vector{Int}

Integers from a `;`-separated tag such as `circuits`; unparseable parts are skipped.

# Arguments
- `text`: raw tag text, or `missing`.

# Returns
- `Vector{Int}` of the parsed counts.
"""
function _parse_counts(text)::Vector{Int}
    ismissing(text) && return Int[]
    out = Int[]
    for part in split(String(text), ';')
        v = tryparse(Float64, strip(part))
        v === nothing || push!(out, floor(Int, v))
    end
    return out
end

"""
    _circuits_per_voltage(circuits, cables, n_voltages) -> Vector{Int}

Circuit counts paired with the voltages of one way. The `circuits` values pair up with the
voltages when their counts match; otherwise their total is shared equally, at least one each.
Without `circuits`, `cables ÷ 3` values are used in the same way, else one.

# Arguments
- `circuits`: raw `circuits` tag, or `missing`.
- `cables`: raw `cables` tag, or `missing`.
- `n_voltages`: number of voltages of the way.

# Returns
- `Vector{Int}` of length `n_voltages`.
"""
function _circuits_per_voltage(circuits, cables, n_voltages::Integer)::Vector{Int}
    values = _parse_counts(circuits)
    isempty(values) && (values = [c ÷ 3 for c in _parse_counts(cables)])
    isempty(values) && return ones(Int, n_voltages)
    length(values) == n_voltages && return max.(values, 1)
    return fill(max(1, sum(values) ÷ n_voltages), n_voltages)
end

"""
    _is_dc_way(frequency, name) -> Bool

Whether a way is a DC line: zero frequency, or the name of a known DC link.

# Arguments
- `frequency`: raw `frequency` tag, or `missing`.
- `name`: way name, or `missing`.

# Returns
- `Bool`.
"""
function _is_dc_way(frequency, name)::Bool
    ismissing(frequency) || strip(String(frequency)) != "0" || return true
    return !ismissing(_dc_interconnector(name))
end

# Circuit counts of OSM ways whose tags predate a rebuild, by way id. ElectraNet's Eyre Peninsula Link (2023)
# replaced the single Cultana to Yadnarie to Port Lincoln line with double circuits (Eyre Peninsula Upgrade
# PACR, 2025); OSM still tags the ways `cables=3`.
const _OSM_CIRCUIT_CORRECTIONS = Dict{Int64, Int}(
    167924819 => 2, # Middleback to Cultana 132 kV
    598928360 => 2, # Yadnarie to Middleback 132 kV
    165169361 => 2, # Port Lincoln Terminal to Yadnarie 132 kV
)

"""
    _parse_osm_lines(frame::DataFrame; corrections = _OSM_CIRCUIT_CORRECTIONS) -> Tuple{Vector{_Way}, Int}

Turn `OSM_LINE` rows into ways, one per voltage of a multi-voltage tag. A way without a usable
voltage keeps `NaN` for later filling from GA. A way listed in `corrections` takes its circuit
count from there instead of its tags.

# Arguments
- `frame`: the `OSM_LINE` rows.
- `corrections`: circuit count by OSM way id.

# Returns
- `Tuple` of the ways and the number of OSM rows without a voltage.
"""
function _parse_osm_lines(frame::DataFrame; corrections = _OSM_CIRCUIT_CORRECTIONS)::Tuple{Vector{_Way}, Int}
    ways = _Way[]
    without_voltage = 0
    nrow(frame) == 0 && return (ways, 0)
    cols = Dict(
        c => _raw_column(frame, c) for c in
            (
                "osm_id", "power", "name", "voltage", "circuits", "cables", "frequency",
                "node_ids", "lons", "lats", "state",
            )
    )
    for r in 1:nrow(frame)
        lons = _float_list(cols["lons"][r])
        lats = _float_list(cols["lats"][r])
        nodes = _int_list(cols["node_ids"][r])
        (length(lons) >= 2 && length(lons) == length(lats) == length(nodes)) || continue
        name = _text(cols["name"][r])
        voltages = _parse_voltages(cols["voltage"][r])
        isempty(voltages) && (without_voltage += 1)
        counts = _circuits_per_voltage(
            cols["circuits"][r], cols["cables"][r], max(length(voltages), 1)
        )
        osm_id = Int64(cols["osm_id"][r])
        haskey(corrections, osm_id) && fill!(counts, corrections[osm_id])
        is_cable = _text(cols["power"][r]) == "cable"
        is_dc = _is_dc_way(cols["frequency"][r], name)
        for (k, kv) in enumerate(isempty(voltages) ? [NaN] : voltages)
            push!(
                ways,
                _Way(
                    osm_id, name, kv, counts[k], is_cable, is_dc, nodes,
                    lons, lats, _text(cols["state"][r]), "OSM", missing,
                ),
            )
        end
    end
    return (ways, without_voltage)
end

"""
    _fill_voltages!(ways, ga_lines::DataFrame) -> Int

Give each voltage-less way the voltage of the GA line that lies within 200 m of at least 60% of
its length. Ways that no GA line covers keep `NaN`.

# Arguments
- `ways`: parsed ways, modified in place.
- `ga_lines`: the `GA_LINE` rows.

# Returns
- `Int` number of ways whose voltage was filled.
"""
function _fill_voltages!(ways::Vector{_Way}, ga_lines::DataFrame)::Int
    any(w -> isnan(w.voltage_kv), ways) || return 0
    nrow(ga_lines) == 0 && return 0
    lons = Vector{Vector{Float64}}()
    lats = Vector{Vector{Float64}}()
    kvs = Float64[]
    guids = String[]
    for r in 1:nrow(ga_lines)
        lo = _float_list(ga_lines.lons[r])
        la = _float_list(ga_lines.lats[r])
        kv = _number(ga_lines.capacitykv[r])
        (length(lo) >= 2 && length(lo) == length(la) && kv > 0) || continue
        push!(lons, lo)
        push!(lats, la)
        push!(kvs, kv)
        push!(guids, string(ga_lines.ga_guid[r]))
    end
    isempty(lons) && return 0
    index = _PolylineIndex(lons, lats)
    filled = 0
    for way in ways
        isnan(way.voltage_kv) || continue
        sl, sa = _sample_polyline(way.lons, way.lats, _GRID_VERTEX_STEP_KM)
        tally = Dict{Int, Int}()
        for i in eachindex(sl)
            k = _nearest_polyline(index, sl[i], sa[i], _GRID_COVER_RADIUS_KM)[2]
            k == 0 || (tally[k] = get(tally, k, 0) + 1)
        end
        by_guid = Dict{String, Int}()
        for (k, n) in tally
            by_guid[guids[k]] = get(by_guid, guids[k], 0) + n
        end
        isempty(by_guid) && continue
        best = first(sort!(collect(by_guid); by = p -> (-p.second, p.first)))
        best.second / length(sl) >= _GRID_VOLTAGE_FILL_COVER || continue
        k = findfirst(==(best.first), guids)
        way.voltage_kv = kvs[k]
        way.voltage_source = "GA"
        way.ga_guid = best.first
        filled += 1
    end
    return filled
end

# ── Substations ──────────────────────────────────────────────────────────────────────────────

mutable struct _Node
    id::String
    name::Union{Missing, String}
    osm_feature_id::Union{Missing, String}
    ga_guid::Union{Missing, String}
    lon::Float64
    lat::Float64
    ring_lons::Vector{Float64}
    ring_lats::Vector{Float64}
    state::Union{Missing, String}
    kind::String
    voltages::Vector{Float64}
end

_Node(id, name, osm_feature_id, ga_guid, lon, lat, ring_lons, ring_lats, state, kind) =
    _Node(id, name, osm_feature_id, ga_guid, lon, lat, ring_lons, ring_lats, state, kind, Float64[])

"""
    _SubstationIndex(nodes::Vector{_Node}, ids = eachindex(nodes))

Spatial index over substation nodes: rings are indexed over their bounding box, nodes without a
ring at their point.

# Arguments
- `nodes`: node vector; later additions to it are not indexed.
- `ids`: positions of `nodes` to index.

# Fields
- `nodes`: the node vector.
- `grid`: items are positions in `nodes`.
"""
struct _SubstationIndex
    nodes::Vector{_Node}
    grid::_GridIndex{Int}
end

function _SubstationIndex(nodes::Vector{_Node}, ids = eachindex(nodes))
    grid = _GridIndex{Int}()
    for i in ids
        n = nodes[i]
        if length(n.ring_lons) >= 3
            _insert_bbox!(grid, i, n.ring_lons, n.ring_lats)
        else
            _insert_point!(grid, i, n.lon, n.lat)
        end
    end
    return _SubstationIndex(nodes, grid)
end

"""
    _nearest_node(index::_SubstationIndex, lon, lat; ring_km, point_km, accept = i -> true) -> Tuple{Int, Float64}

Nearest indexed substation to a point. A substation with a ring counts when the point is within
`ring_km` of the ring (zero inside); one without a ring counts when within `point_km`.

# Arguments
- `index`: the substation index.
- `lon`, `lat`: query point in degrees.
- `ring_km`: tolerance around rings.
- `point_km`: tolerance around point substations.
- `accept`: predicate on node positions; others are skipped.

# Returns
- `Tuple{Int, Float64}` of the node position and its distance in km; `(0, Inf)` when none.
"""
function _nearest_node(
        index::_SubstationIndex, lon::Real, lat::Real; ring_km::Real, point_km::Real,
        accept = i -> true,
    )::Tuple{Int, Float64}
    best = Inf
    best_i = 0
    for i in _candidates(index.grid, lon, lat, max(ring_km, point_km))
        accept(i) || continue
        n = index.nodes[i]
        has_ring = length(n.ring_lons) >= 3
        d = has_ring ? _point_ring_distance_km(lon, lat, n.ring_lons, n.ring_lats) :
            _haversine_km(lon, lat, n.lon, n.lat)
        d <= (has_ring ? ring_km : point_km) && d < best && ((best, best_i) = (d, i))
    end
    return (best_i, best)
end

"""
    _read_substation_nodes(frame::DataFrame) -> Vector{_Node}

Substation nodes from `OSM_SUBSTATION` rows, with their tagged voltages; `substation=converter`
gives kind `converter`.

# Arguments
- `frame`: the `OSM_SUBSTATION` rows.

# Returns
- `Vector{_Node}` with ids from the OSM feature ids.
"""
function _read_substation_nodes(frame::DataFrame)::Vector{_Node}
    nodes = _Node[]
    nrow(frame) == 0 && return nodes
    cols = Dict(
        c => _raw_column(frame, c) for c in
            ("feature_id", "name", "substation", "voltage", "lon", "lat", "ring_lons", "ring_lats", "state")
    )
    for r in 1:nrow(frame)
        lon = _number(cols["lon"][r])
        lat = _number(cols["lat"][r])
        (isnan(lon) || isnan(lat)) && continue
        id = String(cols["feature_id"][r])
        kind = lowercase(coalesce(_text(cols["substation"][r]), "")) == "converter" ?
            "converter" : "substation"
        rl = _float_list(cols["ring_lons"][r])
        ra = _float_list(cols["ring_lats"][r])
        length(rl) == length(ra) || (rl = Float64[]; ra = Float64[])
        push!(
            nodes,
            _Node(
                id, _text(cols["name"][r]), id, missing, lon, lat, rl, ra, _text(cols["state"][r]),
                kind, _parse_voltages(cols["voltage"][r]),
            ),
        )
    end
    return nodes
end

"""
    _read_ga_nodes(frame::DataFrame) -> Vector{_Node}

Point nodes from `GA_SUBSTATION` rows, with ids `G<ga_guid>`.

# Arguments
- `frame`: the `GA_SUBSTATION` rows.

# Returns
- `Vector{_Node}`.
"""
function _read_ga_nodes(frame::DataFrame)::Vector{_Node}
    nodes = _Node[]
    nrow(frame) == 0 && return nodes
    for r in 1:nrow(frame)
        lon = _number(frame.lon[r])
        lat = _number(frame.lat[r])
        (isnan(lon) || isnan(lat)) && continue
        guid = String(frame.ga_guid[r])
        push!(
            nodes,
            _Node(
                "G" * guid, _text(frame.name[r]), missing, guid, lon, lat, Float64[], Float64[],
                _text(frame.state[r]), "substation",
            ),
        )
    end
    return nodes
end

"""
    _conflate_ga_substations!(nodes, index, ga_nodes) -> Vector{_Node}

Match GA substations to OSM ones within 1 km. A matched OSM substation takes the GA guid, and the
GA name when it has none. GA substations with no OSM substation nearby are returned as candidate
endpoints for GA-only lines.

# Arguments
- `nodes`: OSM substation nodes, modified in place.
- `index`: spatial index over `nodes`.
- `ga_nodes`: GA substation nodes.

# Returns
- `Vector{_Node}` of unmatched GA substations.
"""
function _conflate_ga_substations!(
        nodes::Vector{_Node}, index::_SubstationIndex, ga_nodes::Vector{_Node}
    )::Vector{_Node}
    unmatched = _Node[]
    for g in ga_nodes
        i = _nearest_node(index, g.lon, g.lat; ring_km = _GRID_SNAP_GA_KM, point_km = _GRID_SNAP_GA_KM)[1]
        if i == 0
            push!(unmatched, g)
        else
            ismissing(nodes[i].ga_guid) && (nodes[i].ga_guid = g.ga_guid)
            ismissing(nodes[i].name) && (nodes[i].name = g.name)
        end
    end
    return unmatched
end

# ── Splitting ────────────────────────────────────────────────────────────────────────────────

mutable struct _Seg
    a::Int
    b::Int
    voltage_kv::Float64
    circuits::Int
    is_cable::Bool
    is_dc::Bool
    length_km::Float64
    name::Union{Missing, String}
    osm_ids::Vector{Int64}
    ga_guid::Union{Missing, String}
    source::String
    voltage_source::String
    alive::Bool
end

"""
    _shared_node_ids(ways) -> Set{Int64}

OSM node ids used by two or more distinct ways and ending at least one of them: the electrical
joints between ways. A node that every way using it passes through is a shared tower or a
crossing, not a joint. The entries of one way that carries several voltages count once.

# Arguments
- `ways`: parsed ways.

# Returns
- `Set{Int64}` of shared node ids.
"""
function _shared_node_ids(ways::Vector{_Way})::Set{Int64}
    counts = Dict{Int64, Int}()
    ends = Set{Int64}()
    seen = Set{Int64}()
    for way in ways
        way.osm_id in seen && continue
        push!(seen, way.osm_id)
        push!(ends, first(way.node_ids), last(way.node_ids))
        for id in unique(way.node_ids)
            counts[id] = get(counts, id, 0) + 1
        end
    end
    return Set(id for (id, n) in counts if n >= 2 && id in ends)
end

"""
    _join_way_ends!(ways, index) -> Int

Give a way end that no other way shares, and that lies in no substation, the OSM node id of the
nearest vertex within 50 m of another way of the same voltage and AC/DC kind, so that the end joins
that way as a junction. Mappers often stop a line beside another instead of on its node.

# Arguments
- `ways`: parsed ways, their `node_ids` modified in place.
- `index`: substation index.

# Returns
- `Int` number of way ends joined.
"""
function _join_way_ends!(ways::Vector{_Way}, index::_SubstationIndex)::Int
    shared = _shared_node_ids(ways)
    cell = _GRID_JOIN_END_KM / 111.0
    key(lon, lat) = (floor(Int, lon / cell), floor(Int, lat / cell))
    buckets = Dict{Tuple{Int, Int}, Vector{Tuple{Int, Int}}}()
    for (w, way) in enumerate(ways), i in eachindex(way.lons)
        push!(get!(buckets, key(way.lons[i], way.lats[i]), Tuple{Int, Int}[]), (w, i))
    end
    joined = 0
    for way in ways, i in unique((1, length(way.lons)))
        way.node_ids[i] in shared && continue
        lon, lat = way.lons[i], way.lats[i]
        _nearest_node(index, lon, lat; ring_km = _GRID_RING_BUFFER_KM, point_km = _GRID_POINT_RADIUS_KM)[1] == 0 || continue
        kx, ky = key(lon, lat)
        best = (_GRID_JOIN_END_KM, Int64(0))
        for dx in -1:1, dy in -1:1, (w, j) in get(buckets, (kx + dx, ky + dy), Tuple{Int, Int}[])
            other = ways[w]
            (other.osm_id == way.osm_id || other.voltage_kv != way.voltage_kv || other.is_dc != way.is_dc) && continue
            d = _haversine_km(lon, lat, other.lons[j], other.lats[j])
            d <= best[1] && (best = (d, other.node_ids[j]))
        end
        best[2] == 0 && continue
        way.node_ids[i] = best[2]
        joined += 1
    end
    return joined
end

"""
    _passes_through(node, kv) -> Bool

Whether a line of `kv` kilovolts that crosses the substation `node` is taken to serve it. A
substation with a `voltage` tag qualifies when the tag lists `kv`. An untagged one qualifies when
`kv` is at least 110 and its name says it is a switching station, switchyard, terminal station,
STS or TS. Converters never qualify.

# Arguments
- `node`: substation node.
- `kv`: line voltage in kV.

# Returns
- `Bool`.
"""
function _passes_through(node::_Node, kv::Float64)::Bool
    node.kind == "substation" || return false
    isempty(node.voltages) || return kv in node.voltages
    return kv >= _GRID_PASS_MIN_KV && !ismissing(node.name) && occursin(_PASS_NAME, node.name)
end

"""
    _add_pass_through_vertices!(nodes, ways, index) -> Tuple{Dict{Tuple{Int, Int}, Int}, Int}

Add a vertex to every AC way that passes within 150 m of a substation ring (inside it, or beside
it) without a vertex there, when [`_passes_through`](@ref) says the way's voltage serves the
substation. The vertex goes on the way at the point nearest the substation centre among those
within reach, and is returned as a forced label so that [`_label_vertices!`](@ref) cuts the way
there. A substation that a way of the same voltage already touches, at a vertex within 50 m of its
ring, is left to the ordinary labelling, so a line beside a station that other lines of its voltage
serve is not made a tee. A point within 200 m of either end of the way is not cut, and a way end
within 100 m of the ring joins the substation, only on ways of 500 m or more, so short ways between
neighbouring substations are left alone. A point that the ordinary labelling already gives to another
substation is not taken.

# Arguments
- `nodes`: substation nodes.
- `ways`: parsed ways, their vertices extended in place.
- `index`: substation index.

# Returns
- `Tuple` of the forced labels, keyed by way position and vertex position, and the number of
  distinct substations that received one.
"""
function _add_pass_through_vertices!(
        nodes::Vector{_Node}, ways::Vector{_Way}, index::_SubstationIndex
    )::Tuple{Dict{Tuple{Int, Int}, Int}, Int}
    forced = Dict{Tuple{Int, Int}, Int}()
    served = Set{Int}()
    reached = Set{Tuple{Int, Float64}}()
    for way in ways, i in eachindex(way.lons)
        s = first(
            _nearest_node(
                index, way.lons[i], way.lats[i]; ring_km = _GRID_RING_BUFFER_KM, point_km = _GRID_POINT_RADIUS_KM,
            )
        )
        s == 0 || push!(reached, (s, way.voltage_kv))
    end
    synthetic = Int64(0)
    for (w, way) in enumerate(ways)
        way.is_dc && continue
        n = length(way.lons)
        n >= 2 || continue
        kv = way.voltage_kv
        # Samples every ~50 m: (lon, lat, previous original vertex, whether it is that vertex, km from the start).
        samples = Tuple{Float64, Float64, Int, Bool, Float64}[]
        along = 0.0
        for i in 1:(n - 1)
            len = _haversine_km(way.lons[i], way.lats[i], way.lons[i + 1], way.lats[i + 1])
            m = max(1, ceil(Int, len / _GRID_PASS_STEP_KM))
            for j in 0:(m - 1)
                t = j / m
                push!(
                    samples,
                    (
                        way.lons[i] + t * (way.lons[i + 1] - way.lons[i]),
                        way.lats[i] + t * (way.lats[i + 1] - way.lats[i]), i, j == 0, along + t * len,
                    ),
                )
            end
            along += len
        end
        best = Dict{Int, Tuple{Float64, Int}}()
        for (k, (lon, lat, _, _, at_km)) in enumerate(samples)
            (at_km < _GRID_PASS_END_KM || along - at_km < _GRID_PASS_END_KM) && continue
            for s in _candidates(index.grid, lon, lat, _GRID_PASS_KM)
                _passes_through(nodes[s], kv) || continue
                nd = nodes[s]
                length(nd.ring_lons) >= 3 || continue
                _point_ring_distance_km(lon, lat, nd.ring_lons, nd.ring_lats) <= _GRID_PASS_KM || continue
                d = _haversine_km(lon, lat, nd.lon, nd.lat)
                d < get(best, s, (Inf, 0))[1] && (best[s] = (d, k))
            end
        end
        free(lon, lat, s) = _nearest_node(
            index, lon, lat; ring_km = _GRID_RING_BUFFER_KM, point_km = _GRID_POINT_RADIUS_KM
        )[1] in (0, s)
        inserts = Dict(
            k => s for (s, (_, k)) in best if !((s, kv) in reached) && free(samples[k][1], samples[k][2], s)
        )
        # A way end 50 to 100 m from the ring is the way's own connection to the substation.
        end_at = Dict{Int, Int}()
        if along >= _GRID_PASS_WAY_KM
            for i in (1, n)
                dmin = _GRID_PASS_END_REACH_KM
                for s in _candidates(index.grid, way.lons[i], way.lats[i], dmin)
                    nd = nodes[s]
                    (_passes_through(nd, kv) && length(nd.ring_lons) >= 3 && !((s, kv) in reached)) || continue
                    free(way.lons[i], way.lats[i], s) || continue
                    d = _point_ring_distance_km(way.lons[i], way.lats[i], nd.ring_lons, nd.ring_lats)
                    d <= dmin && ((dmin, end_at[i]) = (d, s))
                end
            end
        end
        (isempty(inserts) && isempty(end_at)) && continue
        lons = Float64[]
        lats = Float64[]
        ids = Int64[]
        for (k, (lon, lat, i, orig, _)) in enumerate(samples)
            (orig || haskey(inserts, k)) || continue
            push!(lons, lon)
            push!(lats, lat)
            push!(ids, orig ? way.node_ids[i] : (synthetic -= 1))
            haskey(inserts, k) && (forced[(w, length(lons))] = inserts[k])
        end
        push!(lons, way.lons[n])
        push!(lats, way.lats[n])
        push!(ids, way.node_ids[n])
        way.lons = lons
        way.lats = lats
        way.node_ids = ids
        for (i, s) in end_at
            forced[(w, i == 1 ? 1 : length(lons))] = s
        end
        for (_, s) in inserts
            push!(served, s)
        end
        for (_, s) in end_at
            push!(served, s)
        end
    end
    return (forced, length(served))
end

"""
    _label_vertices!(nodes, ways, index) -> Vector{Vector{Int}}

Assign each way vertex to a node: a substation (within 50 m of its ring, or 100 m of a point
substation) or a junction (a way end, or an OSM node shared by two ways that ends one of them,
outside any substation). A way end goes to the nearest substation; an interior vertex only to one
that operates at the way's voltage, by its `voltage` tag or because a way of that voltage ends in
it, so a line passing over a lower-voltage substation is not cut there. Junction nodes are
appended to `nodes` with id `J<osm node id>`.

# Arguments
- `nodes`: node vector, extended with junctions.
- `ways`: parsed ways.
- `index`: substation index.
- `forced`: vertex labels from [`_add_pass_through_vertices!`](@ref), taken as given.

# Returns
- `Vector{Vector{Int}}` of node positions per vertex, zero for a plain interior vertex.
"""
function _label_vertices!(
        nodes::Vector{_Node}, ways::Vector{_Way}, index::_SubstationIndex,
        forced::AbstractDict = Dict{Tuple{Int, Int}, Int}(),
    )::Vector{Vector{Int}}
    shared = _shared_node_ids(ways)
    near(lon, lat; accept = i -> true) = first(
        _nearest_node(
            index, lon, lat;
            ring_km = _GRID_RING_BUFFER_KM, point_km = _GRID_POINT_RADIUS_KM, accept,
        )
    )
    ending = Set{Tuple{Int, Float64}}()
    for way in ways, i in (1, length(way.lons))
        s = near(way.lons[i], way.lats[i])
        s == 0 || push!(ending, (s, way.voltage_kv))
    end
    junctions = Dict{Int64, Int}()
    labels = Vector{Vector{Int}}(undef, length(ways))
    for (w, way) in enumerate(ways)
        n = length(way.lons)
        lab = zeros(Int, n)
        kv = way.voltage_kv
        operates(s) = kv in nodes[s].voltages || (s, kv) in ending
        for i in 1:n
            s = get(forced, (w, i), 0)
            s == 0 && (
                s = i == 1 || i == n ? near(way.lons[i], way.lats[i]) :
                    near(way.lons[i], way.lats[i]; accept = operates)
            )
            if s != 0
                lab[i] = s
            elseif i == 1 || i == n || way.node_ids[i] in shared
                lab[i] = get!(junctions, way.node_ids[i]) do
                    push!(
                        nodes,
                        _Node(
                            "J$(way.node_ids[i])", missing, missing, missing, way.lons[i],
                            way.lats[i], Float64[], Float64[], way.state, "junction",
                        ),
                    )
                    return length(nodes)
                end
            end
        end
        labels[w] = lab
    end
    return labels
end

"""
    _split_ways(ways, labels, nodes) -> Tuple{Vector{_Seg}, Int}

Cut every way at its labelled vertices into segments between nodes. Segments that start and
end at the same node (inside one substation, or a loop) are removed. A substation that a way of
several circuits passes through, rather than ends at, takes one circuit in and out; the others
bypass it between the nearest way ends or junctions on either side (a double-circuit line of
which one circuit enters a terminal station on its route).

# Arguments
- `ways`: parsed ways.
- `labels`: vertex labels from [`_label_vertices!`](@ref).
- `nodes`: node vector, for the kind of each label.

# Returns
- `Tuple` of the segments with geodesic lengths and the number of bypasses added.
"""
function _split_ways(ways::Vector{_Way}, labels::Vector{Vector{Int}}, nodes::Vector{_Node})::Tuple{Vector{_Seg}, Int}
    segs = _Seg[]
    bypasses = 0
    seg(way, a, b, i, j, circuits) = _Seg(
        a, b, way.voltage_kv, circuits, way.is_cable, way.is_dc,
        _polyline_length_km(view(way.lons, i:j), view(way.lats, i:j)), way.name, [way.osm_id],
        way.ga_guid, "OSM", way.voltage_source, true,
    )
    for (w, way) in enumerate(ways)
        lab = labels[w]
        # Stops: runs of vertices with one label, as (first vertex, last vertex, label).
        stops = Tuple{Int, Int, Int}[]
        for i in eachindex(lab)
            lab[i] == 0 && continue
            if !isempty(stops) && last(stops[end]) == lab[i]
                stops[end] = (stops[end][1], i, lab[i])
            else
                push!(stops, (i, i, lab[i]))
            end
        end
        n = length(stops)
        passes(k) = way.circuits >= 2 && !way.is_dc && 1 < k < n && nodes[stops[k][3]].kind != "junction"
        for k in 1:(n - 1)
            circuits = passes(k) || passes(k + 1) ? 1 : way.circuits
            push!(segs, seg(way, stops[k][3], stops[k + 1][3], stops[k][2], stops[k + 1][1], circuits))
        end
        k = 1
        while k < n
            m = k + 1
            while m < n && passes(m)
                m += 1
            end
            if m > k + 1 && stops[k][3] != stops[m][3]
                push!(segs, seg(way, stops[k][3], stops[m][3], stops[k][2], stops[m][1], way.circuits - 1))
                bypasses += 1
            end
            k = m
        end
    end
    return (segs, bypasses)
end

"""
    _incident_segments(segs) -> Dict{Int, Vector{Int}}

Live segment positions touching each node.

# Arguments
- `segs`: segments.

# Returns
- `Dict` from node position to the positions of its live segments.
"""
function _incident_segments(segs::Vector{_Seg})::Dict{Int, Vector{Int}}
    adj = Dict{Int, Vector{Int}}()
    for (s, seg) in enumerate(segs)
        seg.alive || continue
        push!(get!(adj, seg.a, Int[]), s)
        push!(get!(adj, seg.b, Int[]), s)
    end
    return adj
end

"""
    _splice_segments!(segs, adj, n, s1, s2)

Join segment `s2` onto segment `s1` across node `n`: `s1` runs between their far ends with the
summed length, the merged OSM ids and `s2`'s name when it has none, and `s2` dies. A loop left
from a node to itself dies too. `adj` is updated.

# Arguments
- `segs`: segments, modified in place.
- `adj`: live segment positions per node, from [`_incident_segments`](@ref).
- `n`: node position shared by the two segments.
- `s1`, `s2`: positions of the segments in `segs`.

# Returns
- `nothing`.
"""
function _splice_segments!(segs::Vector{_Seg}, adj::Dict{Int, Vector{Int}}, n::Int, s1::Int, s2::Int)
    seg1 = segs[s1]
    seg2 = segs[s2]
    x = seg1.a == n ? seg1.b : seg1.a
    y = seg2.a == n ? seg2.b : seg2.a
    seg1.a = x
    seg1.b = y
    seg1.length_km += seg2.length_km
    seg1.osm_ids = unique(vcat(seg1.osm_ids, seg2.osm_ids))
    ismissing(seg1.name) && (seg1.name = seg2.name)
    seg2.alive = false
    delete!(adj, n)
    if x == y
        seg1.alive = false
        filter!(!in((s1, s2)), adj[x])
    else
        replace!(adj[y], s2 => s1)
    end
    return nothing
end

"""
    _contract_degree2!(segs, nodes) -> Tuple{Int, Int}

Remove junctions of degree two between segments of the same voltage, cable flag and AC/DC kind,
adding the lengths and merging the OSM ids. Every circuit passes through such a junction, so
different circuit counts on its two sides are a mapping gap (a span where OSM draws fewer or more
ways than the line carries); the merged segment takes the count of the longer side.

# Arguments
- `segs`: segments, modified in place.
- `nodes`: node vector.

# Returns
- `Tuple` of the numbers of junctions contracted and of those whose circuit counts differed.
"""
function _contract_degree2!(segs::Vector{_Seg}, nodes::Vector{_Node})::Tuple{Int, Int}
    adj = _incident_segments(segs)
    queue = sort!([n for (n, inc) in adj if nodes[n].kind == "junction" && length(inc) == 2])
    contracted = 0
    mismatched = 0
    for n in queue
        inc = get(adj, n, Int[])
        length(inc) == 2 || continue
        s1, s2 = inc
        seg1 = segs[s1]
        seg2 = segs[s2]
        (
            s1 != s2 && seg1.voltage_kv == seg2.voltage_kv &&
                seg1.is_cable == seg2.is_cable && seg1.is_dc == seg2.is_dc
        ) || continue
        if seg1.circuits != seg2.circuits
            mismatched += 1
            seg2.length_km > seg1.length_km && (seg1.circuits = seg2.circuits)
        end
        _splice_segments!(segs, adj, n, s1, s2)
        contracted += 1
    end
    return (contracted, mismatched)
end

"""
    _split_shared_tower_junctions!(segs, nodes) -> Int

Separate the circuits that meet at a junction where two AC segments join a third carrying exactly
their summed circuits to a substation: lines that share towers into a substation, not a tee. Each
branch becomes its own segment to that substation, over its length plus the shared section's.

# Arguments
- `segs`: segments, modified in place.
- `nodes`: node vector.

# Returns
- `Int` number of junctions separated.
"""
function _split_shared_tower_junctions!(segs::Vector{_Seg}, nodes::Vector{_Node})::Int
    adj = _incident_segments(segs)
    split = 0
    for n in sort!(collect(keys(adj)))
        nodes[n].kind == "junction" || continue
        inc = adj[n]
        length(inc) == 3 || continue
        group = segs[inc]
        all(g -> !g.is_dc && g.a != g.b && g.voltage_kv == group[1].voltage_kv && g.is_cable == group[1].is_cable, group) || continue
        k = findfirst(g -> 2 * g.circuits == sum(h -> h.circuits, group), group)
        isnothing(k) && continue
        trunk = group[k]
        far = trunk.a == n ? trunk.b : trunk.a
        nodes[far].kind == "junction" && continue
        for (i, g) in enumerate(group)
            i == k && continue
            g.a == n ? (g.a = far) : (g.b = far)
            g.length_km += trunk.length_km
            g.osm_ids = unique(vcat(g.osm_ids, trunk.osm_ids))
            ismissing(g.name) && (g.name = trunk.name)
        end
        trunk.alive = false
        adj = _incident_segments(segs)
        split += 1
    end
    return split
end

"""
    _merge_parallel!(segs) -> Int

Merge live AC segments between the same two nodes, of the same voltage and cable kind and with
lengths within 20% of each other, into one segment carrying their summed circuits. OSM maps the
circuits of a shared-tower line as separate ways glued at every tower.

# Arguments
- `segs`: segments, modified in place.

# Returns
- `Int` number of segments merged away.
"""
function _merge_parallel!(segs::Vector{_Seg})::Int
    groups = Dict{Tuple{Int, Int, Float64, Bool}, Vector{Int}}()
    for (s, seg) in enumerate(segs)
        (seg.alive && !seg.is_dc && seg.a != seg.b) || continue
        push!(get!(groups, (min(seg.a, seg.b), max(seg.a, seg.b), seg.voltage_kv, seg.is_cable), Int[]), s)
    end
    merged = 0
    for members in values(groups)
        length(members) >= 2 || continue
        keep = first(members)
        for s in members[2:end]
            k = segs[keep]
            o = segs[s]
            max(k.length_km, o.length_km) <= _GRID_PARALLEL_LENGTH_RATIO * min(k.length_km, o.length_km) || continue
            total = k.circuits + o.circuits
            k.length_km = (k.length_km * k.circuits + o.length_km * o.circuits) / total
            k.circuits = total
            k.osm_ids = unique(vcat(k.osm_ids, o.osm_ids))
            ismissing(k.name) && (k.name = o.name)
            o.alive = false
            merged += 1
        end
    end
    return merged
end

# Nodes touched by a live AC segment.
function _ac_nodes(segs::Vector{_Seg})::Set{Int}
    return Set{Int}(n for s in segs if s.alive && !s.is_dc for n in (s.a, s.b))
end

"""
    _attach_dc_ends!(segs, nodes) -> Int

Move each DC link end at a node that no AC segment touches (a converter station mapped apart from
the substation it feeds) to the nearest node with AC segments within 2 km, so the link injects
into the AC network.

# Arguments
- `segs`: segments, modified in place.
- `nodes`: node vector.

# Returns
- `Int` number of DC ends moved.
"""
function _attach_dc_ends!(segs::Vector{_Seg}, nodes::Vector{_Node})::Int
    ac = _ac_nodes(segs)
    moved = 0
    for s in segs
        (s.alive && s.is_dc) || continue
        for end_ in (:a, :b)
            n = getfield(s, end_)
            n in ac && continue
            best, best_km = 0, Inf
            for m in ac
                d = _haversine_km(nodes[n].lon, nodes[n].lat, nodes[m].lon, nodes[m].lat)
                d < best_km && ((best, best_km) = (m, d))
            end
            if best != 0 && best_km <= _GRID_DC_ATTACH_KM
                setfield!(s, end_, best)
                moved += 1
            end
        end
    end
    return moved
end

"""
    _contract_dc_chains!(segs) -> Int

Merge DC segments that meet at a node touched by no AC segment and by exactly two DC segments
(overhead, submarine and land sections of one link), whatever their voltage, circuits or cable
flag. The merged segment takes the highest voltage, the highest circuit count, the summed
length, the concatenated OSM ids and the first name found; it is a cable when any section is.

# Arguments
- `segs`: segments, modified in place.

# Returns
- `Int` number of nodes contracted.
"""
function _contract_dc_chains!(segs::Vector{_Seg})::Int
    adj = _incident_segments(segs)
    ac_nodes = _ac_nodes(segs)
    contracted = 0
    for n in sort!([n for (n, inc) in adj if !(n in ac_nodes) && length(inc) == 2])
        inc = get(adj, n, Int[])
        length(inc) == 2 || continue
        s1, s2 = inc
        s1 != s2 || continue
        seg1 = segs[s1]
        seg2 = segs[s2]
        (seg1.is_dc && seg2.is_dc) || continue
        seg1.voltage_kv = max(seg1.voltage_kv, seg2.voltage_kv)
        seg1.circuits = max(seg1.circuits, seg2.circuits)
        seg1.is_cable |= seg2.is_cable
        _splice_segments!(segs, adj, n, s1, s2)
        contracted += 1
    end
    return contracted
end

"""
    _snap_dangling!(segs, nodes, index) -> Tuple{Int, Int}

Move each degree-one junction onto the nearest substation within 500 m. Segments left with both
ends on one substation are removed; ends with no substation in range stay as junctions.

# Arguments
- `segs`: segments, modified in place.
- `nodes`: node vector.
- `index`: substation index.

# Returns
- `Tuple` of the numbers of ends snapped and left unresolved.
"""
function _snap_dangling!(
        segs::Vector{_Seg}, nodes::Vector{_Node}, index::_SubstationIndex
    )::Tuple{Int, Int}
    adj = _incident_segments(segs)
    snapped = 0
    unresolved = 0
    for n in sort!([n for (n, inc) in adj if nodes[n].kind == "junction" && length(inc) == 1])
        target = _nearest_node(
            index, nodes[n].lon, nodes[n].lat;
            ring_km = _GRID_SNAP_DANGLING_KM, point_km = _GRID_SNAP_DANGLING_KM,
        )[1]
        if target == 0
            unresolved += 1
            continue
        end
        seg = segs[only(adj[n])]
        seg.a == n && (seg.a = target)
        seg.b == n && (seg.b = target)
        seg.a == seg.b && (seg.alive = false)
        snapped += 1
    end
    return (snapped, unresolved)
end

"""
    _ac_ga_lines(ga_lines::DataFrame, index::_SubstationIndex) -> DataFrame

The GA lines that are not HVDC links: GA tags some links (Murraylink) as AC lines, so a line named
after a known link, or with an end within 1 km of a converter station, is removed.

# Arguments
- `ga_lines`: the `GA_LINE` rows.
- `index`: substation index over the OSM substations.

# Returns
- `DataFrame` of the remaining rows.
"""
function _ac_ga_lines(ga_lines::DataFrame, index::_SubstationIndex)::DataFrame
    nrow(ga_lines) == 0 && return ga_lines
    keep = map(1:nrow(ga_lines)) do r
        _is_dc_way(missing, ga_lines.name[r]) && return false
        lo = _float_list(ga_lines.lons[r])
        la = _float_list(ga_lines.lats[r])
        isempty(lo) && return true
        return !any(((lo[1], la[1]), (lo[end], la[end]))) do (lon, lat)
            _nearest_node(
                index, lon, lat; ring_km = _GRID_SNAP_GA_KM, point_km = _GRID_SNAP_GA_KM,
                accept = i -> index.nodes[i].kind == "converter",
            )[1] != 0
        end
    end
    return ga_lines[keep, :]
end

"""
    _add_ga_lines!(segs, nodes, ways, index, ga_lines, ga_only) -> Tuple{Int, Int}

Add GA lines of at least 220 kV that OSM lines cover over less than 40% of their length within
200 m. Each end snaps to the nearest OSM substation within 1 km, else to an unmatched GA
substation within 1 km (appended to `nodes`); a line with an unresolved end, or an end at a
converter station, or an end at an OSM substation whose voltage tag excludes the line's voltage, is
dropped. GA's underground class becomes a cable.

# Arguments
- `segs`: segments, extended in place.
- `nodes`: node vector, extended with GA-only substations.
- `ways`: parsed OSM ways, used as the coverage reference.
- `index`: substation index over the OSM substations.
- `ga_lines`: the `GA_LINE` rows.
- `ga_only`: GA substations with no OSM match.

# Returns
- `Tuple` of the numbers of GA lines added and dropped.
"""
function _add_ga_lines!(
        segs::Vector{_Seg}, nodes::Vector{_Node}, ways::Vector{_Way},
        index::_SubstationIndex, ga_lines::DataFrame, ga_only::Vector{_Node}
    )::Tuple{Int, Int}
    nrow(ga_lines) == 0 && return (0, 0)
    seen = Set{Int64}()
    keep = [w for w in ways if !(w.osm_id in seen) && (push!(seen, w.osm_id); true)]
    osm_index = _PolylineIndex([w.lons for w in keep], [w.lats for w in keep])
    ga_index = _SubstationIndex(ga_only)
    promoted = Dict{Int, Int}()
    added = 0
    dropped = 0
    for r in 1:nrow(ga_lines)
        kv = _number(ga_lines.capacitykv[r])
        lo = _float_list(ga_lines.lons[r])
        la = _float_list(ga_lines.lats[r])
        (length(lo) >= 2 && length(lo) == length(la) && kv >= _GRID_GA_ADD_MIN_KV) || continue
        sl, sa = _sample_polyline(lo, la, _GRID_VERTEX_STEP_KM)
        _coverage_fraction(sl, sa, osm_index, _GRID_COVER_RADIUS_KM) < _GRID_GA_ADD_COVER || continue
        ends = map(((lo[1], la[1]), (lo[end], la[end]))) do (lon, lat)
            i = _nearest_node(index, lon, lat; ring_km = _GRID_SNAP_GA_KM, point_km = _GRID_SNAP_GA_KM)[1]
            i != 0 && return i
            j = _nearest_node(ga_index, lon, lat; ring_km = _GRID_SNAP_GA_KM, point_km = _GRID_SNAP_GA_KM)[1]
            j == 0 && return 0
            return get!(promoted, j) do
                push!(nodes, ga_only[j])
                return length(nodes)
            end
        end
        # An OSM substation whose voltage tag excludes the GA voltage marks a GA voltage error (Kurri to Telarah).
        tagged_otherwise(e) = !isempty(nodes[e].voltages) && !(kv in nodes[e].voltages)
        if 0 in ends || ends[1] == ends[2] || any(e -> nodes[e].kind == "converter" || tagged_otherwise(e), ends)
            dropped += 1
            continue
        end
        is_cable = lowercase(coalesce(_text(ga_lines.class[r]), "")) == "underground"
        push!(
            segs,
            _Seg(
                ends[1], ends[2], kv, 1, is_cable, false, _polyline_length_km(lo, la),
                _text(ga_lines.name[r]), Int64[], string(ga_lines.ga_guid[r]), "GA", "GA", true,
            ),
        )
        added += 1
    end
    return (added, dropped)
end

# ── Buses, branches and components ───────────────────────────────────────────────────────────

_kv_label(kv::Real) = isinteger(kv) ? string(Int(kv)) : string(kv)

_region_of(state) = ismissing(state) ? missing : get(_STATE_REGION, uppercase(String(state)), missing)

"""
    _bus_keys(nodes, segs) -> Tuple

One bus per (node, voltage) over the live AC segments, sorted by node id and voltage. A DC end
attaches to the highest-voltage AC bus of its node, or gets a bus at the DC voltage when the node
has none.

# Arguments
- `nodes`: node vector.
- `segs`: live segments.

# Returns
- `Tuple` of the sorted `(node, kv)` keys, a dictionary from key to position, and a dictionary
  from node to its AC voltages.
"""
function _bus_keys(nodes::Vector{_Node}, segs::Vector{_Seg})
    ac = Dict{Int, Set{Float64}}()
    for s in segs
        s.is_dc && continue
        push!(get!(ac, s.a, Set{Float64}()), s.voltage_kv)
        push!(get!(ac, s.b, Set{Float64}()), s.voltage_kv)
    end
    keys = Set{Tuple{Int, Float64}}()
    for (n, kvs) in ac, kv in kvs
        push!(keys, (n, kv))
    end
    for s in segs
        s.is_dc || continue
        for n in (s.a, s.b)
            haskey(ac, n) || push!(keys, (n, s.voltage_kv))
        end
    end
    sorted = sort!(collect(keys); by = k -> (nodes[k[1]].id, k[2]))
    index = Dict(k => i for (i, k) in enumerate(sorted))
    return (sorted, index, Dict(n => sort!(collect(kvs); rev = true) for (n, kvs) in ac))
end

"""
    _bus_of(index, ac, node, seg) -> Int

Position of the bus a segment end uses at `node`.

# Arguments
- `index`: bus key to position.
- `ac`: AC voltages per node, descending.
- `node`: node position.
- `seg`: the segment.

# Returns
- `Int` bus position.
"""
function _bus_of(index, ac, node::Int, seg::_Seg)::Int
    seg.is_dc || return index[(node, seg.voltage_kv)]
    return haskey(ac, node) ? index[(node, first(ac[node]))] : index[(node, seg.voltage_kv)]
end

"""
    _UnionFind(n)

Disjoint-set forest over `1:n` with path halving.

# Fields
- `parent`: parent pointers.
"""
struct _UnionFind
    parent::Vector{Int}
end

_UnionFind(n::Integer) = _UnionFind(collect(1:n))

function _find!(uf::_UnionFind, x::Int)::Int
    while uf.parent[x] != x
        uf.parent[x] = uf.parent[uf.parent[x]]
        x = uf.parent[x]
    end
    return x
end

function _union!(uf::_UnionFind, a::Int, b::Int)
    ra = _find!(uf, a)
    rb = _find!(uf, b)
    ra == rb || (uf.parent[max(ra, rb)] = min(ra, rb))
    return nothing
end

"""
    _largest_component(n_buses, edges) -> Tuple{Vector{Bool}, Int}

Connected components over bus pairs, keeping the one with the most buses (the lowest-numbered
on a tie).

# Arguments
- `n_buses`: number of buses.
- `edges`: bus position pairs from lines, transformers and DC links.

# Returns
- `Tuple` of a keep mask and the number of components.
"""
function _largest_component(n_buses::Int, edges)::Tuple{Vector{Bool}, Int}
    n_buses == 0 && return (Bool[], 0)
    uf = _UnionFind(n_buses)
    for (a, b) in edges
        _union!(uf, a, b)
    end
    roots = [_find!(uf, i) for i in 1:n_buses]
    sizes = Dict{Int, Int}()
    for r in roots
        sizes[r] = get(sizes, r, 0) + 1
    end
    best = first(sort!(collect(sizes); by = p -> (-p.second, p.first))).first
    return (roots .== best, length(sizes))
end

"""
    _dc_interconnector(name) -> Union{Missing, String}

NEM interconnector id of a known DC link by case-insensitive name match.

# Arguments
- `name`: link name, or `missing`.

# Returns
- `String` id, or `missing` when the name is unknown.
"""
function _dc_interconnector(name)::Union{Missing, String}
    ismissing(name) && return missing
    lowered = lowercase(String(name))
    for (key, id) in _KNOWN_DC_LINKS
        occursin(key, lowered) && return id
    end
    return missing
end

# ── Writing ──────────────────────────────────────────────────────────────────────────────────

const _SQL_JULIA_TYPES = Dict(
    "VARCHAR" => Union{Missing, String}, "DOUBLE" => Union{Missing, Float64},
    "INTEGER" => Union{Missing, Int32}, "BOOLEAN" => Union{Missing, Bool},
    "BIGINT[]" => Union{Missing, String}, "DATE" => Union{Missing, Date},
)

# DuckDB.jl cannot register list-typed DataFrame columns: lists travel as text and are cast.
_list_text(v) = "[" * join(v, ",") * "]"

"""
    _write_grid_table!(con, table, frame)

Write `frame` as `table` with `CREATE OR REPLACE TABLE`, casting each column to its type in the
contract schema so that list and integer columns have the exact DuckDB types. List columns
are staged as text (`[1,2]`), since the DuckDB.jl frame registration has no list support.

# Arguments
- `con`: open DuckDB database.
- `table`: a key of the network schema table.
- `frame`: rows to write.

# Returns
- `nothing`.
"""
function _write_grid_table!(con::DuckDB.DB, table::AbstractString, frame::DataFrame)
    schema = _NETWORK_SCHEMAS[table]
    projection = join(("CAST(\"$c\" AS $t) AS \"$c\"" for (c, t) in schema), ", ")
    staged = copy(frame)
    for (c, t) in schema
        endswith(t, "[]") && (staged[!, c] = _list_text.(staged[!, c]))
        # Empty or all-missing columns infer as Any, Missing or Union{}, which DuckDB.jl rejects.
        (eltype(staged[!, c]) === Any || eltype(staged[!, c]) <: Missing) && (staged[!, c] = Vector{_SQL_JULIA_TYPES[t]}(staged[!, c]))
    end
    DuckDB.register_data_frame(con, staged, "_grid_stage")
    try
        DuckDB.execute(
            con, "CREATE OR REPLACE TABLE $table AS SELECT $projection FROM _grid_stage"
        )
    finally
        DuckDB.unregister_table(con, "_grid_stage")
    end
    return nothing
end

"""
    _build_network!(con::DuckDB.DB; min_voltage_kv = 66.0, resistance_scale = RESISTANCE_SCALE) -> Nothing

Build the nodal network from the raw grid tables in `con`: read `OSM_LINE`, `OSM_SUBSTATION`,
`GA_LINE` and `GA_SUBSTATION` (the GA tables may be absent or empty) and write `NETWORK_SUBSTATION`,
`NETWORK_BUS`, `NETWORK_LINE`, `NETWORK_TRANSFORMER`, `NETWORK_DCLINK` and
`NETWORK_BUILD_REPORT`, replacing any existing copies. Way ends beside another way of their voltage
join it, lines are split at substations and junctions, parallel segments between the same two nodes
merge into one with their circuits summed, degree-two junctions are contracted, dangling ends are snapped, GA lines that OSM does
not cover are added, and only the largest connected component is kept. Line and transformer
parameters and DC link ratings are textbook placeholders (see `_line_parameters`); a DC link's
`rating_mw` is `circuits * voltage_kv`.

# Arguments
- `con`: open DuckDB database holding the raw tables.
- `min_voltage_kv`: lines below this voltage are dropped.
- `resistance_scale`: factor per resistance class applied to the placeholder resistances, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `nothing`.
"""
function _build_network!(
        con::DuckDB.DB; min_voltage_kv::Real = 66.0, resistance_scale::AbstractDict = RESISTANCE_SCALE,
    )
    min_kv = Float64(min_voltage_kv)
    osm_lines = _read_raw_table(con, "OSM_LINE")
    ga_lines = _read_raw_table(con, "GA_LINE")
    report = Tuple{String, Float64, String}[]
    metric!(name, value, note = "") = push!(report, (name, Float64(value), note))

    nodes = _read_substation_nodes(_read_raw_table(con, "OSM_SUBSTATION"))
    index = _SubstationIndex(nodes)
    ga_lines = _ac_ga_lines(ga_lines, index)
    ways, without_voltage = _parse_osm_lines(osm_lines)
    metric!("osm_lines_read", nrow(osm_lines))
    metric!("lines_without_voltage", without_voltage)
    metric!("voltage_filled_from_ga", _fill_voltages!(ways, ga_lines))
    n_no_voltage = count(w -> isnan(w.voltage_kv), ways)
    metric!("lines_dropped_no_voltage", n_no_voltage, "no voltage tag and no GA line covering it")
    filter!(w -> w.voltage_kv >= min_kv, ways)
    metric!("min_voltage_kv", min_kv)

    ga_only = _conflate_ga_substations!(
        nodes, index, _read_ga_nodes(_read_raw_table(con, "GA_SUBSTATION"))
    )
    metric!("way_ends_joined", _join_way_ends!(ways, index), "way end moved onto a same-voltage way within 50 m")
    forced, n_passed = _add_pass_through_vertices!(nodes, ways, index)
    metric!("substations_passed_through", n_passed, "substations given a bus by a line that passes through or beside their polygon without a vertex")
    metric!("pass_through_vertices", length(forced), "line vertices added at those substations")
    labels = _label_vertices!(nodes, ways, index, forced)
    segs, bypasses = _split_ways(ways, labels, nodes)
    metric!("substations_bypassed", bypasses, "multi-circuit way passing a substation: one circuit enters, the rest bypass it")
    mismatched = last(_contract_degree2!(segs, nodes))
    merged = 0
    separated = 0
    while true
        m = _merge_parallel!(segs)
        merged += m
        contracted, mis = _contract_degree2!(segs, nodes)
        mismatched += mis
        t = _split_shared_tower_junctions!(segs, nodes)
        separated += t
        m + contracted + t > 0 || break
    end
    metric!("parallel_segments_merged", merged, "circuits of shared-tower ways merged into one segment")
    metric!("shared_tower_junctions_separated", separated, "two lines sharing towers into a substation, joined by OSM where they meet")
    metric!("circuit_gaps_bridged", mismatched, "degree-two junction between different circuit counts; the longer side's kept")
    snapped, unresolved = _snap_dangling!(segs, nodes, index)
    metric!("dangling_ends_snapped", snapped)
    metric!("dangling_ends_unresolved", unresolved)
    added, dropped = _add_ga_lines!(segs, nodes, ways, index, ga_lines, ga_only)
    metric!("ga_lines_added", added)
    metric!("ga_lines_dropped", dropped, "GA line with an end beyond 1 km of a substation, at a converter, or at a substation tagged another voltage")
    _contract_dc_chains!(segs)
    metric!("dc_ends_attached", _attach_dc_ends!(segs, nodes), "DC link end moved to an AC substation within 2 km")
    _fill_junction_states!(nodes, segs)

    _write_network!(con, nodes, filter(s -> s.alive, segs), report, metric!; resistance_scale)
    return nothing
end

"""
    _fill_junction_states!(nodes, segs)

Give a node without a state the state of an adjacent node that has one.

# Arguments
- `nodes`: node vector, modified in place.
- `segs`: segments.

# Returns
- `nothing`.
"""
function _fill_junction_states!(nodes::Vector{_Node}, segs::Vector{_Seg})
    for s in segs
        s.alive || continue
        a = nodes[s.a]
        b = nodes[s.b]
        ismissing(a.state) && (a.state = b.state)
        ismissing(b.state) && (b.state = a.state)
    end
    return nothing
end

"""
    _write_network!(con, nodes, segs, report, metric!; resistance_scale)

Create the buses, branches and DC links of the live segments, keep the largest connected
component, number the buses densely and write the network tables and the build report.

# Arguments
- `con`: open DuckDB database.
- `nodes`: node vector.
- `segs`: live segments.
- `report`: report rows collected so far.
- `metric!`: function appending a report row.
- `resistance_scale`: factor per resistance class, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `nothing`.
"""
function _write_network!(
        con::DuckDB.DB, nodes, segs, report, metric!; resistance_scale::AbstractDict = RESISTANCE_SCALE,
    )
    bus_keys, bus_index, ac = _bus_keys(nodes, segs)
    ac_segs = sort!(
        [s for s in segs if !s.is_dc];
        by = s -> (
            bus_index[(s.a, s.voltage_kv)], bus_index[(s.b, s.voltage_kv)], s.voltage_kv,
            isempty(s.osm_ids) ? 0 : minimum(s.osm_ids),
        ),
    )
    dc_segs = [s for s in segs if s.is_dc]
    rating_at = Dict{Int, Float64}()
    line_params = map(ac_segs) do s
        p = _line_parameters(s.voltage_kv, s.length_km, s.circuits, s.is_cable; resistance_scale)
        for n in (s.a, s.b)
            b = bus_index[(n, s.voltage_kv)]
            rating_at[b] = max(get(rating_at, b, 0.0), p.rating_mva)
        end
        return p
    end

    transformers = NamedTuple[]
    for n in sort!(collect(keys(ac)); by = n -> nodes[n].id), i in 1:(length(ac[n]) - 1)
        hi = bus_index[(n, ac[n][i])]
        lo = bus_index[(n, ac[n][i + 1])]
        push!(
            transformers,
            (
                from = hi, to = lo, primary = ac[n][i], secondary = ac[n][i + 1],
                p = _transformer_parameters(ac[n][i], ac[n][i + 1], get(rating_at, lo, 0.0); resistance_scale),
            ),
        )
    end
    dc_ends = [(_bus_of(bus_index, ac, s.a, s), _bus_of(bus_index, ac, s.b, s)) for s in dc_segs]

    edges = vcat(
        [(bus_index[(s.a, s.voltage_kv)], bus_index[(s.b, s.voltage_kv)]) for s in ac_segs],
        [(t.from, t.to) for t in transformers], dc_ends,
    )
    keep, n_components = _largest_component(length(bus_keys), edges)
    metric!("components_dropped", max(n_components - 1, 0))
    metric!("buses_dropped", count(!, keep))
    final = zeros(Int, length(bus_keys))
    final[keep] .= 1:count(keep)

    ac_kept = [i for i in eachindex(ac_segs) if keep[bus_index[(ac_segs[i].a, ac_segs[i].voltage_kv)]]]
    kept_buses = [k for (i, k) in enumerate(bus_keys) if keep[i]]
    kept_nodes = sort!(unique([k[1] for k in kept_buses]); by = n -> nodes[n].id)

    substation = DataFrame(
        substation_id = [nodes[n].id for n in kept_nodes],
        name = [nodes[n].name for n in kept_nodes],
        osm_feature_id = [nodes[n].osm_feature_id for n in kept_nodes],
        ga_guid = [nodes[n].ga_guid for n in kept_nodes],
        lon = [nodes[n].lon for n in kept_nodes],
        lat = [nodes[n].lat for n in kept_nodes],
        state = [nodes[n].state for n in kept_nodes],
        region = [_region_of(nodes[n].state) for n in kept_nodes],
        kind = [nodes[n].kind for n in kept_nodes],
    )
    bus = DataFrame(
        bus_id = collect(1:length(kept_buses)),
        bus_name = ["$(nodes[n].id)_$(_kv_label(kv))kV" for (n, kv) in kept_buses],
        substation_id = [nodes[n].id for (n, _) in kept_buses],
        voltage_kv = [kv for (_, kv) in kept_buses],
        lon = [nodes[n].lon for (n, _) in kept_buses],
        lat = [nodes[n].lat for (n, _) in kept_buses],
        state = [nodes[n].state for (n, _) in kept_buses],
        region = [_region_of(nodes[n].state) for (n, _) in kept_buses],
        synchronous_area = [
            nodes[n].state isa String && uppercase(nodes[n].state) == "TAS" ? "TASMANIA" : "MAINLAND"
                for (n, _) in kept_buses
        ],
    )
    lines = DataFrame(
        line_id = ["L$(i)" for i in eachindex(ac_kept)],
        name = [ac_segs[i].name for i in ac_kept],
        from_bus = [final[bus_index[(ac_segs[i].a, ac_segs[i].voltage_kv)]] for i in ac_kept],
        to_bus = [final[bus_index[(ac_segs[i].b, ac_segs[i].voltage_kv)]] for i in ac_kept],
        voltage_kv = [ac_segs[i].voltage_kv for i in ac_kept],
        length_km = [ac_segs[i].length_km for i in ac_kept],
        circuits = [ac_segs[i].circuits for i in ac_kept],
        is_cable = [ac_segs[i].is_cable for i in ac_kept],
        r_pu = [line_params[i].r_pu for i in ac_kept],
        x_pu = [line_params[i].x_pu for i in ac_kept],
        b_pu = [line_params[i].b_pu for i in ac_kept],
        rating_mva = [line_params[i].rating_mva for i in ac_kept],
        source = [ac_segs[i].source for i in ac_kept],
        osm_ids = [ac_segs[i].osm_ids for i in ac_kept],
        ga_guid = [ac_segs[i].ga_guid for i in ac_kept],
        voltage_source = [ac_segs[i].voltage_source for i in ac_kept],
        circuits_source = [ac_segs[i].source for i in ac_kept],
        rating_source = fill("INFERRED", length(ac_kept)),
        in_service_from = fill(missing, length(ac_kept)),
    )
    tx = [t for t in transformers if keep[t.from]]
    transformer = DataFrame(
        transformer_id = ["T$(i)" for i in eachindex(tx)],
        from_bus = [final[t.from] for t in tx],
        to_bus = [final[t.to] for t in tx],
        primary_kv = [t.primary for t in tx],
        secondary_kv = [t.secondary for t in tx],
        r_pu = [t.p.r_pu for t in tx],
        x_pu = [t.p.x_pu for t in tx],
        rating_mva = [t.p.rating_mva for t in tx],
        source = fill("INFERRED", length(tx)),
        units = [t.p.units for t in tx],
        rating_source = fill("INFERRED", length(tx)),
    )
    dc_kept = [i for i in eachindex(dc_segs) if keep[dc_ends[i][1]]]
    dclink = DataFrame(
        dclink_id = ["DC$(i)" for i in eachindex(dc_kept)],
        name = [dc_segs[i].name for i in dc_kept],
        from_bus = [final[dc_ends[i][1]] for i in dc_kept],
        to_bus = [final[dc_ends[i][2]] for i in dc_kept],
        voltage_kv = [dc_segs[i].voltage_kv for i in dc_kept],
        length_km = [dc_segs[i].length_km for i in dc_kept],
        interconnector_id = [_dc_interconnector(dc_segs[i].name) for i in dc_kept],
        rating_mw = [dc_segs[i].circuits * dc_segs[i].voltage_kv * 1.0 for i in dc_kept],
        osm_ids = [dc_segs[i].osm_ids for i in dc_kept],
    )

    metric!("buses", nrow(bus))
    metric!("lines", nrow(lines))
    metric!("transformers", nrow(transformer))
    metric!("dclinks", nrow(dclink))
    for kv in sort!(unique(lines.voltage_kv); rev = true)
        rows = lines[lines.voltage_kv .== kv, :]
        metric!("circuit_km_$(_kv_label(kv))", sum(rows.circuits .* rows.length_km), "circuits times km")
    end
    report_frame = DataFrame(
        metric = [r[1] for r in report], value = [r[2] for r in report], note = [r[3] for r in report]
    )

    _write_grid_table!(con, "NETWORK_SUBSTATION", substation)
    _write_grid_table!(con, "NETWORK_BUS", bus)
    _write_grid_table!(con, "NETWORK_LINE", lines)
    _write_grid_table!(con, "NETWORK_TRANSFORMER", transformer)
    _write_grid_table!(con, "NETWORK_DCLINK", dclink)
    _write_grid_table!(con, "NETWORK_BUILD_REPORT", report_frame)
    return nothing
end
