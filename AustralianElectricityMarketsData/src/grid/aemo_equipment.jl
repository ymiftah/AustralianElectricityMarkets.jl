# ── AEMO's equipment list: circuits and ratings of the NEM transmission lines ───────────────
#
# AEMO's MMSDM NETWORK package lists every 66 kV+ line circuit at both end substations, with
# its voltage and static ratings. Its substations carry names but no coordinates, so they are
# matched to grid substations by name within a region. A corridor is the set of AEMO circuits
# joining two substations at one voltage.

"Month of the MMSDM NETWORK tables the grid build reads."
const AEMO_NETWORK_MONTH = Date(2025, 1, 1)

const _AEMO_NETWORK_TABLES = ("SUBSTATIONDETAIL", "EQUIPMENTDETAIL", "STATICRATING")
const _AEMO_MIN_KV = 66.0
const _AEMO_NAME_MATCH = 0.5
const _AEMO_ABBREVIATIONS = Dict(
    "mt" => "mount", "pt" => "port", "nth" => "north", "sth" => "south", "st" => "saint",
    "ck" => "creek", "jct" => "junction", "hts" => "heights", "pk" => "park", "is" => "island",
)
const _AEMO_STOP_WORDS = Set(
    [
        "substation", "sub", "station", "terminal", "switching", "switchyard", "zone", "ts", "zs", "kv",
        "the", "power", "transmission", "bulk", "supply",
    ]
)

# Corridor paths may pass through at most this many grid substations that match no AEMO name.
const _AEMO_MAX_RELAXED_HOPS = 3
const _AEMO_PATH_RATIO = 1.5
const _AEMO_PATH_SLACK_KM = 5.0
# Share of AEMO corridors (by key hash) the holdout option leaves out of the conflation.
const _AEMO_HOLDOUT_FRACTION = 0.2
# Straight-line length of an override line without a known length is stretched by this factor.
const _AEMO_OVERRIDE_DETOUR = 1.2

"Reviewed AEMO substation to grid substation aliases for names the matcher cannot pair."
const AEMO_SUBSTATION_ALIASES_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "substation_aliases.csv")

"Reviewed line overrides: AEMO circuits that OSM and GA miss, added to the grid by the build, and circuit counts it sets."
const AEMO_LINE_OVERRIDES_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "line_overrides.csv")

"""
    aemo_network_path(raw_dir, table, month = AEMO_NETWORK_MONTH) -> String

Path of the MMSDM `NETWORK_<table>` CSV of `month` inside `raw_dir`.
"""
function aemo_network_path(raw_dir::AbstractString, table::AbstractString, month::Date = AEMO_NETWORK_MONTH)::String
    return joinpath(raw_dir, "NETWORK_$(table)_$(Dates.format(month, dateformat"yyyymm")).csv")
end

"""
    download_aemo_network(raw_dir; month = AEMO_NETWORK_MONTH, http_get = HTTP.get) -> Vector{String}

Download the MMSDM `NETWORK_SUBSTATIONDETAIL`, `NETWORK_EQUIPMENTDETAIL` and `NETWORK_STATICRATING`
archives of `month` from NEMWEB into `raw_dir` as CSV files, skipping files already present.

# Arguments
- `raw_dir`: output directory; created when absent.
- `month`: MMSDM archive month.
- `http_get`: request function passed to the retrying downloader; injectable for tests.

# Returns
- `Vector{String}`: the CSV paths.
"""
function download_aemo_network(
        raw_dir::AbstractString; month::Date = AEMO_NETWORK_MONTH, http_get = HTTP.get,
    )::Vector{String}
    mkpath(raw_dir)
    stamp = Dates.format(month, dateformat"yyyymm")
    paths = String[]
    for table in _AEMO_NETWORK_TABLES
        path = aemo_network_path(raw_dir, table, month)
        push!(paths, path)
        isfile(path) && continue
        url = "https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/$(year(month))/" *
            "MMSDM_$(year(month))_$(Dates.format(month, dateformat"mm"))/MMSDM_Historical_Data_SQLLoader/DATA/" *
            "PUBLIC_ARCHIVE%23NETWORK_$(table)%23FILE01%23$(stamp)010000.zip"
        archive = path * ".zip"
        try
            _fetch_with_retry(url; dest = archive, http_get)
            reader = ZipReader(read(archive))
            entry = findfirst(n -> endswith(lowercase(n), ".csv"), zip_names(reader))
            isnothing(entry) && throw(MissingDataError("no CSV in $(url)"))
            write(path, zip_readentry(reader, zip_names(reader)[entry]))
        finally
            rm(archive; force = true)
        end
    end
    return paths
end

# MMS CSVs carry C/I/D record markers: `I` is the header and `D` rows are data.
function _read_mms_csv(path::AbstractString)::DataFrame
    db = DuckDB.DB()
    try
        quoted = replace(path, "'" => "''")
        frame = DataFrame(
            DuckDB.execute(
                db,
                "SELECT * FROM read_csv('$(quoted)', delim = ',', quote = '\"', header = true, skip = 1, " *
                    "all_varchar = true, null_padding = true, strict_mode = false)",
            ),
        )
        return frame[coalesce.(frame[!, 1], "") .== "D", 5:end]
    finally
        DuckDB.close(db)
    end
end

# Rows of an MMS table valid in `month`.
function _aemo_active(frame::DataFrame, month::Date)::DataFrame
    from = Dates.format(month, dateformat"yyyy/mm/dd")
    return frame[[coalesce(v, "9999") >= from for v in frame.VALIDTO], :]
end

"""
    read_aemo_network(raw_dir; month = AEMO_NETWORK_MONTH)
        -> Union{Nothing, NamedTuple{(:substations, :circuits, :transformers)}}

Read AEMO's NETWORK tables from `raw_dir` (see [`download_aemo_network`](@ref)): the substations
(`SUBSTATIONID`, `DESCRIPTION`, `REGIONID`) and the line circuits of `66 kV` and above with two end
substations (`EQUIPMENTID`, `from`, `to` as sorted substation ids, `kv`, `REGIONID` of the `from` end,
`rating_mva`, `end_inferred`). A parallel circuit AEMO lists at one end only (`TUNTAB_2` beside `TUNTAB_1`) takes the
other end from its siblings of the same id stem and voltage when they all join one substation pair that
includes the known end, and `end_inferred` marks it. A circuit's rating is the median of its normal static ratings over the applications
(season and temperature) AEMO lists, and is missing when it has none. The transformers are the `TRANS`
units with a substation, one row per substation and nominal voltage pair of 66 kV and above
(`SUBSTATIONID`, `hv`, `lv`, `units`, `rated`, `rating_mva`): a unit's `VOLTAGE` such as `132_66_11` gives
the pair of its first two voltages, snapped to the nearest NEM nominal voltage within 6 percent; its rating
is the median of the absolute normal static ratings and `rating_mva` is the rated units' sum scaled to all
units (`NaN` when none is rated).

# Arguments
- `raw_dir`: directory holding the NETWORK CSV files.
- `month`: archive month of the files.

# Returns
- `nothing` when a file is absent, else the named tuple of `DataFrame`s.
"""
function read_aemo_network(raw_dir::AbstractString; month::Date = AEMO_NETWORK_MONTH)
    paths = [aemo_network_path(raw_dir, t, month) for t in _AEMO_NETWORK_TABLES]
    all(isfile, paths) || return nothing
    subs = _aemo_active(_read_mms_csv(paths[1]), month)
    subs = combine(
        groupby(subs, :SUBSTATIONID), :DESCRIPTION => last => :DESCRIPTION, :REGIONID => last => :REGIONID
    )
    equipment = _aemo_active(_read_mms_csv(paths[2]), month)
    lines = equipment[coalesce.(equipment.EQUIPMENTTYPE, "") .== "LINE", :]
    # AEMO files South East's series reactor to Tailem Bend as a `LINE` named `REACTOR`: not a circuit.
    lines = lines[.!occursin.(r"REACTOR"i, coalesce.(lines.EQUIPMENTID, "")), :]
    lines.kv = something.(tryparse.(Float64, coalesce.(lines.VOLTAGE, "")), NaN)
    ends = combine(
        groupby(unique(lines, [:EQUIPMENTID, :SUBSTATIONID]), :EQUIPMENTID),
        :SUBSTATIONID => (s -> [sort(collect(s))]) => :ends, :kv => maximum => :kv,
    )
    ends.inferred = _aemo_infer_circuit_ends!(ends)
    circuits = ends[[length(e) == 2 && kv >= _AEMO_MIN_KV for (e, kv) in zip(ends.ends, ends.kv)], :]
    circuits.end_inferred = circuits.inferred
    circuits.from = first.(circuits.ends)
    circuits.to = last.(circuits.ends)
    ratings = _aemo_active(_read_mms_csv(paths[3]), month)
    ratings = ratings[(coalesce.(ratings.EQUIPMENTTYPE, "") .== "LINE") .& (coalesce.(ratings.RATINGLEVEL, "") .== "NORM"), :]
    ratings.value = something.(tryparse.(Float64, coalesce.(ratings.RATINGVALUE, "")), NaN)
    rated = combine(
        groupby(ratings, :EQUIPMENTID),
        :value => _finite_median => :rating_mva,
    )
    circuits = leftjoin(circuits, rated; on = :EQUIPMENTID)
    circuits.rating_mva = coalesce.(circuits.rating_mva, NaN)
    circuits = leftjoin(
        circuits, rename(subs[:, [:SUBSTATIONID, :REGIONID]], :SUBSTATIONID => :from); on = :from
    )
    return (;
        substations = subs, circuits = select(circuits, Not(:ends, :inferred)),
        transformers = _aemo_transformers(equipment, _aemo_active(_read_mms_csv(paths[3]), month)),
    )
end

# AEMO registers a later parallel circuit (`<STEM>_2` next to `<STEM>_1`) with a row for one end substation only. Fill
# the missing end of such a circuit from its siblings: equipment ids of the same stem and voltage that carry both ends,
# when all of them join one substation pair that includes the known end. A stem that is only a voltage prefix
# (Queensland's `110KV_<feeder>`) names unrelated corridors and is never a sibling group. Returns the filled flags.
function _aemo_infer_circuit_ends!(ends::DataFrame)::Vector{Bool}
    pattern = r"^(.+)_(\d+)$"
    stems = [(m = match(pattern, e); isnothing(m) ? nothing : String(m.captures[1])) for e in ends.EQUIPMENTID]
    pairs = Dict{Tuple{String, Float64}, Set{Vector{String}}}()
    for (i, stem) in enumerate(stems)
        (isnothing(stem) || length(ends.ends[i]) != 2 || occursin(r"^\d+kv$"i, stem)) && continue
        push!(get!(pairs, (stem, ends.kv[i]), Set{Vector{String}}()), ends.ends[i])
    end
    inferred = falses(nrow(ends))
    for (i, stem) in enumerate(stems)
        (isnothing(stem) || length(ends.ends[i]) != 1 || !(ends.kv[i] >= _AEMO_MIN_KV)) && continue
        siblings = get(pairs, (stem, ends.kv[i]), nothing)
        (isnothing(siblings) || length(siblings) != 1) && continue
        pair = only(siblings)
        (only(ends.ends[i]) in pair && !("N/A" in pair)) || continue
        ends.ends[i] = copy(pair)
        inferred[i] = true
    end
    return inferred
end

const _NOMINAL_KV = [500.0, 330.0, 275.0, 220.0, 132.0, 110.0, 66.0]

# Nominal NEM voltage within 6 percent of the text `v`, or NaN.
function _aemo_nominal_kv(v)::Float64
    x = tryparse(Float64, coalesce(v, ""))
    isnothing(x) && return NaN
    best = _NOMINAL_KV[argmin(abs.(_NOMINAL_KV .- x))]
    return abs(best - x) / best <= 0.06 ? best : NaN
end

# AEMO's TRANS units grouped by substation and nominal voltage pair, with normal ratings.
function _aemo_transformers(equipment::DataFrame, ratings::DataFrame)::DataFrame
    units = equipment[
        (coalesce.(equipment.EQUIPMENTTYPE, "") .== "TRANS") .& (coalesce.(equipment.SUBSTATIONID, "N/A") .!= "N/A"), :,
    ]
    units = unique(units, [:SUBSTATIONID, :EQUIPMENTID])
    parts = [split(coalesce(v, ""), "_") for v in units.VOLTAGE]
    units.hv = [length(p) >= 2 ? _aemo_nominal_kv(p[1]) : NaN for p in parts]
    units.lv = [length(p) >= 2 ? _aemo_nominal_kv(p[2]) : NaN for p in parts]
    units = units[[isfinite(h) && isfinite(l) && h > l for (h, l) in zip(units.hv, units.lv)], :]
    ratings = ratings[
        (coalesce.(ratings.RATINGLEVEL, "") .== "NORM") .& in.(coalesce.(ratings.EQUIPMENTTYPE, ""), Ref(("TRANS", "TF", "TX"))), :,
    ]
    ratings.value = abs.(something.(tryparse.(Float64, coalesce.(ratings.RATINGVALUE, "")), NaN))
    rated = combine(groupby(ratings, [:SUBSTATIONID, :EQUIPMENTID]), :value => _finite_median => :unit_mva)
    units = leftjoin(units, rated; on = [:SUBSTATIONID, :EQUIPMENTID])
    units.unit_mva = [ismissing(v) || !isfinite(v) || v <= 0 ? NaN : v for v in units.unit_mva]
    units.rated = Int.(isfinite.(units.unit_mva))
    units.mva = [isfinite(v) ? v : 0.0 for v in units.unit_mva]
    out = combine(
        groupby(units, [:SUBSTATIONID, :hv, :lv]), nrow => :units, :rated => sum => :rated, :mva => sum => :mva_sum,
    )
    out.rating_mva = [r == 0 ? NaN : m / r * n for (r, m, n) in zip(out.rated, out.mva_sum, out.units)]
    return select!(sort!(out, [:SUBSTATIONID, :hv, :lv]), Not(:mva_sum))
end

# Median of the finite values, NaN when there are none.
function _finite_median(values)::Float64
    sorted = sort(filter(isfinite, values))
    isempty(sorted) && return NaN
    return (sorted[(end + 1) ÷ 2] + sorted[end ÷ 2 + 1]) / 2
end

# Lower-case alphabetic tokens of a substation name without generic words, abbreviations expanded.
function _aemo_name_tokens(name)::Vector{String}
    ismissing(name) && return String[]
    text = replace(String(name), r"[0-9]+\s*kv"i => " ", r"\bps\b"i => " ")
    words = split(lowercase(replace(text, r"[^A-Za-z ]" => " ")))
    expanded = [get(_AEMO_ABBREVIATIONS, String(w), String(w)) for w in words]
    return [w for w in expanded if length(w) > 1 && !(w in _AEMO_STOP_WORDS)]
end

# Jaccard similarity of the token sets of two names, in [0, 1].
function _aemo_name_similarity(a, b)::Float64
    ta, tb = Set(_aemo_name_tokens(a)), Set(_aemo_name_tokens(b))
    (isempty(ta) || isempty(tb)) && return 0.0
    return length(intersect(ta, tb)) / length(union(ta, tb))
end

"""
    match_aemo_substations(aemo_substations, grid_substations; aliases = AEMO_SUBSTATION_ALIASES_CSV) -> DataFrame

Match every AEMO substation listed in the `aliases` CSV (`aemo_substation`, `grid_substation_id`, `note`)
to its aliased grid substation, when that exists in the grid, and every other AEMO substation to the named, non-junction grid substations of its region whose name
shares at least half its tokens (Jaccard). OSM often has several (a terminal station and a zone
substation share a name), so all are kept as candidates.

# Arguments
- `aemo_substations`: `substations` of [`read_aemo_network`](@ref).
- `grid_substations`: `NETWORK_SUBSTATION` rows.
- `aliases`: alias CSV; ignored when absent.

# Returns
- `DataFrame` with `SUBSTATIONID`, `candidates` (grid `substation_id`s) and `similarity` (best score,
  1 for an alias).
"""
function match_aemo_substations(
        aemo_substations::DataFrame, grid_substations::DataFrame;
        aliases::AbstractString = AEMO_SUBSTATION_ALIASES_CSV,
    )::DataFrame
    alias_of = Dict{String, String}()
    if isfile(aliases)
        known = Set(grid_substations.substation_id)
        db = DuckDB.DB()
        try
            table = DataFrame(DuckDB.execute(db, "SELECT aemo_substation::VARCHAR AS a, grid_substation_id::VARCHAR AS g FROM read_csv('$(replace(aliases, "'" => "''"))', header = true, all_varchar = true)"))
            for r in eachrow(table)
                r.g in known && (alias_of[r.a] = r.g)
            end
        finally
            DuckDB.close(db)
        end
    end
    named = grid_substations[[k != "junction" && !ismissing(n) for (k, n) in zip(grid_substations.kind, grid_substations.name)], :]
    by_region = Dict(k.region => g for (k, g) in pairs(groupby(named, :region)) if !ismissing(k.region))
    rows = NamedTuple{(:SUBSTATIONID, :candidates, :similarity), Tuple{String, Vector{String}, Float64}}[]
    for r in eachrow(aemo_substations)
        if haskey(alias_of, r.SUBSTATIONID)
            push!(rows, (; SUBSTATIONID = r.SUBSTATIONID, candidates = [alias_of[r.SUBSTATIONID]], similarity = 1.0))
            continue
        end
        region_subs = get(by_region, coalesce(r.REGIONID, ""), nothing)
        candidates, score = String[], 0.0
        if !isnothing(region_subs)
            for c in eachrow(region_subs)
                s = _aemo_name_similarity(r.DESCRIPTION, c.name)
                s >= _AEMO_NAME_MATCH && push!(candidates, c.substation_id)
                score = max(score, s)
            end
        end
        push!(rows, (; SUBSTATIONID = r.SUBSTATIONID, candidates, similarity = score))
    end
    return DataFrame(rows)
end

"""
    aemo_holdout(key) -> Bool

Whether the corridor `key` belongs to the deterministic holdout sample, a SHA-1 hash of the key
taken modulo 5. The holdout option of the grid build leaves these corridors out of the conflation.
"""
function aemo_holdout(key::AbstractString)::Bool
    digest = SHA.sha1(codeunits(key))
    value = (UInt32(digest[1]) << 24) | (UInt32(digest[2]) << 16) | (UInt32(digest[3]) << 8) | UInt32(digest[4])
    return value % 5 == 0
end

# Lowest-cost walk from `starts` to `targets` over `adjacency` (bus => [(neighbour, line row, length)]),
# crossing only `free` buses, or also `relaxed` buses up to `max_hops` of them, within `max_cost` km.
# Returns the line rows along the walk, or `nothing`.
function _corridor_walk(adjacency, starts, targets, free, relaxed, max_hops, max_cost)
    # state: (bus, hops, cost, parent state, line row)
    states = [(b, 0, 0.0, 0, 0) for b in starts]
    open = collect(eachindex(states))
    seen = Set((s[1], s[2]) for s in states)
    while !isempty(open)
        k = argmin([states[i][3] for i in open])
        i = open[k]
        deleteat!(open, k)
        bus, hops, cost, _, _ = states[i]
        for (n, row, len) in get(adjacency, bus, ())
            c = cost + len
            c > max_cost && continue
            if n in targets
                rows = Int[row]
                j = i
                while states[j][4] != 0
                    push!(rows, states[j][5])
                    j = states[j][4]
                end
                return reverse(rows)
            end
            h = hops + (n in free ? 0 : (n in relaxed ? 1 : typemax(Int) ÷ 2))
            h > max_hops && continue
            (n, h) in seen && continue
            push!(seen, (n, h))
            push!(states, (n, h, c, i, row))
            push!(open, length(states))
        end
    end
    return nothing
end

"""
    aemo_corridors(circuits, matches, grid_substations, buses, lines; relaxed = true) -> DataFrame

Group AEMO's circuits into corridors (one per substation pair and voltage) and look each up in the
grid. A corridor is present when the grid joins any name candidates of its two substations at its
voltage with a line (`via = "direct"`), through tees and unnamed single-voltage substations
(`"tee"`), or, with `relaxed`, also through at most three grid substations that match no AEMO
substation of that voltage, over a path of at most 1.5 times the straight distance plus 5 km
(`"relaxed"`).

# Arguments
- `circuits`: `circuits` of [`read_aemo_network`](@ref).
- `matches`: [`match_aemo_substations`](@ref) result.
- `grid_substations`, `buses`, `lines`: `NETWORK_SUBSTATION`, `NETWORK_BUS` and `NETWORK_LINE` rows.
- `relaxed`: allow passing through unmatched named substations.

# Returns
- `DataFrame` with `from`, `to`, `kv`, `REGIONID`, `aemo_circuits`, `aemo_rated` (circuits with a rating),
  `aemo_rating` (the rated circuits' sum, scaled to all circuits), `key`, `holdout`, `grid_from`, `grid_to`,
  `both_matched`, `found`, `via`, `line_rows` (rows of `lines` the corridor runs along), `grid_rating` (the
  parallel sum of direct lines, else the minimum along the path) and `grid_circuits` (likewise).
"""
function aemo_corridors(
        circuits::DataFrame, matches::DataFrame, grid_substations::DataFrame, buses::DataFrame,
        lines::DataFrame; relaxed::Bool = true,
    )::DataFrame
    candidates_of = Dict(zip(matches.SUBSTATIONID, matches.candidates))
    corridors = copy(circuits)
    corridors.grid_from = [get(candidates_of, s, String[]) for s in corridors.from]
    corridors.grid_to = [get(candidates_of, s, String[]) for s in corridors.to]
    rated = [isfinite(r) for r in corridors.rating_mva]
    corridors.rated = Int.(rated)
    corridors.rating = [r ? v : 0.0 for (r, v) in zip(rated, corridors.rating_mva)]
    corridors = combine(
        groupby(corridors, [:from, :to, :kv, :REGIONID, :grid_from, :grid_to]),
        nrow => :aemo_circuits, :rated => sum => :aemo_rated, :rating => sum => :rating_sum,
    )
    corridors.aemo_rating = [r == 0 ? 0.0 : s / r * n for (r, s, n) in zip(corridors.aemo_rated, corridors.rating_sum, corridors.aemo_circuits)]
    select!(corridors, Not(:rating_sum))
    corridors.key = ["$(f)|$(t)|$(Int(round(k)))" for (f, t, k) in zip(corridors.from, corridors.to, corridors.kv)]
    corridors.holdout = aemo_holdout.(corridors.key)
    corridors.both_matched = .!isempty.(corridors.grid_from) .& .!isempty.(corridors.grid_to)

    bus_of = Dict{Tuple{String, Float64}, Vector{Int}}()
    for r in eachrow(buses)
        push!(get!(bus_of, (r.substation_id, r.voltage_kv), Int[]), r.bus_id)
    end
    sub_of = Dict(zip(buses.bus_id, buses.substation_id))
    position = Dict(zip(buses.bus_id, zip(buses.lon, buses.lat)))
    info = Dict(r.substation_id => (named = !ismissing(r.name), kind = r.kind) for r in eachrow(grid_substations))
    voltages_at = Dict(k.substation_id => length(unique(g.voltage_kv)) for (k, g) in pairs(groupby(buses, :substation_id)))
    free = Set(
        r.bus_id for r in eachrow(buses) if
            info[r.substation_id].kind == "junction" || (!info[r.substation_id].named && voltages_at[r.substation_id] == 1)
    )
    adjacency = Dict{Int, Vector{Tuple{Int, Int, Float64}}}()
    for (row, l) in enumerate(eachrow(lines))
        push!(get!(adjacency, l.from_bus, Tuple{Int, Int, Float64}[]), (l.to_bus, row, l.length_km))
        push!(get!(adjacency, l.to_bus, Tuple{Int, Int, Float64}[]), (l.from_bus, row, l.length_km))
    end
    # Buses of grid substations matching an AEMO substation with a circuit at that voltage.
    unmatched_at = Dict{Float64, Set{Int}}()
    matched_at = Dict{Float64, Set{String}}()
    for r in eachrow(corridors), s in vcat(r.grid_from, r.grid_to)
        push!(get!(matched_at, r.kv, Set{String}()), s)
    end

    n = nrow(corridors)
    found = fill(false, n)
    via = fill("", n)
    line_rows = [Int[] for _ in 1:n]
    grid_rating = fill(NaN, n)
    grid_circuits = zeros(Int, n)
    for i in 1:n
        corridors.both_matched[i] || continue
        kv = corridors.kv[i]
        starts = unique(vcat((get(bus_of, (s, kv), Int[]) for s in corridors.grid_from[i])...))
        targets = Set(vcat((get(bus_of, (s, kv), Int[]) for s in corridors.grid_to[i])...))
        (isempty(starts) || isempty(targets)) && continue
        direct = [row for b in starts for (nb, row, _) in get(adjacency, b, ()) if nb in targets]
        if !isempty(direct)
            rows = unique(direct)
            found[i], via[i], line_rows[i] = true, "direct", rows
            grid_rating[i] = sum(lines.rating_mva[rows])
            grid_circuits[i] = sum(lines.circuits[rows])
            continue
        end
        rows = _corridor_walk(adjacency, starts, targets, free, Set{Int}(), 0, Inf)
        kind = "tee"
        if isnothing(rows) && relaxed
            unmatched = get!(unmatched_at, kv) do
                Set{Int}(
                    r.bus_id for r in eachrow(buses) if
                        r.voltage_kv == kv && !(r.substation_id in get(matched_at, kv, Set{String}())) && r.bus_id ∉ free
                )
            end
            straight = minimum(
                _haversine_km(position[a]..., position[b]...) for a in starts for b in targets
            )
            rows = _corridor_walk(
                adjacency, starts, targets, free, unmatched, _AEMO_MAX_RELAXED_HOPS,
                _AEMO_PATH_RATIO * straight + _AEMO_PATH_SLACK_KM,
            )
            kind = "relaxed"
        end
        isnothing(rows) && continue
        found[i], via[i], line_rows[i] = true, kind, rows
        grid_rating[i] = minimum(lines.rating_mva[rows])
        grid_circuits[i] = minimum(lines.circuits[rows])
    end
    corridors.found = found
    corridors.via = via
    corridors.line_rows = line_rows
    corridors.grid_rating = grid_rating
    corridors.grid_circuits = grid_circuits
    return corridors
end

# Rows of the reviewed overrides CSV: AEMO substation ids and grid substation ids of the two ends,
# the voltage, AEMO's circuit count and rating, the length (blank when unknown), the note, and the action
# (`add` a line AEMO lists and the grid lacks, the default; `set` the circuits of the grid line between the ends).
function _read_line_overrides(path::AbstractString)::DataFrame
    isfile(path) || return DataFrame()
    db = DuckDB.DB()
    try
        source = "read_csv('$(replace(path, "'" => "''"))', header = true, all_varchar = true, comment = '#')"
        columns = DataFrame(DuckDB.execute(db, "DESCRIBE SELECT * FROM $(source)")).column_name
        action = "action" in columns ? "coalesce(nullif(trim(action), ''), 'add')" : "'add'"
        return DataFrame(
            DuckDB.execute(
                db,
                "SELECT aemo_from::VARCHAR AS aemo_from, aemo_to::VARCHAR AS aemo_to, grid_from::VARCHAR AS grid_from, " *
                    "grid_to::VARCHAR AS grid_to, voltage_kv::DOUBLE AS voltage_kv, circuits::INTEGER AS circuits, " *
                    "rating_mva::DOUBLE AS rating_mva, length_km::DOUBLE AS length_km, note::VARCHAR AS note, " *
                    "$(action)::VARCHAR AS action FROM $(source)",
            ),
        )
    finally
        DuckDB.close(db)
    end
end

"""
    conflate_aemo_equipment!(con, raw_dir; holdout = false, overrides = AEMO_LINE_OVERRIDES_CSV,
        month = AEMO_NETWORK_MONTH, resistance_scale = RESISTANCE_SCALE) -> Nothing

Replace the OSM and GA circuit counts and the textbook ratings of the grid lines that lie on an
AEMO corridor (same voltage) with AEMO's: `circuits` becomes the corridor's circuit count and
`rating_mva` the sum of its circuits' normal ratings (a `LINE` named `REACTOR` is not a circuit); `r_pu` and `x_pu` scale by old over new circuits
and `b_pu` by new over old; `circuits_source` and `rating_source` read `AEMO` (a corridor without any
rated circuit keeps its inferred per-circuit rating times the new circuit count). A line shared by corridors with different values, or one of several
direct lines of a corridor, is left alone. Then the transformers are recomputed: one whose substation and
voltage pair [`read_aemo_network`](@ref) lists as `TRANS` units (matched with [`match_aemo_substations`](@ref),
only when a single candidate grid substation holds the pair) takes AEMO's unit count and, when any unit is
rated, its summed normal rating (`source = "AEMO"`, and `rating_source = "AEMO"` with a rating); the others
take the typical-value table with the units counted from the new line ratings. The reviewed override lines whose two substations are in the grid
and whose corridor AEMO lists but the grid lacks are added with source `AEMO`. The counts go to
`NETWORK_BUILD_REPORT`. Calling it again on the result changes nothing further.

# Arguments
- `con`: open database holding the network tables of [`build_network!`](@ref).
- `raw_dir`: directory holding AEMO's NETWORK CSV files; without them nothing changes.
- `holdout`: leave the deterministic holdout sample of corridors and of transformer groups ([`aemo_holdout`](@ref)) unconflated.
- `overrides`: CSV of reviewed override rows: `action = add` lines AEMO lists and the grid lacks, `action = set` the circuit count of the one grid line between two substations.
- `aliases`: CSV of substation aliases for [`match_aemo_substations`](@ref).
- `month`: archive month of the NETWORK files.
- `resistance_scale`: factor per resistance class of the retuned transformers and added lines, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `nothing`.
"""
function conflate_aemo_equipment!(
        con::DuckDB.DB, raw_dir::AbstractString; holdout::Bool = false,
        overrides::AbstractString = AEMO_LINE_OVERRIDES_CSV,
        aliases::AbstractString = AEMO_SUBSTATION_ALIASES_CSV, month::Date = AEMO_NETWORK_MONTH,
        resistance_scale::AbstractDict = RESISTANCE_SCALE,
    )
    network = read_aemo_network(raw_dir; month)
    if isnothing(network)
        @warn "AEMO NETWORK tables not found in $(raw_dir); line circuits and ratings are not conflated"
        return nothing
    end
    query(sql) = DataFrame(DuckDB.execute(con, sql))
    substations = query("SELECT * FROM NETWORK_SUBSTATION")
    buses = query("SELECT * FROM NETWORK_BUS")
    lines = query("SELECT * FROM NETWORK_LINE ORDER BY line_id")
    matches = match_aemo_substations(network.substations, substations; aliases)
    corridors = aemo_corridors(network.circuits, matches, substations, buses, lines)

    # A line takes the value of the one corridor claiming it; direct claims beat path claims.
    claims = Dict{Int, Vector{Int}}()
    for (i, c) in enumerate(eachrow(corridors))
        c.found || continue
        (holdout && c.holdout) && continue
        c.via == "direct" && length(c.line_rows) > 1 && continue
        for row in c.line_rows
            push!(get!(claims, row, Int[]), i)
        end
    end
    value(i) = (corridors.aemo_circuits[i], corridors.aemo_rated[i] > 0 ? corridors.aemo_rating[i] : NaN)
    conflated_lines = Set{Int}()
    conflated_corridors = Set{Int}()
    contested = 0
    for (row, ids) in claims
        direct = [i for i in ids if corridors.via[i] == "direct"]
        pool = isempty(direct) ? ids : direct
        if length(unique(value.(pool))) != 1
            contested += 1
            continue
        end
        circuits, rating = value(first(pool))
        old = lines.circuits[row]
        scale = old / circuits
        lines.r_pu[row] *= scale
        lines.x_pu[row] *= scale
        lines.b_pu[row] /= scale
        lines.circuits[row] = circuits
        lines.rating_mva[row] = isfinite(rating) ? rating : lines.rating_mva[row] / scale
        lines.circuits_source[row] = "AEMO"
        isfinite(rating) && (lines.rating_source[row] = "AEMO")
        push!(conflated_lines, row)
        union!(conflated_corridors, pool)
    end
    held_out = holdout ? count(c -> c.found && c.holdout, eachrow(corridors)) : 0

    set_circuits = _set_override_circuits!(lines, buses, overrides)
    added, skipped = _add_override_lines!(lines, corridors, network, substations, buses, overrides; resistance_scale)

    transformers = query("SELECT * FROM NETWORK_TRANSFORMER ORDER BY transformer_id")
    rating_at = Dict{Int, Float64}()
    for l in eachrow(lines), b in (l.from_bus, l.to_bus)
        rating_at[b] = max(get(rating_at, b, 0.0), l.rating_mva)
    end
    aemo_units = _match_aemo_transformers(network.transformers, matches, transformers, buses; holdout)
    retuned = 0
    for (i, t) in enumerate(eachrow(transformers))
        a = get(aemo_units.found, i, nothing)
        p = _transformer_parameters(
            t.primary_kv, t.secondary_kv, get(rating_at, t.to_bus, 0.0);
            units = isnothing(a) ? nothing : a.units, rating_mva = isnothing(a) ? NaN : a.rating_mva, resistance_scale,
        )
        source = isnothing(a) ? "INFERRED" : "AEMO"
        rating_source = isnothing(a) || !isfinite(a.rating_mva) ? "INFERRED" : "AEMO"
        (p.rating_mva == t.rating_mva && p.x_pu == t.x_pu && p.r_pu == t.r_pu && source == t.source) || (retuned += 1)
        t.r_pu, t.x_pu, t.rating_mva, t.units = p.r_pu, p.x_pu, p.rating_mva, p.units
        t.source, t.rating_source = source, rating_source
    end

    report = query("SELECT * FROM NETWORK_BUILD_REPORT")
    for (name, v, note) in (
            ("aemo_corridors_matched", count(c -> c.found, eachrow(corridors)), "AEMO corridors (substation pair and voltage) present in the grid"),
            ("aemo_corridors_conflated", length(conflated_corridors), "corridors whose lines took AEMO's circuits and ratings"),
            ("aemo_lines_conflated", length(conflated_lines), "grid lines on a conflated corridor"),
            ("aemo_lines_contested", contested, "lines on corridors with different AEMO values, left unconflated"),
            ("aemo_corridors_held_out", held_out, "corridors left unconflated by the holdout option"),
            ("aemo_override_lines_added", added, "lines of the reviewed overrides added"),
            ("aemo_override_lines_set", set_circuits, "grid lines whose circuit count a reviewed `set` override changed"),
            ("aemo_override_lines_skipped", skipped, "overrides whose substations, voltage or AEMO corridor are absent, or the grid already has the corridor"),
            ("aemo_transformers_retuned", retuned, "transformers whose parameters were recomputed from AEMO's units and the conflated line ratings"),
            ("aemo_transformers_matched", length(aemo_units.found), "grid transformers that took AEMO's unit count of their voltage pair"),
            ("aemo_transformers_rated", count(a -> isfinite(a.rating_mva), values(aemo_units.found)), "matched transformers that also took AEMO's normal rating"),
            ("aemo_transformers_ambiguous", aemo_units.ambiguous, "AEMO unit groups with several grid substations holding the pair, left unmatched"),
            ("aemo_transformers_held_out", aemo_units.held_out, "AEMO unit groups left unmatched by the holdout option"),
        )
        push!(report, (name, Float64(v), note))
    end
    _write_grid_table!(con, "NETWORK_LINE", lines)
    _write_grid_table!(con, "NETWORK_TRANSFORMER", transformers)
    _write_grid_table!(con, "NETWORK_BUILD_REPORT", report)
    return nothing
end

# Match AEMO's transformer groups (substation, hv, lv) to the grid transformers of the same substation and
# consecutive voltage pair. A group applies only when exactly one candidate grid substation of its AEMO
# substation holds the pair; groups of several AEMO substations on one grid substation add up.
# Returns `found` (transformer row => (units, rating_mva)), `ambiguous` and `held_out` counts.
function _match_aemo_transformers(groups::DataFrame, matches::DataFrame, transformers::DataFrame, buses::DataFrame; holdout::Bool = false)
    substation_of = Dict(zip(buses.bus_id, buses.substation_id))
    row_of = Dict{Tuple{String, Float64, Float64}, Int}()
    for (i, t) in enumerate(eachrow(transformers))
        row_of[(substation_of[t.from_bus], t.primary_kv, t.secondary_kv)] = i
    end
    candidates_of = Dict(zip(matches.SUBSTATIONID, matches.candidates))
    found = Dict{Int, NamedTuple{(:units, :rating_mva, :rated), Tuple{Int, Float64, Int}}}()
    ambiguous = held_out = 0
    for g in eachrow(groups)
        holes = [
            s for s in get(candidates_of, g.SUBSTATIONID, String[]) if haskey(row_of, (s, g.hv, g.lv))
        ]
        isempty(holes) && continue
        if length(holes) > 1
            ambiguous += 1
            continue
        end
        if holdout && aemo_holdout("$(g.SUBSTATIONID)|$(Int(g.hv))|$(Int(g.lv))")
            held_out += 1
            continue
        end
        i = row_of[(only(holes), g.hv, g.lv)]
        prev = get(found, i, (units = 0, rating_mva = 0.0, rated = 0))
        # Summed rating of the rated units, scaled to all units once at the end.
        mva = isfinite(g.rating_mva) ? g.rating_mva / g.units * g.rated : 0.0
        found[i] = (units = prev.units + g.units, rating_mva = prev.rating_mva + mva, rated = prev.rated + g.rated)
    end
    resolved = Dict(
        i => (units = f.units, rating_mva = f.rated == 0 ? NaN : f.rating_mva / f.rated * f.units)
            for (i, f) in found
    )
    return (; found = resolved, ambiguous, held_out)
end

# Append the override lines that apply to `lines`; returns the counts added and skipped.
function _add_override_lines!(lines, corridors, network, substations, buses, path; resistance_scale = RESISTANCE_SCALE)
    overrides = _read_line_overrides(path)
    isempty(overrides) && return (0, 0)
    ids = Set(substations.substation_id)
    bus_of = Dict((r.substation_id, r.voltage_kv) => r.bus_id for r in eachrow(buses))
    position = Dict((r.substation_id, r.voltage_kv) => (r.lon, r.lat) for r in eachrow(buses))
    listed = Set((r.from, r.to, r.kv) for r in eachrow(network.circuits))
    present = Set((r.from, r.to, r.kv) for r in eachrow(corridors) if r.found)
    names = Dict(zip(network.substations.SUBSTATIONID, network.substations.DESCRIPTION))
    added = skipped = 0
    for o in eachrow(filter(:action => ==("add"), overrides))
        a, b = minmax(o.aemo_from, o.aemo_to)
        valid = o.grid_from in ids && o.grid_to in ids && haskey(bus_of, (o.grid_from, o.voltage_kv)) &&
            haskey(bus_of, (o.grid_to, o.voltage_kv)) && (a, b, o.voltage_kv) in listed && !((a, b, o.voltage_kv) in present)
        if !valid
            skipped += 1
            continue
        end
        p1, p2 = position[(o.grid_from, o.voltage_kv)], position[(o.grid_to, o.voltage_kv)]
        length_km = coalesce(o.length_km, _AEMO_OVERRIDE_DETOUR * _haversine_km(p1..., p2...))
        p = _line_parameters(o.voltage_kv, length_km, o.circuits, false; resistance_scale)
        push!(
            lines, (
                "L$(nrow(lines) + 1)", "$(get(names, a, a)) to $(get(names, b, b))",
                bus_of[(o.grid_from, o.voltage_kv)], bus_of[(o.grid_to, o.voltage_kv)], o.voltage_kv, length_km,
                o.circuits, false, p.r_pu, p.x_pu, p.b_pu, coalesce(o.rating_mva, p.rating_mva), "AEMO", Int64[],
                missing, "AEMO", "AEMO", ismissing(o.rating_mva) ? "INFERRED" : "AEMO", missing,
            ),
        )
        added += 1
    end
    return added, skipped
end

# Apply the `set` overrides: the one grid line between the two substations at the voltage takes the stated circuit
# count (and rating when given), rescaling r, x and b as the conflation does. Returns the number of lines changed.
function _set_override_circuits!(lines, buses, path)
    overrides = filter(:action => ==("set"), _read_line_overrides(path))
    isempty(overrides) && return 0
    sub_of = Dict(zip(buses.bus_id, buses.substation_id))
    changed = 0
    for o in eachrow(overrides)
        rows = [
            i for (i, l) in enumerate(eachrow(lines)) if l.voltage_kv == o.voltage_kv &&
                Set((sub_of[l.from_bus], sub_of[l.to_bus])) == Set((o.grid_from, o.grid_to))
        ]
        (length(rows) == 1 && lines.circuits[only(rows)] != o.circuits) || continue
        row = only(rows)
        scale = lines.circuits[row] / o.circuits
        lines.r_pu[row] *= scale
        lines.x_pu[row] *= scale
        lines.b_pu[row] /= scale
        lines.rating_mva[row] = ismissing(o.rating_mva) ? lines.rating_mva[row] / scale : o.rating_mva
        lines.circuits[row] = o.circuits
        lines.circuits_source[row] = "AEMO"
        ismissing(o.rating_mva) || (lines.rating_source[row] = "AEMO")
        changed += 1
    end
    return changed
end
