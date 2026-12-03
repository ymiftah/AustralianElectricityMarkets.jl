# Candidate buses lie within this distance of a unit's facility coordinates.
const UNIT_BUS_MAX_DISTANCE_KM = 15.0

# A match is accepted when its score reaches this value; weights of distance, name and voltage below.
const UNIT_BUS_ACCEPT_SCORE = 0.4
const _UNIT_BUS_WEIGHTS = (distance = 0.5, name = 0.3, voltage = 0.2)

# Share of the distance weight a candidate earns when the unit is located by its station postcode only.
const UNIT_BUS_POSTCODE_DISTANCE_CREDIT = 0.5

# Score deducted from a bus at a line tee, so that a nearby named substation is preferred.
const UNIT_BUS_TEE_PENALTY = 0.1

# Words that carry no identity in a station or substation name.
const _NAME_STOPWORDS = Set(
    [
        "power", "station", "wind", "farm", "solar", "terminal", "substation", "ss", "ts", "zone", "battery", "bess",
        "the", "of", "and", "hydro", "park", "energy", "project", "stage",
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

function _read_unit_bus_overrides(path::AbstractString, bus_names)
    isfile(path) || return Dict{String, String}()
    overrides = CSV.read(path, DataFrame; types = Dict(:DUID => String, :bus_name => String), stringtype = String)
    unknown = [b for b in overrides.bus_name if !(b in bus_names)]
    isempty(unknown) || throw(ArgumentError("$path names buses that are not in the grid: $(join(first(unknown, 5), ", "))"))
    return Dict{String, String}(zip(overrides.DUID, overrides.bus_name))
end

"""
    unit_bus_map(db::AEMDB, units::DataFrame; snapshot = nothing, overrides = DEFAULT_UNIT_BUS_OVERRIDES,
        crosswalk = DEFAULT_DUID_FACILITY_CROSSWALK)::DataFrame

Assigns each unit of `units` to a bus of the grid cache. A DUID listed in the `overrides` CSV takes its
bus. Otherwise the candidates are the buses of any region within $(Int(UNIT_BUS_MAX_DISTANCE_KM)) km of its
OpenElectricity facility's plant boundary, with distance zero inside it, or, without a boundary, of its
OpenElectricity coordinates. A DUID that OpenElectricity does not list takes the facility named for it in
the `crosswalk` CSV, else the facility whose code is its `STATIONID`, else that of a unit at the same
connection point, else at the same station. Candidates score `0.5` distance (linear to zero at the limit) plus `0.3` name
similarity of the station and substation names (Jaccard index of words or letter trigrams) plus `0.2`
voltage match with `VOLTLEVEL` (weights renormalised without it). A unit with no coordinates but a station
`POSTCODE` takes as candidates the buses within $(Int(UNIT_BUS_MAX_DISTANCE_KM)) km of that ABS postcode area
whose substation name shares words or trigrams with the station name, the distance term (zero inside the
area) earning $(UNIT_BUS_POSTCODE_DISTANCE_CREDIT) of its weight and ties going to the best-connected bus. The
best candidate wins when its score, less $UNIT_BUS_TEE_PENALTY for a bus at a line tee, is at least $UNIT_BUS_ACCEPT_SCORE. Any other unit goes to the
highest-voltage, best-connected bus of its region, and one warning reports how many did.

# Arguments
- `db::AEMDB`: an `AEMDB` connection.
- `units::DataFrame`: units as returned by [`read_units`](@ref); `DUID` and `REGIONID` are required and
  `STATIONNAME`, `VOLTLEVEL`, `POSTCODE`, `CONNECTIONPOINTID` and `STATIONID` are used when present.
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `overrides::AbstractString`: path of a `DUID,bus_name,note` CSV; a missing file means no overrides.
- `crosswalk::AbstractString`: path of a `DUID,facility_code,note` CSV naming the OpenElectricity facility
  of DUIDs it codes differently; a missing file means none.

# Returns
A `DataFrame` with one row per `DUID`: `DUID`, `bus_name`, `score` and `method` (`"override"`,
`"boundary"`, `"matched"`, `"postcode"` or `"fallback"`).
"""
function unit_bus_map(
        db::AEMDB, units::DataFrame; snapshot::Union{Nothing, Date} = nothing,
        overrides::AbstractString = DEFAULT_UNIT_BUS_OVERRIDES,
        crosswalk::AbstractString = DEFAULT_DUID_FACILITY_CROSSWALK,
    )::DataFrame
    buses = read_grid_buses(db; snapshot)
    isempty(buses) && throw(ArgumentError("the grid cache has no buses"))
    substations = read_grid_substations(db; snapshot)
    facilities = read_grid_facilities(db; snapshot)
    degrees = _bus_degrees(
        read_grid_lines(db; snapshot), read_grid_transformers(db; snapshot), read_grid_dclinks(db; snapshot),
    )
    forced = _read_unit_bus_overrides(overrides, Set(buses.bus_name))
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
    for r in eachrow(read_grid_facility_buses(db; snapshot))
        push!(get!(near_facility, String(r.facility_code), Tuple{Int, Float64}[]), (Int(r.bus_id), Float64(r.distance_km)))
    end
    near_postcode = Dict{String, Vector{Tuple{Int, Float64}}}()
    for r in eachrow(read_grid_postcode_buses(db; snapshot))
        push!(get!(near_postcode, String(r.postcode), Tuple{Int, Float64}[]), (Int(r.bus_id), Float64(r.distance_km)))
    end
    bus_row = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    junctions = Set(substations.substation_id[coalesce.(substations.kind, "") .== "junction"])
    at_tee = Set(b.bus_id for b in eachrow(buses) if b.substation_id in junctions)
    postcode = hasproperty(units, :POSTCODE) ? units.POSTCODE : fill(missing, nrow(units))
    by_region = Dict(String(only(unique(g.region))) => g for g in groupby(buses, :region))
    stationname = hasproperty(units, :STATIONNAME) ? units.STATIONNAME : fill(missing, nrow(units))
    voltlevel = hasproperty(units, :VOLTLEVEL) ? units.VOLTLEVEL : fill(missing, nrow(units))
    rows = NamedTuple{(:DUID, :bus_name, :score, :method), Tuple{String, String, Float64, String}}[]
    seen = Set{String}()
    for (duid, region, station, volt, code) in zip(units.DUID, units.REGIONID, stationname, voltlevel, postcode)
        duid = String(duid)
        duid in seen && continue
        push!(seen, duid)
        if haskey(forced, duid)
            push!(rows, (; DUID = duid, bus_name = forced[duid], score = 1.0, method = "override"))
            continue
        end
        regional = get(by_region, String(coalesce(region, "")), buses)
        best_bus, best_score, best_key = "", -Inf, (-Inf, -Inf, 0)
        method = "matched"
        if haskey(near_facility, get(facility_of, duid, ""))
            # The plant boundary reaches the farm's own switchyard even when its centre is far from it.
            method = "boundary"
            for (bus_id, d) in near_facility[facility_of[duid]]
                b = buses[bus_row[bus_id], :]
                score = _unit_bus_score(
                    d, station, get(substation_names, b.substation_id, missing), volt, b.voltage_kv;
                    tee = bus_id in at_tee,
                )
                key = (score, b.voltage_kv, -b.bus_id)
                key > best_key || continue
                best_bus, best_score, best_key = b.bus_name, score, key
            end
        elseif haskey(facility_at, duid)
            lon, lat = facility_at[duid]
            # Market regions do not follow state borders (Murray is in NSW but VIC1), so every bus is a candidate.
            for b in eachrow(buses)
                d = _haversine_km(lon, lat, b.lon, b.lat)
                d <= UNIT_BUS_MAX_DISTANCE_KM || continue
                score = _unit_bus_score(
                    d, station, get(substation_names, b.substation_id, missing), volt, b.voltage_kv;
                    tee = b.bus_id in at_tee,
                )
                key = (score, b.voltage_kv, -b.bus_id)
                key > best_key || continue
                best_bus, best_score, best_key = b.bus_name, score, key
            end
        elseif haskey(near_postcode, _postcode_key(code))
            method = "postcode"
            for (bus_id, d) in near_postcode[_postcode_key(code)]
                b = buses[bus_row[bus_id], :]
                substation = get(substation_names, b.substation_id, missing)
                # Station postcodes are often a head-office address, so the name must corroborate the area.
                _name_similarity(station, substation) > 0 || continue
                score = _unit_bus_score(
                    d, station, substation, volt, b.voltage_kv;
                    distance_credit = UNIT_BUS_POSTCODE_DISTANCE_CREDIT,
                )
                key = (score, b.voltage_kv, get(degrees, b.bus_id, 0))
                key > best_key || continue
                best_bus, best_score, best_key = b.bus_name, score, key
            end
        end
        if best_score >= UNIT_BUS_ACCEPT_SCORE
            push!(rows, (; DUID = duid, bus_name = best_bus, score = best_score, method))
        else
            push!(rows, (; DUID = duid, bus_name = _main_bus(regional, degrees), score = 0.0, method = "fallback"))
        end
    end
    result = DataFrame(rows)
    nfallback = count(==("fallback"), result.method)
    nfallback > 0 && @warn "unit_bus_map: $nfallback of $(nrow(result)) unit(s) have no bus within $(UNIT_BUS_MAX_DISTANCE_KM) km that clears the acceptance score and sit on their region's main bus"
    return result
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
function _unit_bus_score(distance, station, substation, unit_kv, bus_kv; distance_credit = 1.0, tee = false)::Float64
    w = _UNIT_BUS_WEIGHTS
    total = w.distance * distance_credit * max(0.0, 1 - distance / UNIT_BUS_MAX_DISTANCE_KM) +
        w.name * _name_similarity(station, substation)
    weight = w.distance + w.name
    kv = unit_kv isa AbstractString ? tryparse(Float64, unit_kv) : unit_kv
    if kv isa Real && kv > 0 && bus_kv > 0
        total += w.voltage * _voltage_similarity(Float64(kv), bus_kv)
        weight += w.voltage
    end
    return total / weight - (tee ? UNIT_BUS_TEE_PENALTY : 0.0)
end
