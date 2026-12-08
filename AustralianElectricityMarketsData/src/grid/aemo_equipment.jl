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
# Straight-line length of an override line without a known length is stretched by this factor.
const _AEMO_OVERRIDE_DETOUR = 1.2

"Reviewed AEMO substation to grid substation aliases for names the matcher cannot pair."
const _AEMO_SUBSTATION_ALIASES_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "substation_aliases.csv")

"Reviewed line overrides: AEMO circuits that OSM and GA miss, added to the grid by the build, and circuit counts it sets."
const _AEMO_LINE_OVERRIDES_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "line_overrides.csv")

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
        -> Union{Nothing, NamedTuple{(:substations, :circuits, :transformers, :transformers_recovered)}}

Read AEMO's NETWORK tables from `raw_dir` (see [`download_aemo_network`](@ref)): the substations, the line
circuits of 66 kV and above with two end substations, and the transformer unit groups.

A circuit AEMO lists at one end only takes its other end from its siblings of the same id stem and
voltage (`end_source = "sibling"`), or from the substation its description or AusNet id names
(`"description"`; see the matching rules in `docs/analysis/network-development.md`). A line listed once
per end, a line to a tee point and a line through a third substation are not filled. A circuit's rating
is the median of its normal static ratings, `NaN` when it has none. A transformer group is one row per
substation and nominal voltage pair of 66 kV and above, the pair being the first two voltages of the unit's
`VOLTAGE` snapped to the nearest NEM nominal voltage within 6 percent.

# Arguments
- `raw_dir`: directory holding the NETWORK CSV files.
- `month`: archive month of the files.

# Returns
- `nothing` when a file is absent, else a named tuple of `DataFrame`s:
  - `substations`: `SUBSTATIONID`, `DESCRIPTION`, `REGIONID`.
  - `circuits`: `EQUIPMENTID`, `from` and `to` (sorted substation ids), `kv`, `REGIONID` of the `from`
    end, `rating_mva`, `end_inferred` and `end_source` (`""` for a circuit listed at both ends).
  - `transformers`: `SUBSTATIONID`, `hv`, `lv`, `units`, `rated` (units with a rating) and `rating_mva`
    (the rated units' sum scaled to all units, `NaN` when none is rated).
  - `transformers_recovered`: the number of transformer units AEMO files under `N/A` that took a substation
    from their description (the name prefix of other units, a substation id, or one matching description).
"""
function read_aemo_network(raw_dir::AbstractString; month::Date = AEMO_NETWORK_MONTH)
    paths = [aemo_network_path(raw_dir, t, month) for t in _AEMO_NETWORK_TABLES]
    all(isfile, paths) || return nothing
    subs = _aemo_active(_read_mms_csv(paths[1]), month)
    subs = combine(
        groupby(subs, :SUBSTATIONID), :DESCRIPTION => last => :DESCRIPTION, :REGIONID => last => :REGIONID
    )
    equipment = _aemo_active(_read_mms_csv(paths[2]), month)
    equipment, recovered = _aemo_recover_transformer_substations(equipment, subs)
    lines = equipment[coalesce.(equipment.EQUIPMENTTYPE, "") .== "LINE", :]
    # AEMO files South East's series reactor to Tailem Bend as a `LINE` named `REACTOR`: not a circuit.
    lines = lines[.!occursin.(r"REACTOR"i, coalesce.(lines.EQUIPMENTID, "")), :]
    lines.kv = something.(tryparse.(Float64, coalesce.(lines.VOLTAGE, "")), NaN)
    ends = combine(
        groupby(unique(lines, [:EQUIPMENTID, :SUBSTATIONID]), :EQUIPMENTID),
        :SUBSTATIONID => (s -> [sort(collect(s))]) => :ends, :kv => maximum => :kv,
        :DESCRIPTION => first => :description,
    )
    ends.end_source = _aemo_infer_circuit_ends!(ends)
    _aemo_infer_description_ends!(ends, subs)
    circuits = ends[[length(e) == 2 && kv >= _AEMO_MIN_KV for (e, kv) in zip(ends.ends, ends.kv)], :]
    circuits.end_inferred = circuits.end_source .!= ""
    circuits.from = first.(circuits.ends)
    circuits.to = last.(circuits.ends)
    static_ratings = _aemo_active(_read_mms_csv(paths[3]), month)
    ratings = static_ratings[
        (coalesce.(static_ratings.EQUIPMENTTYPE, "") .== "LINE") .& (coalesce.(static_ratings.RATINGLEVEL, "") .== "NORM"), :,
    ]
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
        substations = subs, circuits = select(circuits, Not(:ends, :description)),
        transformers = _aemo_transformers(equipment, static_ratings), transformers_recovered = recovered,
    )
end

# AEMO registers a later parallel circuit (`<STEM>_2` next to `<STEM>_1`) with a row for one end substation only. Fill
# the missing end of such a circuit from its siblings: equipment ids of the same stem and voltage that carry both ends,
# when all of them join one substation pair that includes the known end. A stem that is only a voltage prefix
# (Queensland's `110KV_<feeder>`) names unrelated corridors and is never a sibling group. Returns the source of each
# row, `"sibling"` for a filled end and `""` for the others.
function _aemo_infer_circuit_ends!(ends::DataFrame)::Vector{String}
    pattern = r"^(.+)_(\d+)$"
    stems = [(m = match(pattern, e); isnothing(m) ? nothing : String(m.captures[1])) for e in ends.EQUIPMENTID]
    pairs = Dict{Tuple{String, Float64}, Set{Vector{String}}}()
    for (i, stem) in enumerate(stems)
        (isnothing(stem) || length(ends.ends[i]) != 2 || occursin(r"^\d+kv$"i, stem)) && continue
        push!(get!(pairs, (stem, ends.kv[i]), Set{Vector{String}}()), ends.ends[i])
    end
    source = fill("", nrow(ends))
    for (i, stem) in enumerate(stems)
        (isnothing(stem) || length(ends.ends[i]) != 1 || !(ends.kv[i] >= _AEMO_MIN_KV)) && continue
        siblings = get(pairs, (stem, ends.kv[i]), nothing)
        (isnothing(siblings) || length(siblings) != 1) && continue
        pair = only(siblings)
        (only(ends.ends[i]) in pair && !("N/A" in pair)) || continue
        ends.ends[i] = copy(pair)
        source[i] = "sibling"
    end
    return source
end

# Name tokens, nominal voltage and region of each AEMO substation, and the substations of each region.
function _aemo_substation_index(subs::DataFrame)
    ids = String.(subs.SUBSTATIONID)
    tokens = Dict(id => _aemo_name_tokens(n) for (id, n) in zip(ids, subs.DESCRIPTION))
    kv = Dict(
        id => (m = match(r"(\d+(?:\.\d+)?)\s*kv"i, coalesce(n, "")); isnothing(m) ? NaN : parse(Float64, m.captures[1]))
            for (id, n) in zip(ids, subs.DESCRIPTION)
    )
    region = Dict(id => String(r) for (id, r) in zip(ids, subs.REGIONID) if !ismissing(r))
    by_region = Dict{String, Vector{String}}()
    for id in ids
        (haskey(region, id) && !isempty(tokens[id])) && push!(get!(by_region, region[id], String[]), id)
    end
    return (; tokens, kv, region, by_region)
end

# Line number of an equipment id: the id without its `<kv>KV_` prefix and its `/<n>` suffix. AEMO lists a line that
# passes a tee point as one id per end (`TU_MB_NN1/1`, `TU_MB_NN1/3`, `94J`, `94J/2`), each with one substation.
_aemo_line_stem(id::AbstractString)::String = replace(String(id), r"^\d+kv_"i => "", r"/\w+$" => "")

# Fill the missing end of a one-ended circuit of 66 kV and above, left by `_aemo_infer_circuit_ends!`, with the substation
# `_aemo_resolve_end` finds in its description or id. The known end must be named in the description too, and the other end
# must match one substation of the region. A line AEMO lists once per end (same line number, or same description, voltage and
# substation pair) is one circuit: the first id in order fills, and none does when a two-ended circuit of that line number exists. Marks
# the filled rows `"description"` in `ends.end_source` and returns `ends`.
function _aemo_infer_description_ends!(ends::DataFrame, subs::DataFrame)::DataFrame
    index = _aemo_substation_index(subs)
    seen = Set(
        (_aemo_line_stem(id), kv, e) for (id, kv, e) in zip(ends.EQUIPMENTID, ends.kv, ends.ends) if length(e) == 2
    )
    listed = Set{Tuple{String, Float64, Vector{String}}}()
    for i in sortperm(ends.EQUIPMENTID)
        (length(ends.ends[i]) == 1 && ends.kv[i] >= _AEMO_MIN_KV) || continue
        known = only(ends.ends[i])
        resolved = _aemo_resolve_end(ends.EQUIPMENTID[i], known, ends.description[i], ends.kv[i], index)
        isempty(resolved.other) && continue
        pair = sort([known, resolved.other])
        key = (_aemo_line_stem(ends.EQUIPMENTID[i]), ends.kv[i], pair)
        described = (lowercase(strip(coalesce(ends.description[i], ""))), ends.kv[i], pair)
        (key in seen || described in listed) && continue
        push!(seen, key)
        push!(listed, described)
        ends.ends[i] = pair
        ends.end_source[i] = "description"
    end
    return ends
end

const _AEMO_NOMINAL_KV = [500.0, 330.0, 275.0, 220.0, 132.0, 110.0, 66.0]

# Nominal NEM voltage within 6 percent of the text `v`, or NaN.
function _aemo_nominal_kv(v)::Float64
    x = tryparse(Float64, coalesce(v, ""))
    isnothing(x) && return NaN
    best = _AEMO_NOMINAL_KV[argmin(abs.(_AEMO_NOMINAL_KV .- x))]
    return abs(best - x) / best <= 0.06 ? best : NaN
end

# Station-name prefix and unit token of a transformer description: `S Morang H1 330/220kV XFMR` gives
# (`S Morang`, `H1`). The unit token is empty when the name is a single word before the voltage.
function _aemo_transformer_name(description)::Tuple{String, String}
    words = split(coalesce(description, ""))
    i = findfirst(w -> occursin(r"^\d+(\.\d+)?/", w), words)
    (isnothing(i) || i < 2) && return ("", "")
    i == 2 && return (String(words[1]), "")
    return (join(words[1:(i - 2)], " "), String(words[i - 1]))
end

# Give the TRANS rows AEMO files under `N/A` the substation their description names, in order: the substation of the other
# TRANS rows with the same name prefix when they all agree, a substation id equal to the squashed upper-case prefix, the one
# substation whose description matches the prefix. A row left unresolved keeps `N/A`. An `N/A` equipment id takes the unit
# token. Returns the equipment table and the number of rows recovered.
function _aemo_recover_transformer_substations(equipment::DataFrame, subs::DataFrame)
    equipment = copy(equipment)
    trans = coalesce.(equipment.EQUIPMENTTYPE, "") .== "TRANS"
    unknown = coalesce.(equipment.SUBSTATIONID, "N/A") .== "N/A"
    known = Dict{String, Set{String}}()
    for i in findall(trans .& .!unknown)
        prefix = lowercase(first(_aemo_transformer_name(equipment.DESCRIPTION[i])))
        isempty(prefix) || push!(get!(known, prefix, Set{String}()), equipment.SUBSTATIONID[i])
    end
    ids = Set(String.(subs.SUBSTATIONID))
    tokens = _aemo_substation_index(subs).tokens
    taken = Set(
        (s, e) for (s, e) in zip(equipment.SUBSTATIONID[trans .& .!unknown], equipment.EQUIPMENTID[trans .& .!unknown])
    )
    recovered = 0
    for i in findall(trans .& unknown)
        prefix, unit = _aemo_transformer_name(equipment.DESCRIPTION[i])
        isempty(prefix) && continue
        peers = get(known, lowercase(prefix), Set{String}())
        squashed = uppercase(replace(prefix, " " => ""))
        found = if length(peers) == 1
            only(peers)
        elseif squashed in ids
            squashed
        else
            hits = [id for (id, name) in tokens if _aemo_side_matches(prefix, name)]
            length(hits) == 1 ? only(hits) : ""
        end
        isempty(found) && continue
        id = coalesce(equipment.EQUIPMENTID[i], "N/A")
        id == "N/A" && (id = isempty(unit) ? prefix : unit)
        (found, id) in taken && (id = coalesce(equipment.DESCRIPTION[i], id))
        push!(taken, (found, id))
        equipment.SUBSTATIONID[i] = found
        equipment.EQUIPMENTID[i] = id
        recovered += 1
    end
    return equipment, recovered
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

# Lower-case alphabetic tokens of a substation name without generic words, abbreviations expanded. A one-letter word
# is dropped unless `initials`, which a description side keeps (`Sydney N` for Sydney North).
function _aemo_name_tokens(name; initials::Bool = false)::Vector{String}
    ismissing(name) && return String[]
    text = replace(String(name), r"[0-9]+\s*kv"i => " ", r"\bps\b"i => " ")
    words = split(lowercase(replace(text, r"[^A-Za-z ]" => " ")))
    expanded = [get(_AEMO_ABBREVIATIONS, String(w), String(w)) for w in words]
    return [w for w in expanded if (initials || length(w) > 1) && !(w in _AEMO_STOP_WORDS)]
end

# Jaccard similarity of the token sets of two names, in [0, 1].
function _aemo_name_similarity(a, b)::Float64
    ta, tb = Set(_aemo_name_tokens(a)), Set(_aemo_name_tokens(b))
    (isempty(ta) || isempty(tb)) && return 0.0
    return length(intersect(ta, tb)) / length(union(ta, tb))
end

# Words of a line description that name its ends: voltage, the word LINE, circuit numbers and digits removed, split at
# hyphens into segments of words (a name keeps its underscores as spaces).
function _aemo_description_segments(description)::Vector{Vector{String}}
    ismissing(description) && return Vector{String}[]
    text = replace(String(description), r"\d+\s*kv"i => " ", r"\bno\.?\s*\d+"i => " ", r"\bline\b"i => " ", r"\b\d+[A-Za-z]{0,2}\b" => " ", r"\d+" => " ")
    segments = [split(replace(s, r"[^A-Za-z-]" => " ")) for s in split(text, '-')]
    segments = [String.(s) for s in segments if !isempty(s)]
    return segments
end

# Whether the abbreviated description word `d` stands for the name word `w`: equal, its initial, a prefix of it (3 letters
# or more) or a subsequence of it with the same first letter (3 letters or more), as in `Wlkmin` for `walkamin`.
function _aemo_word_match(d::AbstractString, w::AbstractString)::Bool
    d == w && return true
    length(d) == 1 && return first(d) == first(w)
    length(d) >= 3 && startswith(w, d) && return true
    return length(d) >= 3 && length(d) < length(w) && first(d) == first(w) && _is_subsequence(d, w)
end

# Whether the characters of `d` occur in order in `w`.
function _is_subsequence(d::AbstractString, w::AbstractString)::Bool
    position = firstindex(w)
    for c in d
        found = findnext(==(c), w, position)
        isnothing(found) && return false
        position = nextind(w, found)
    end
    return true
end

# Whether `d` is a subsequence of `w` that starts and ends with the same letters.
function _aemo_squashed_match(d::AbstractString, w::AbstractString)::Bool
    return first(d) == first(w) && last(d) == last(w) && _is_subsequence(d, w)
end

# Whether the words of a description side name the substation with name tokens `name`: every word matches a distinct
# token and every token is matched, or a single run-together word (`WestrnDwns`) is a squashed form of two or more tokens.
function _aemo_side_matches(side::AbstractString, name::Vector{String})::Bool
    words = _aemo_name_tokens(side; initials = true)
    isempty(words) && return false
    if length(words) == 1
        length(only(words)) == 1 && return false
        length(name) >= 2 && length(only(words)) >= 6 && _aemo_squashed_match(only(words), join(name)) && return true
    end
    length(words) == length(name) || return false
    remaining = copy(name)
    for d in words
        i = findfirst(w -> _aemo_word_match(d, w), remaining)
        isnothing(i) && return false
        deleteat!(remaining, i)
    end
    return true
end

# Splits of a description into (end, end): one for two hyphen-separated segments, every word boundary for a
# single segment, none for three or more (a line through a tee or a third substation).
function _aemo_description_splits(description)::Vector{Tuple{String, String}}
    segments = _aemo_description_segments(description)
    length(segments) == 2 && return [(join(segments[1], " "), join(segments[2], " "))]
    length(segments) != 1 && return Tuple{String, String}[]
    words = only(segments)
    return [(join(words[1:p], " "), join(words[(p + 1):end], " ")) for p in 1:(length(words) - 1)]
end

# Whether an id or description marks a line to a tee point (`BRIRED_T`, `HWPS_TEE1_220`, `Cabooltr-T`), which joins no
# second substation.
function _aemo_is_tee(id::AbstractString, description)::Bool
    occursin(r"(^|_)T(_|\d|$)|TEE"i, id) && return true
    ismissing(description) && return false
    return occursin(r"(-|\s)T(-|\s|$)|\btee\b"i, String(description))
end

# Other end of the one-ended circuit of equipment `id` with end `known`, from its description or, for AusNet's
# `<CODE>_<CODE>[<n>]_<kv>` ids, from the codes of its id, as (end, status). `subs` has `name`, `region`, `kv` per id and
# `tokens`; `status` says why no end is returned.
function _aemo_resolve_end(id::AbstractString, known::AbstractString, description, kv::Real, subs)
    haskey(subs.region, known) || return (; other = "", status = :known_unlisted)
    region = subs.region[known]
    code = match(r"^([A-Z]+)_([A-Z]+)\d?_\d+$", id)
    if !isnothing(code)
        a, b = String(code.captures[1]), String(code.captures[2])
        other = known == a ? b : (known == b ? a : "")
        if get(subs.region, other, "") == region
            # Two ids of one site (`Morwell Ps 66kV` and `Morwell 220kV`) are joined by a transformer, not a line.
            Set(subs.tokens[other]) == Set(subs.tokens[known]) && return (; other = "", status = :same_site)
            return (; other, status = :resolved_code)
        end
    end
    _aemo_is_tee(id, description) && return (; other = "", status = :tee)
    splits = _aemo_description_splits(description)
    isempty(splits) && return (; other = "", status = :tee)
    known_tokens = subs.tokens[known]
    found = Set{String}()
    other_named = false
    consistent = false
    for (x, y) in splits, (side, rest) in ((x, y), (y, x))
        _aemo_side_matches(side, known_tokens) || continue
        consistent = true
        isempty(_aemo_name_tokens(rest)) && continue
        other_named = true
        candidates = [s for s in subs.by_region[region] if s != known && _aemo_side_matches(rest, subs.tokens[s])]
        if length(candidates) > 1
            same_kv = [s for s in candidates if subs.kv[s] == kv]
            length(same_kv) == 1 && (candidates = same_kv)
        end
        length(candidates) > 1 && return (; other = "", status = :ambiguous)
        union!(found, candidates)
    end
    consistent || return (; other = "", status = :known_end_absent)
    length(found) > 1 && return (; other = "", status = :ambiguous)
    isempty(found) && return (; other = "", status = other_named ? :other_unmatched : :tee)
    other = only(found)
    Set(subs.tokens[other]) == Set(known_tokens) && return (; other = "", status = :same_site)
    return (; other, status = :resolved_description)
end

"""
    match_aemo_substations(aemo_substations, grid_substations; aliases = _AEMO_SUBSTATION_ALIASES_CSV) -> DataFrame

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
        aliases::AbstractString = _AEMO_SUBSTATION_ALIASES_CSV,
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
    aemo_corridors(circuits, matches, grid_substations, buses, lines; relaxed = true, through = true) -> DataFrame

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
- `through`: with `relaxed`, also allow passing through matched substations, for corridors found no other way.

# Returns
- `DataFrame` with `from`, `to`, `kv`, `REGIONID`, `aemo_circuits`, `aemo_rated` (circuits with a rating),
  `aemo_rating` (the rated circuits' sum, scaled to all circuits), `key`, `holdout`, `grid_from`, `grid_to`,
  `both_matched`, `found`, `via`, `line_rows` (rows of `lines` the corridor runs along), `grid_rating` (the
  parallel sum of direct lines, else the minimum along the path) and `grid_circuits` (likewise).
"""
function aemo_corridors(
        circuits::DataFrame, matches::DataFrame, grid_substations::DataFrame, buses::DataFrame,
        lines::DataFrame; relaxed::Bool = true, through::Bool = true,
    )::DataFrame
    candidates_of = Dict(zip(matches.SUBSTATIONID, matches.candidates))
    corridors = copy(circuits)
    corridors.grid_from = [get(candidates_of, s, String[]) for s in corridors.from]
    corridors.grid_to = [get(candidates_of, s, String[]) for s in corridors.to]
    rated = [isfinite(r) for r in corridors.rating_mva]
    corridors.rated = Int.(rated)
    corridors.described = Int.(corridors.end_source .== "description")
    corridors.rating = [r ? v : 0.0 for (r, v) in zip(rated, corridors.rating_mva)]
    corridors = combine(
        groupby(corridors, [:from, :to, :kv, :REGIONID, :grid_from, :grid_to]),
        nrow => :aemo_circuits, :rated => sum => :aemo_rated, :rating => sum => :rating_sum, :described => sum => :aemo_described,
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
    passing_at = Dict{Float64, Set{Int}}()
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
            if isnothing(rows) && through
                # A through circuit: AEMO lists the corridor between two substations while the grid line passes
                # (and may end circuits at) matched substations in between.
                passing = get!(passing_at, kv) do
                    Set{Int}(r.bus_id for r in eachrow(buses) if r.voltage_kv == kv && r.bus_id ∉ free)
                end
                rows = _corridor_walk(
                    adjacency, starts, targets, free, passing, _AEMO_MAX_RELAXED_HOPS,
                    _AEMO_PATH_RATIO * straight + _AEMO_PATH_SLACK_KM,
                )
                kind = "through"
            end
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
    _conflate_aemo_equipment!(con, raw_dir; holdout = false, overrides = _AEMO_LINE_OVERRIDES_CSV,
        aliases = _AEMO_SUBSTATION_ALIASES_CSV, month = AEMO_NETWORK_MONTH, resistance_scale = RESISTANCE_SCALE)

Replace the OSM and GA circuit counts and textbook ratings of the grid lines on an AEMO corridor (same voltage)
with AEMO's, retune the transformers and add the reviewed override lines. Calling it again changes nothing further.

A line on a corridor takes `circuits` and `rating_mva` (the sum of the circuits' normal ratings) from it,
rescales `r_pu` and `x_pu` by old over new circuits and `b_pu` by new over old, and reads `AEMO` in
`circuits_source` and `rating_source`; a corridor with no rated circuit keeps the line's per-circuit rating times
the new circuit count. A line whose OSM or GA tag counts more circuits than its corridor, and that other
corridors run along (through circuits), takes the sum of those corridors' circuits capped at the tag. A line
shared by corridors with different values, one of several direct lines of a corridor, and a line whose tag counts
more circuits than a corridor with description-derived circuits lists, are left alone.

A transformer whose substation and voltage pair [`read_aemo_network`](@ref) lists (matched through
[`match_aemo_substations`](@ref), and only when one candidate grid substation holds the pair) takes AEMO's unit
count and, when any unit is rated, its summed normal rating; the others use the typical-value table with the
units counted from the new line ratings. The counts go to `NETWORK_BUILD_REPORT`.

# Arguments
- `con`: open database holding the network tables of `_build_network!`.
- `raw_dir`: directory holding AEMO's NETWORK CSV files; without them nothing changes.
- `holdout`: leave the deterministic holdout sample of corridors and transformer groups ([`aemo_holdout`](@ref)) unconflated.
- `overrides`: CSV of reviewed override rows: `action = add` adds a line AEMO lists and the grid lacks, `action = set` sets the circuit count of the one grid line between two substations.
- `aliases`: CSV of substation aliases for [`match_aemo_substations`](@ref).
- `month`: archive month of the NETWORK files.
- `resistance_scale`: factor per resistance class of the retuned transformers and added lines, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `nothing`.
"""
function _conflate_aemo_equipment!(
        con::DuckDB.DB, raw_dir::AbstractString; holdout::Bool = false,
        overrides::AbstractString = _AEMO_LINE_OVERRIDES_CSV,
        aliases::AbstractString = _AEMO_SUBSTATION_ALIASES_CSV, month::Date = AEMO_NETWORK_MONTH,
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
    through_claims = Dict{Int, Vector{Int}}()
    for (i, c) in enumerate(eachrow(corridors))
        c.found || continue
        (holdout && c.holdout) && continue
        c.via == "direct" && length(c.line_rows) > 1 && continue
        for row in c.line_rows
            push!(get!(c.via == "through" ? through_claims : claims, row, Int[]), i)
        end
    end
    # A line only through corridors claim takes the corridor with the most circuits.
    for (row, ids) in through_claims
        haskey(claims, row) || (claims[row] = [ids[argmax(corridors.aemo_circuits[ids])]])
    end
    value(i) = (corridors.aemo_circuits[i], corridors.aemo_rated[i] > 0 ? corridors.aemo_rating[i] : NaN)
    conflated_lines = Set{Int}()
    conflated_corridors = Set{Int}()
    contested = 0
    through_lines = 0
    kept = 0
    for (row, ids) in claims
        direct = [i for i in ids if corridors.via[i] == "direct"]
        pool = isempty(direct) ? ids : direct
        old = lines.circuits[row]
        if length(unique(value.(pool))) != 1
            contested += 1
            continue
        end
        circuits, rating = value(first(pool))
        others = unique(get(through_claims, row, Int[]))
        # A line the OSM or GA tag counts more circuits on than its corridors list also carries the through circuits of the
        # corridors found only by passing matched substations: take the sum over all of them, capped at the tag.
        if circuits < old && lines.circuits_source[row] in ("OSM", "GA") && !isempty(others)
            members = vcat(unique(ids), others)
            total = sum(corridors.aemo_circuits[members])
            circuits = min(old, total)
            rated = [corridors.aemo_rated[i] > 0 for i in members]
            rating = all(rated) ? sum(corridors.aemo_rating[members]) * circuits / total : NaN
            through_lines += 1
        end
        # Circuits recovered from descriptions may be a subset of a corridor's: when all corridors on the line have some, they do not lower an OSM or GA tag.
        if circuits < old && lines.circuits_source[row] in ("OSM", "GA") && all(corridors.aemo_described[unique(ids)] .> 0)
            kept += 1
            continue
        end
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
            ("aemo_lines_through", through_lines, "lines whose circuit count would fall below the OSM or GA tag and takes the through circuits of other corridors on the line"),
            ("aemo_lines_kept", kept, "lines whose OSM or GA circuit count stays because the corridor's circuits come partly from descriptions and are fewer"),
            ("aemo_lines_contested", contested, "lines on corridors with different AEMO values, left unconflated"),
            ("aemo_corridors_held_out", held_out, "corridors left unconflated by the holdout option"),
            ("aemo_override_lines_added", added, "lines of the reviewed overrides added"),
            ("aemo_override_lines_set", set_circuits, "grid lines whose circuit count a reviewed `set` override changed"),
            ("aemo_override_lines_skipped", skipped, "overrides whose substations, voltage or AEMO corridor are absent, or the grid already has the corridor"),
            ("aemo_transformers_retuned", retuned, "transformers whose parameters were recomputed from AEMO's units and the conflated line ratings"),
            ("aemo_transformers_recovered", network.transformers_recovered, "AEMO transformer units filed under no substation that took the substation their description names"),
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
