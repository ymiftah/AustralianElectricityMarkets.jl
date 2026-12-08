# Candidate buses lie within this distance of a unit's facility coordinates.
const UNIT_BUS_MAX_DISTANCE_KM = 15.0

# A match is accepted when its score reaches this value; weights of distance, name and voltage below.
const UNIT_BUS_ACCEPT_SCORE = 0.4
const _UNIT_BUS_WEIGHTS = (distance = 0.5, name = 0.3, voltage = 0.2)

# Share of the distance weight a candidate earns when the unit is located by its station postcode only.
const UNIT_BUS_POSTCODE_DISTANCE_CREDIT = 0.5

# Score deducted from a bus at a line tee, so that a nearby named substation is preferred.
const UNIT_BUS_TEE_PENALTY = 0.1

# Least name similarity for a substation to stand for a connection point's location name, and its largest
# distance from the located units of that connection point.
const UNIT_BUS_CP_NAME_MIN = 0.5
const UNIT_BUS_CP_MAX_DISTANCE_KM = 80.0

# Largest distance from a unit's placed bus to a bus at its connection voltage, when it sits below that voltage:
# along the network first, else in a straight line.
const UNIT_BUS_CP_VOLTAGE_MAX_KM = 60.0

# A bus reached along the network wins over the nearest one in a straight line when its path is at most this much
# longer than the straight-line distance (a long walk over the low-voltage network is not the unit's connection).
const UNIT_BUS_CP_DETOUR_KM = 10.0

# Largest distance from the located units of a TNI to a substation standing for it by a neighbouring TNI's name.
const UNIT_BUS_CP_PREFIX_MAX_KM = 60.0

# Words that carry no identity in a station or substation name.
const _NAME_STOPWORDS = Set(
    [
        "power", "station", "wind", "farm", "solar", "terminal", "substation", "ss", "ts", "zone", "battery", "bess",
        "the", "of", "and", "hydro", "park", "energy", "project", "stage", "transmission", "switching", "switchyard",
        "zs", "sts", "bsp", "bulk", "supply", "ausnet", "transgrid", "powerlink", "electranet", "tasnetworks",
    ]
)

# Great-circle distance in kilometres between two longitude/latitude points in degrees.
function _haversine_km(lon1, lat1, lon2, lat2)
    φ1, φ2 = deg2rad(lat1), deg2rad(lat2)
    a = sin((φ2 - φ1) / 2)^2 + cos(φ1) * cos(φ2) * sin(deg2rad(lon2 - lon1) / 2)^2
    return 2 * 6371.0088 * asin(min(1.0, sqrt(a)))
end

_name_tokens(name) = ismissing(name) || isnothing(name) ? String[] :
    [t for t in split(lowercase(replace(String(name), r"[^A-Za-z0-9]+" => " "))) if !(t in _NAME_STOPWORDS)]

_trigrams(text) = Set(text[i:(i + 2)] for i in 1:(length(text) - 2))

_jaccard(a, b) = isempty(a) || isempty(b) ? 0.0 : length(a ∩ b) / length(a ∪ b)

# Similarity in [0, 1] of two names: the larger of the Jaccard indices of their word sets and of their
# letter trigrams, ignoring generic words such as "power station".
function _name_similarity(a, b)::Float64
    ta, tb = _name_tokens(a), _name_tokens(b)
    (isempty(ta) || isempty(tb)) && return 0.0
    ja = _jaccard(Set(ta), Set(tb))
    ca, cb = join(ta), join(tb)
    jt = length(ca) < 3 || length(cb) < 3 ? 0.0 : _jaccard(_trigrams(ca), _trigrams(cb))
    return max(ja, jt)
end

# Similarity in [0, 1] of two voltages in kV: the ratio of the smaller to the larger.
_voltage_similarity(a, b) = min(a, b) / max(a, b)

# Number of branches (lines, transformers and DC links) at each bus id.
function _bus_degrees(lines, transformers, dclinks)::Dict{Int, Int}
    degrees = Dict{Int, Int}()
    for df in (lines, transformers, dclinks), column in (:from_bus, :to_bus), b in df[!, column]
        degrees[b] = get(degrees, b, 0) + 1
    end
    return degrees
end

# The highest-voltage, then best-connected bus among the rows of `buses`.
function _main_bus(buses, degrees)
    best = argmax(i -> (buses.voltage_kv[i], get(degrees, buses.bus_id[i], 0), -buses.bus_id[i]), 1:nrow(buses))
    return buses.bus_name[best]
end

# `DUID => facility_code` pairs of a `DUID,facility_code,note` CSV; a missing file gives none.
function _read_duid_facility_crosswalk(path::AbstractString)::Dict{String, String}
    isfile(path) || return Dict{String, String}()
    rows = CSV.read(path, DataFrame; types = Dict(:DUID => String, :facility_code => String), stringtype = String)
    return Dict{String, String}(zip(rows.DUID, rows.facility_code))
end

# A DUID that OpenElectricity does not list takes its crosswalk facility, else the facility whose code is its
# MMS STATIONID, with that facility's location; facilities absent from the snapshot are skipped.
function _attach_unlisted_duids!(facility_of, facility_at, facility_point, units::DataFrame, crosswalk)
    stations = hasproperty(units, :STATIONID) ? units.STATIONID : fill(missing, nrow(units))
    for (duid, station) in zip(String.(units.DUID), stations)
        haskey(facility_of, duid) && continue
        code = get(crosswalk, duid, ismissing(station) ? "" : String(station))
        haskey(facility_point, code) || continue
        facility_of[duid] = code
        facility_at[duid] = facility_point[code]
    end
    return
end

# Connection point of each unit from a marginal loss factor CSV (`kind`, `name`, `kv`, `duid`,
# `connection_point_id`, `tni`): its TNI, location names, whether they are the TNI's own load location
# (`exact`) rather than those of neighbouring codes, whether they come from the three-character prefix rule
# (`prefix`), and the connection voltage. Prefix names that share a word with the unit's station name replace
# the others; `_tni_buses` later names a TNI by its first unit.
function _unit_connection_points(path::AbstractString, units::DataFrame)
    out = Dict{String, @NamedTuple{tni::String, names::Vector{String}, exact::Bool, prefix::Bool, kv::Union{Missing, Float64}}}()
    isfile(path) || return out
    cps = CSV.read(path, DataFrame; types = String, stringtype = String)
    _kv(text) = ismissing(text) ? missing : something(tryparse(Float64, first(split(text, "/"))), missing)
    load_name = Dict(r.tni => r.name for r in eachrow(cps) if r.kind == "load")
    # TNIs sharing their first three characters usually sit at one site, named by one of their load locations.
    prefix_names = Dict{String, Vector{String}}()
    for tni in sort!(collect(keys(load_name)))
        push!(get!(prefix_names, first(tni, 3), String[]), load_name[tni])
    end
    units_cp = filter(r -> r.kind != "load", cps)
    by_cp = Dict(r.connection_point_id => r for r in eachrow(units_cp) if !ismissing(r.connection_point_id))
    by_duid = Dict(r.duid => r for r in eachrow(units_cp) if !ismissing(r.duid))
    known_tni = Set(cps.tni)
    tni_kv = Dict(r.tni => _kv(r.kv) for r in eachrow(units_cp))
    cpid = hasproperty(units, :CONNECTIONPOINTID) ? units.CONNECTIONPOINTID : fill(missing, nrow(units))
    stationname = hasproperty(units, :STATIONNAME) ? units.STATIONNAME : fill(missing, nrow(units))
    for (duid, cp, station) in zip(String.(units.DUID), cpid, stationname)
        cp = ismissing(cp) ? "" : String(cp)
        row = get(by_cp, cp, get(by_duid, duid, nothing))
        # A connection point the report does not list usually starts with its TNI.
        tni = isnothing(row) ? (length(cp) >= 4 && first(cp, 4) in known_tni ? first(cp, 4) : "") : row.tni
        isempty(tni) && continue
        kv = isnothing(row) ? get(tni_kv, tni, missing) : _kv(row.kv)
        exact = haskey(load_name, tni)
        prefix = !exact && !haskey(load_name, first(cp, 4))
        names = exact ? [load_name[tni]] : !prefix ? [load_name[first(cp, 4)]] : unique(get(prefix_names, first(tni, 3), String[]))
        if prefix
            words = _name_tokens(station)
            same = [n for n in names if !isdisjoint(words, _name_tokens(n))]
            isempty(same) || (names = same)
        end
        out[duid] = (; tni, names, exact, prefix, kv)
    end
    return out
end

function _read_unit_bus_overrides(path::AbstractString, bus_names)
    isfile(path) || return Dict{String, String}()
    overrides = CSV.read(path, DataFrame; types = Dict(:DUID => String, :bus_name => String), stringtype = String)
    unknown = [b for b in overrides.bus_name if !(b in bus_names)]
    isempty(unknown) || throw(ArgumentError("$path names buses that are not in the grid: $(join(first(unknown, 5), ", "))"))
    return Dict{String, String}(zip(overrides.DUID, overrides.bus_name))
end

# TNI -> bus name from a `tni,bus_name,note` CSV, keeping the buses present in `bus_names`.
function _read_tni_sites(path::AbstractString, bus_names)
    isfile(path) || return Dict{String, String}()
    sites = CSV.read(path, DataFrame; types = Dict(:tni => String, :bus_name => String), stringtype = String)
    return Dict{String, String}(t => b for (t, b) in zip(sites.tni, sites.bus_name) if b in bus_names)
end

"""
    unit_bus_map(db::AEMDB, units::DataFrame; snapshot = nothing, overrides = DEFAULT_UNIT_BUS_OVERRIDES,
        crosswalk = DEFAULT_DUID_FACILITY_CROSSWALK, connection_points = DEFAULT_CONNECTION_POINTS,
        tni_sites = DEFAULT_TNI_SITES)::DataFrame

Assigns each unit of `units` to a bus of the grid cache, in order:

1. A DUID listed in the `overrides` CSV takes its bus, and so do the other units of its connection point (TNI).
2. A unit whose TNI has a load location in the `connection_points` CSV goes to the substation of its region
   whose name best matches that location (similarity at least $UNIT_BUS_CP_NAME_MIN, within
   $(Int(UNIT_BUS_CP_MAX_DISTANCE_KM)) km of the TNI's located units), at the bus closest to the connection voltage.
3. Otherwise the candidates are the buses within $(Int(UNIT_BUS_MAX_DISTANCE_KM)) km of the unit's
   OpenElectricity plant boundary (distance zero inside it), else of its OpenElectricity coordinates, else of
   its station `POSTCODE` area when the substation shares a word or trigram with the station name. They score
   `0.5` distance (linear to zero at the limit; half credit for a postcode), `0.3` name similarity of the
   station or TNI name with the substation name (Jaccard index of words or letter trigrams) and `0.2` voltage
   match with the connection voltage, else `VOLTLEVEL` (weights renormalised without one), less
   $UNIT_BUS_TEE_PENALTY for a bus at a line tee. The best candidate wins when it scores at least
   $UNIT_BUS_ACCEPT_SCORE.
4. A unit still unplaced goes to the substation matching a load location of a neighbouring TNI code (same
   first three characters, or its connection point's first four), as in step 2. Of the names borrowed by the
   first three characters, those sharing a word with the station name are kept when any do, and the substation
   must lie within $(Int(UNIT_BUS_CP_PREFIX_MAX_KM)) km of the TNI's located units.
5. Any other unit goes to the highest-voltage, best-connected bus of its region; one warning reports how many.
6. A unit placed by steps 2 to 4 on a bus more than 10% below its connection voltage (the low-voltage side of
   its own collector or step-up substation) moves to a bus within 10% of that voltage: at the same
   substation, else the first such bus reached along the lines and transformers within
   $(Int(UNIT_BUS_CP_VOLTAGE_MAX_KM)) km when that path is at most $(Int(UNIT_BUS_CP_DETOUR_KM)) km longer than the
   straight-line distance to the nearest such bus, else that nearest bus within $(Int(UNIT_BUS_CP_VOLTAGE_MAX_KM)) km.

A DUID that OpenElectricity does not list takes the facility named for it in the `crosswalk` CSV, else the
facility whose code is its `STATIONID`, else that of a unit at the same connection point, else at the same
station.

# Arguments
- `db::AEMDB`: an `AEMDB` connection.
- `units::DataFrame`: units as returned by [`read_units`](@ref); `DUID` and `REGIONID` are required and
  `STATIONNAME`, `VOLTLEVEL`, `POSTCODE`, `CONNECTIONPOINTID` and `STATIONID` are used when present.
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `overrides::AbstractString`: path of a `DUID,bus_name,note` CSV; a missing file means no overrides.
- `crosswalk::AbstractString`: path of a `DUID,facility_code,note` CSV naming the OpenElectricity facility
  of DUIDs it codes differently; a missing file means none.
- `connection_points::AbstractString`: path of a CSV of AEMO marginal loss factor connection points
  (`region`, `kind` of `load`, `generation` or `bdu`, `name`, `kv`, `duid`, `connection_point_id`, `tni`);
  a missing file means none.
- `tni_sites::AbstractString`: path of a `tni,bus_name,note` CSV giving the bus of TNIs that have no load
  location; a missing file means none, and a row whose bus is not in the grid is ignored. It sets
  `connection_bus_name` only.

# Returns
A `DataFrame` with one row per `DUID`: `DUID`, `bus_name`, `score`, `method` (`"override"`,
`"connection_point"`, `"boundary"`, `"matched"`, `"postcode"`, `"connection_voltage"` or `"fallback"`) and
`connection_bus_name`, the bus of the unit's connection point (TNI): its bus in `tni_sites`, else located as
in step 2 from the TNI's own load location or, failing that, those of its code's first three characters (the
substation), else `bus_name`. A unit on its own line to a shared substation
injects at `bus_name`; AEMO's loss factors refer to `connection_bus_name`.
"""
function unit_bus_map(
        db::AEMDB, units::DataFrame; snapshot::Union{Nothing, Date} = nothing,
        overrides::AbstractString = DEFAULT_UNIT_BUS_OVERRIDES,
        crosswalk::AbstractString = DEFAULT_DUID_FACILITY_CROSSWALK,
        connection_points::AbstractString = DEFAULT_CONNECTION_POINTS,
        tni_sites::AbstractString = DEFAULT_TNI_SITES,
    )::DataFrame
    buses = read_grid_buses(db; snapshot)
    isempty(buses) && throw(ArgumentError("the grid cache has no buses"))
    substations = read_grid_substations(db; snapshot)
    facilities = read_grid_facilities(db; snapshot)
    lines, transformers = read_grid_lines(db; snapshot), read_grid_transformers(db; snapshot)
    degrees = _bus_degrees(lines, transformers, read_grid_dclinks(db; snapshot))
    forced = _read_unit_bus_overrides(overrides, Set(buses.bus_name))
    sites = _read_tni_sites(tni_sites, Set(buses.bus_name))
    substation_names = Dict(zip(substations.substation_id, substations.name))
    facility_at = Dict{String, Tuple{Float64, Float64}}()
    facility_of = Dict{String, String}()
    facility_point = Dict{String, Tuple{Float64, Float64}}()
    for r in eachrow(facilities)
        ismissing(r.unit_code) || ismissing(r.facility_code) || get!(facility_of, String(r.unit_code), String(r.facility_code))
        (ismissing(r.lon) || ismissing(r.lat)) && continue
        point = (Float64(r.lon), Float64(r.lat))
        ismissing(r.unit_code) || get!(facility_at, String(r.unit_code), point)
        ismissing(r.facility_code) || get!(facility_point, String(r.facility_code), point)
    end
    _attach_unlisted_duids!(facility_of, facility_at, facility_point, units, _read_duid_facility_crosswalk(crosswalk))
    _borrow_sibling_coordinates!(facility_at, units)
    _borrow_sibling_coordinates!(facility_of, units)
    near_facility = Dict{String, Vector{Tuple{Int, Float64}}}()
    for r in eachrow(Readers._read_grid_facility_buses(db; snapshot))
        push!(get!(near_facility, String(r.facility_code), Tuple{Int, Float64}[]), (Int(r.bus_id), Float64(r.distance_km)))
    end
    near_postcode = Dict{String, Vector{Tuple{Int, Float64}}}()
    for r in eachrow(Readers._read_grid_postcode_buses(db; snapshot))
        push!(get!(near_postcode, String(r.postcode), Tuple{Int, Float64}[]), (Int(r.bus_id), Float64(r.distance_km)))
    end
    bus_row = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    junctions = Set(substations.substation_id[coalesce.(substations.kind, "") .== "junction"])
    at_tee = Set(b.bus_id for b in eachrow(buses) if b.substation_id in junctions)
    postcode = hasproperty(units, :POSTCODE) ? units.POSTCODE : fill(missing, nrow(units))
    by_region = Dict(String(only(unique(g.region))) => g for g in groupby(buses, :region))
    stationname = hasproperty(units, :STATIONNAME) ? units.STATIONNAME : fill(missing, nrow(units))
    voltlevel = hasproperty(units, :VOLTLEVEL) ? units.VOLTLEVEL : fill(missing, nrow(units))
    connection = _unit_connection_points(connection_points, units)
    # Candidate buses of each unit: bus id => (score, tie-break key), and how the unit was located.
    candidates = Dict{String, Dict{Int, Tuple{Float64, Tuple{Float64, Float64, Int}}}}()
    located_by = Dict{String, String}()
    order = String[]
    region_of = Dict{String, String}()
    for (duid, region, station, volt, code) in zip(units.DUID, units.REGIONID, stationname, voltlevel, postcode)
        duid = String(duid)
        haskey(region_of, duid) && continue
        push!(order, duid)
        region_of[duid] = String(coalesce(region, ""))
        haskey(forced, duid) && continue
        cp = get(connection, duid, nothing)
        names = isnothing(cp) ? (station,) : (station, cp.names...)
        kv = isnothing(cp) || ismissing(cp.kv) ? volt : cp.kv
        scored = Dict{Int, Tuple{Float64, Tuple{Float64, Float64, Int}}}()
        consider(b, d; credit = 1.0, tiebreak = -b.bus_id) = begin
            score = _unit_bus_score(
                d, names, get(substation_names, b.substation_id, missing), kv, b.voltage_kv;
                distance_credit = credit, tee = b.bus_id in at_tee,
            )
            scored[b.bus_id] = (score, (score, b.voltage_kv, tiebreak))
        end
        if haskey(near_facility, get(facility_of, duid, ""))
            # The plant boundary reaches the farm's own switchyard even when its centre is far from it.
            located_by[duid] = "boundary"
            for (bus_id, d) in near_facility[facility_of[duid]]
                consider(buses[bus_row[bus_id], :], d)
            end
            if haskey(facility_at, duid) && maximum(first, values(scored); init = -Inf) < UNIT_BUS_ACCEPT_SCORE
                # A boundary with no acceptable bus may be a mislinked plant: fall back to the facility point.
                located_by[duid] = "matched"
                lon, lat = facility_at[duid]
                for b in eachrow(buses)
                    d = _haversine_km(lon, lat, b.lon, b.lat)
                    d <= UNIT_BUS_MAX_DISTANCE_KM && !haskey(scored, b.bus_id) && consider(b, d)
                end
            end
        elseif haskey(facility_at, duid)
            located_by[duid] = "matched"
            lon, lat = facility_at[duid]
            # Market regions do not follow state borders (Murray is in NSW but VIC1), so every bus is a candidate.
            for b in eachrow(buses)
                d = _haversine_km(lon, lat, b.lon, b.lat)
                d <= UNIT_BUS_MAX_DISTANCE_KM && consider(b, d)
            end
        elseif haskey(near_postcode, _postcode_key(code))
            located_by[duid] = "postcode"
            for (bus_id, d) in near_postcode[_postcode_key(code)]
                b = buses[bus_row[bus_id], :]
                # Station postcodes are often a head-office address, so the name must corroborate the area.
                _name_similarity(station, get(substation_names, b.substation_id, missing)) > 0 || continue
                consider(b, d; credit = UNIT_BUS_POSTCODE_DISTANCE_CREDIT, tiebreak = get(degrees, b.bus_id, 0))
            end
        end
        candidates[duid] = scored
    end
    tni_bus = _tni_buses(connection, region_of, facility_at, buses, by_region, substation_names, degrees)
    # An override fixes the bus of its unit's whole connection point.
    bus_id_of = Dict(zip(buses.bus_name, buses.bus_id))
    forced_tni = Set{String}()
    for (duid, bus_name) in forced
        cp = get(connection, duid, nothing)
        isnothing(cp) && continue
        tni_bus[cp.tni] = (bus_id_of[bus_name], 1.0)
        push!(forced_tni, cp.tni)
    end
    rows = NamedTuple{(:DUID, :bus_name, :score, :method), Tuple{String, String, Float64, String}}[]
    for duid in order
        if haskey(forced, duid)
            push!(rows, (; DUID = duid, bus_name = forced[duid], score = 1.0, method = "override"))
            continue
        end
        cp = get(connection, duid, nothing)
        own_bus, own_score = 0, -Inf
        scored = get(candidates, duid, nothing)
        if !isnothing(scored) && !isempty(scored)
            own_bus = argmax(k -> scored[k][2], collect(keys(scored)))
            own_score = scored[own_bus][1]
        end
        # A TNI's own load location places its units; a neighbouring code's name only places otherwise unplaced ones.
        if !isnothing(cp) && haskey(tni_bus, cp.tni) && (cp.exact || cp.tni in forced_tni || own_score < UNIT_BUS_ACCEPT_SCORE)
            bus_id, score = tni_bus[cp.tni]
            push!(rows, (; DUID = duid, bus_name = buses.bus_name[bus_row[bus_id]], score, method = "connection_point"))
            continue
        end
        if own_score >= UNIT_BUS_ACCEPT_SCORE
            push!(rows, (; DUID = duid, bus_name = buses.bus_name[bus_row[own_bus]], score = own_score, method = located_by[duid]))
            continue
        end
        regional = get(by_region, region_of[duid], buses)
        push!(rows, (; DUID = duid, bus_name = _main_bus(regional, degrees), score = 0.0, method = "fallback"))
    end
    _raise_to_connection_voltage!(rows, connection, buses, forced_tni, _network_edges(lines, transformers, buses))
    result = DataFrame(rows)
    # The bus of the unit's TNI: its listed site, else its own load location, else one sharing its code's prefix.
    result.connection_bus_name = map(result.DUID, result.bus_name) do duid, bus_name
        cp = get(connection, duid, nothing)
        isnothing(cp) && return bus_name
        haskey(sites, cp.tni) && return sites[cp.tni]
        return haskey(tni_bus, cp.tni) ? buses.bus_name[bus_row[first(tni_bus[cp.tni])]] : bus_name
    end
    nfallback = count(==("fallback"), result.method)
    nfallback > 0 && @warn "unit_bus_map: $nfallback of $(nrow(result)) unit(s) have no bus within $(UNIT_BUS_MAX_DISTANCE_KM) km that clears the acceptance score and sit on their region's main bus"
    return result
end

# `(from_bus_id, to_bus_id, km)` of each line (its length, else the straight-line distance) and transformer (0 km).
function _network_edges(lines, transformers, buses)
    at = Dict(zip(buses.bus_id, 1:nrow(buses)))
    edges = Tuple{Int, Int, Float64}[]
    for r in eachrow(lines)
        (haskey(at, r.from_bus) && haskey(at, r.to_bus)) || continue
        i, j = at[r.from_bus], at[r.to_bus]
        km = coalesce(r.length_km, _haversine_km(buses.lon[i], buses.lat[i], buses.lon[j], buses.lat[j]))
        push!(edges, (Int(r.from_bus), Int(r.to_bus), Float64(km)))
    end
    for r in eachrow(transformers)
        (haskey(at, r.from_bus) && haskey(at, r.to_bus)) && push!(edges, (Int(r.from_bus), Int(r.to_bus), 0.0))
    end
    return edges
end

# Dijkstra over `adjacency` (bus row => (bus row, km) pairs) from `source`: the first bus row satisfying
# `accept` within `limit` km of path length and that length, or `nothing`.
function _first_along_network(adjacency, source::Int, accept, limit)
    dist = Dict(source => 0.0)
    frontier = Set([source])
    done = Set{Int}()
    while !isempty(frontier)
        i = argmin(k -> (dist[k], k), collect(frontier))
        delete!(frontier, i)
        push!(done, i)
        i != source && accept(i) && return (i, dist[i])
        for (j, km) in get(adjacency, i, Tuple{Int, Float64}[])
            j in done && continue
            d = dist[i] + km
            (d <= limit && d < get(dist, j, Inf)) || continue
            dist[j] = d
            push!(frontier, j)
        end
    end
    return nothing
end

# Moves each unit placed more than 10% below its connection voltage to a bus within 10% of it: at its own
# substation, else the first reached along `edges` within UNIT_BUS_CP_VOLTAGE_MAX_KM unless its path is more than
# UNIT_BUS_CP_DETOUR_KM longer than the straight line to the nearest one, else that nearest one within that distance. Overrides and the TNIs they fix stay.
function _raise_to_connection_voltage!(rows, connection, buses, forced_tni, edges = Tuple{Int, Int, Float64}[])
    adjacency = Dict{Int, Vector{Tuple{Int, Float64}}}()
    if !isempty(edges)
        at = Dict(zip(buses.bus_id, 1:nrow(buses)))
        for (a, b, km) in edges
            push!(get!(adjacency, at[a], Tuple{Int, Float64}[]), (at[b], km))
            push!(get!(adjacency, at[b], Tuple{Int, Float64}[]), (at[a], km))
        end
    end
    row_of_name = Dict(zip(buses.bus_name, 1:nrow(buses)))
    at_voltage(i, kv) = abs(log(buses.voltage_kv[i] / kv)) <= log(1.1)
    for (k, r) in enumerate(rows)
        r.method in ("override", "fallback") && continue
        cp = get(connection, r.DUID, nothing)
        (isnothing(cp) || ismissing(cp.kv) || cp.kv <= 0 || cp.tni in forced_tni) && continue
        i = row_of_name[r.bus_name]
        buses.voltage_kv[i] < cp.kv / 1.1 || continue
        same = findfirst(j -> buses.substation_id[j] == buses.substation_id[i] && at_voltage(j, cp.kv), 1:nrow(buses))
        near = [(j, _haversine_km(buses.lon[i], buses.lat[i], buses.lon[j], buses.lat[j])) for j in 1:nrow(buses) if at_voltage(j, cp.kv)]
        filter!(x -> last(x) <= UNIT_BUS_CP_VOLTAGE_MAX_KM, near)
        nearest = isempty(near) ? nothing : argmin(last, near)
        along = _first_along_network(adjacency, i, j -> at_voltage(j, cp.kv), UNIT_BUS_CP_VOLTAGE_MAX_KM)
        target = if !isnothing(same)
            same
        elseif !isnothing(along) && (isnothing(nearest) || last(along) <= last(nearest) + UNIT_BUS_CP_DETOUR_KM)
            first(along)
        else
            isnothing(nearest) ? nothing : first(nearest)
        end
        isnothing(target) && continue
        rows[k] = (; DUID = r.DUID, bus_name = buses.bus_name[target], score = r.score, method = "connection_voltage")
    end
    return
end

# Bus id and name similarity of the substation standing for each TNI that has a load location name: the
# substation of the units' region whose name best matches, within UNIT_BUS_CP_MAX_DISTANCE_KM of the TNI's
# located units (UNIT_BUS_CP_PREFIX_MAX_KM for names borrowed by prefix), at the bus closest to the
# connection voltage, then the best connected.
function _tni_buses(connection, region_of, facility_at, buses, by_region, substation_names, degrees)
    members = Dict{String, Vector{String}}()
    for duid in sort!(collect(keys(connection)))
        cp = connection[duid]
        isempty(cp.names) || !haskey(region_of, duid) || push!(get!(members, cp.tni, String[]), duid)
    end
    chosen = Dict{String, Tuple{Int, Float64}}()
    for (tni, duids) in members
        cp = connection[first(duids)]
        limit = cp.prefix ? UNIT_BUS_CP_PREFIX_MAX_KM : UNIT_BUS_CP_MAX_DISTANCE_KM
        points = [facility_at[d] for d in duids if haskey(facility_at, d)]
        best, best_key = 0, (-Inf, -Inf, -Inf, 0)
        for b in eachrow(get(by_region, region_of[first(duids)], buses))
            substation = get(substation_names, b.substation_id, missing)
            similarity = maximum(n -> _name_similarity(n, substation), cp.names)
            similarity >= UNIT_BUS_CP_NAME_MIN || continue
            isempty(points) || minimum(p -> _haversine_km(p[1], p[2], b.lon, b.lat), points) <= limit ||
                continue
            closeness = ismissing(cp.kv) || b.voltage_kv <= 0 ? 0.0 : -abs(log(cp.kv / b.voltage_kv))
            key = (similarity, closeness, Float64(get(degrees, b.bus_id, 0)), -b.bus_id)
            key > best_key || continue
            best, best_key = b.bus_id, key
        end
        best == 0 || (chosen[tni] = (best, best_key[1]))
    end
    return chosen
end

# A unit missing from `facility_at` takes the value of a unit at the same connection point, else at the same station.
function _borrow_sibling_coordinates!(facility_at::Dict{String, T}, units::DataFrame) where {T}
    for key in (:CONNECTIONPOINTID, :STATIONID)
        hasproperty(units, key) || continue
        located = Dict{String, T}()
        for (duid, k) in zip(units.DUID, units[!, key])
            ismissing(k) || !haskey(facility_at, String(duid)) || get!(located, String(k), facility_at[String(duid)])
        end
        for (duid, k) in zip(units.DUID, units[!, key])
            ismissing(k) || haskey(facility_at, String(duid)) || !haskey(located, String(k)) ||
                (facility_at[String(duid)] = located[String(k)])
        end
    end
    return
end

# Four-digit postcode string, or "" for a missing or malformed one (some stations list a town instead).
function _postcode_key(code)::String
    ismissing(code) && return ""
    text = strip(string(code))
    return occursin(r"^\d{4}$", text) ? String(text) : ""
end

# Weighted score in [0, 1] of a candidate bus at `distance` km; voltage is left out when either side is unknown.
# `names` are the unit's station and connection point names, of which the best counts.
function _unit_bus_score(distance, names, substation, unit_kv, bus_kv; distance_credit = 1.0, tee = false)::Float64
    w = _UNIT_BUS_WEIGHTS
    similarity = maximum(n -> _name_similarity(n, substation), names)
    total = w.distance * distance_credit * max(0.0, 1 - distance / UNIT_BUS_MAX_DISTANCE_KM) + w.name * similarity
    weight = w.distance + w.name
    kv = unit_kv isa AbstractString ? tryparse(Float64, unit_kv) : unit_kv
    if kv isa Real && kv > 0 && bus_kv > 0
        total += w.voltage * _voltage_similarity(Float64(kv), bus_kv)
        weight += w.voltage
    end
    return total / weight - (tee ? UNIT_BUS_TEE_PENALTY : 0.0)
end
