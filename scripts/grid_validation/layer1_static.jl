# Layer 1: static checks of the grid cache against AEMO's own equipment list.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer1_static.jl [yyyy-mm]
# AEMO's NETWORK package (MMSDM) lists every line circuit at both end substations, with its voltage
# and ratings. Substations carry names but no coordinates, so they are matched to grid substations
# by name within a region; the script then measures substation coverage, circuit recall, circuit
# counts and ratings, and writes docs/analysis/grid-validation/layer1-static.md.
include(joinpath(@__DIR__, "common.jl"))
using .GridValidation
using DataFrames, Dates, Statistics, Printf

const MONTH = isempty(ARGS) ? Date(2025, 1, 1) : Date(ARGS[1] * "-01")
const VOLTAGES = [500.0, 330.0, 275.0, 220.0, 132.0, 110.0, 66.0]

active(df) = filter(r -> coalesce(r.VALIDTO, "9999") >= Dates.format(MONTH, dateformat"yyyy/mm/dd"), df)

# AEMO abbreviations expanded before token matching.
const ABBREVIATIONS = Dict("mt" => "mount", "pt" => "port", "nth" => "north", "sth" => "south", "st" => "saint", "ck" => "creek", "jct" => "junction", "hts" => "heights", "pk" => "park", "is" => "island")
expand(name) = ismissing(name) ? missing : join((get(ABBREVIATIONS, w, w) for w in split(lowercase(replace(String(name), r"[0-9]+\s*kv"i => " ", r"\bps\b"i => " ")))), " ")

function aemo_inventory()
    subs = active(mmsdm_table("NETWORK_SUBSTATIONDETAIL", MONTH))
    subs = combine(groupby(subs, :SUBSTATIONID), :DESCRIPTION => last => :DESCRIPTION, :REGIONID => last => :REGIONID)
    equipment = active(mmsdm_table("NETWORK_EQUIPMENTDETAIL", MONTH))
    lines = filter(r -> coalesce(r.EQUIPMENTTYPE, "") == "LINE", equipment)
    lines.kv = something.(tryparse.(Float64, coalesce.(lines.VOLTAGE, "")), NaN)
    ends = combine(groupby(unique(lines, [:EQUIPMENTID, :SUBSTATIONID]), :EQUIPMENTID), :SUBSTATIONID => (s -> [sort(collect(s))]) => :ends, :kv => maximum => :kv)
    circuits = filter(r -> length(r.ends) == 2 && r.kv >= 66, ends)
    circuits.from = first.(circuits.ends)
    circuits.to = last.(circuits.ends)
    ratings = active(mmsdm_table("NETWORK_STATICRATING", MONTH))
    ratings = filter(r -> r.EQUIPMENTTYPE == "LINE" && r.RATINGLEVEL == "NORM", ratings)
    ratings.value = something.(tryparse.(Float64, coalesce.(ratings.RATINGVALUE, "")), NaN)
    # A circuit has one rating per application (season, temperature); the median is a typical normal rating.
    rated = combine(groupby(ratings, :EQUIPMENTID), :value => (v -> median(filter(isfinite, v))) => :rating_mva)
    circuits = leftjoin(circuits, rated; on = :EQUIPMENTID)
    circuits = leftjoin(circuits, rename(subs[:, [:SUBSTATIONID, :REGIONID]], :SUBSTATIONID => :from); on = :from)
    return subs, circuits
end

# Every grid substation of the region whose name scores at least 0.5; OSM often has several
# (a terminal station and a zone substation share a name), so all are kept as candidates.
function match_substations(subs, grid_subs)
    grid_subs = filter(r -> r.kind != "junction" && !ismissing(r.name), grid_subs)
    by_region = Dict(k => g for (k, g) in pairs(groupby(grid_subs, :region)))
    rows = NamedTuple{(:SUBSTATIONID, :candidates, :similarity), Tuple{String, Vector{String}, Float64}}[]
    for r in eachrow(subs)
        region_subs = get(by_region, (region = coalesce(r.REGIONID, ""),), nothing)
        candidates, score = String[], 0.0
        if !isnothing(region_subs)
            target = expand(r.DESCRIPTION)
            for c in eachrow(region_subs)
                s = name_similarity(target, expand(c.name))
                s >= 0.5 && push!(candidates, c.substation_id)
                score = max(score, s)
            end
        end
        push!(rows, (; SUBSTATIONID = r.SUBSTATIONID, candidates, similarity = score))
    end
    return DataFrame(rows)
end

# Lines joining two candidate substation sets at a voltage, directly or through tees and unnamed
# single-voltage substations (switching or series-compensation stations).
function corridor(adjacency, bus_of, passable, s1s, s2s, kv)
    starts = unique(vcat((get(bus_of, (s, kv), Int[]) for s in s1s)...))
    targets = Set(vcat((get(bus_of, (s, kv), Int[]) for s in s2s)...))
    (isempty(starts) || isempty(targets)) && return (found = false, rating = NaN, circuits = 0)
    direct = [(l.rating_mva, l.circuits) for b in starts for (n, l) in get(adjacency, b, []) if n in targets]
    isempty(direct) || return (found = true, rating = sum(first.(direct)), circuits = sum(last.(direct)))
    seen, frontier = Set(starts), [(b, Inf, typemax(Int)) for b in starts]
    while !isempty(frontier)
        b, rating, circuits = popfirst!(frontier)
        for (n, l) in get(adjacency, b, [])
            n in seen && continue
            push!(seen, n)
            r, c = min(rating, l.rating_mva), min(circuits, l.circuits)
            n in targets && return (found = true, rating = r, circuits = c)
            passable[n] && push!(frontier, (n, r, c))
        end
    end
    return (found = false, rating = NaN, circuits = 0)
end

function main()
    buses = grid_query("SELECT b.bus_id, b.substation_id, b.voltage_kv, b.region, s.kind FROM NETWORK_BUS b JOIN NETWORK_SUBSTATION s USING (substation_id)")
    lines = grid_query("SELECT from_bus, to_bus, voltage_kv, length_km, circuits, rating_mva FROM NETWORK_LINE")
    grid_subs = grid_query("SELECT * FROM NETWORK_SUBSTATION")
    bus_of = Dict{Tuple{String, Float64}, Vector{Int}}()
    for r in eachrow(buses)
        push!(get!(bus_of, (r.substation_id, r.voltage_kv), Int[]), r.bus_id)
    end
    named = Dict(zip(grid_subs.substation_id, .!ismissing.(grid_subs.name)))
    voltages_at = Dict(k => length(unique(g.voltage_kv)) for (k, g) in pairs(groupby(buses, :substation_id)))
    passable = Dict(r.bus_id => r.kind == "junction" || (!named[r.substation_id] && voltages_at[(substation_id = r.substation_id,)] == 1) for r in eachrow(buses))
    region_of = Dict(zip(buses.bus_id, buses.region))
    adjacency = Dict{Int, Vector{Tuple{Int, NamedTuple}}}()
    for l in eachrow(lines)
        e = (rating_mva = l.rating_mva, circuits = l.circuits)
        push!(get!(adjacency, l.from_bus, []), (l.to_bus, e))
        push!(get!(adjacency, l.to_bus, []), (l.from_bus, e))
    end

    subs, circuits = aemo_inventory()
    matches = match_substations(subs, grid_subs)
    candidates_of = Dict(zip(matches.SUBSTATIONID, matches.candidates))
    circuits.grid_from = [get(candidates_of, s, String[]) for s in circuits.from]
    circuits.grid_to = [get(candidates_of, s, String[]) for s in circuits.to]

    # AEMO circuits between the same substation pair and voltage form one corridor.
    pairs_df = combine(
        groupby(circuits, [:from, :to, :kv, :REGIONID, :grid_from, :grid_to]),
        nrow => :aemo_circuits, :rating_mva => (v -> sum(skipmissing(v); init = 0.0)) => :aemo_rating,
    )
    pairs_df.both_matched = .!isempty.(pairs_df.grid_from) .& .!isempty.(pairs_df.grid_to)
    results = [r.both_matched ? corridor(adjacency, bus_of, passable, r.grid_from, r.grid_to, r.kv) : (found = false, rating = NaN, circuits = 0) for r in eachrow(pairs_df)]
    pairs_df.found = getfield.(results, :found)
    pairs_df.grid_rating = getfield.(results, :rating)
    pairs_df.grid_circuits = getfield.(results, :circuits)

    # 1. Grid inventory.
    lines.region = [region_of[b] for b in lines.from_bus]
    inventory = combine(groupby(filter(:voltage_kv => in(VOLTAGES), lines), [:region, :voltage_kv]), nrow => :lines, [:length_km, :circuits] => ((l, c) -> sum(l .* c)) => :circuit_km)
    sort!(inventory, [:region, order(:voltage_kv; rev = true)])

    # 2. Substation coverage: AEMO substations that end at least one 66 kV+ circuit.
    used = Set(vcat(circuits.from, circuits.to))
    msubs = leftjoin(filter(:SUBSTATIONID => in(used), subs), matches; on = :SUBSTATIONID)
    sub_cov = combine(groupby(msubs, :REGIONID), nrow => :aemo_substations, :candidates => (c -> count(!isempty, c)) => :matched)
    sub_cov.pct = pct.(sub_cov.matched, sub_cov.aemo_substations)

    # 3. Corridor recall by voltage: of AEMO corridors with both ends matched, the share present in the grid.
    recall = combine(
        groupby(filter(:kv => in(VOLTAGES), pairs_df), :kv), nrow => :aemo_corridors, :both_matched => sum => :both_ends_matched,
        [:both_matched, :found] => ((m, f) -> sum(m .& f)) => :found,
    )
    recall.recall_pct = pct.(recall.found, recall.both_ends_matched)
    sort!(recall, order(:kv; rev = true))
    recall_region = combine(groupby(filter(r -> r.both_matched && r.kv >= 220, pairs_df), :REGIONID), nrow => :corridors_220kV_plus, :found => sum => :found)
    recall_region.recall_pct = pct.(recall_region.found, recall_region.corridors_220kV_plus)

    # 4. Ratings and circuits on corridors found directly.
    rated = filter(r -> r.found && isfinite(r.grid_rating) && r.aemo_rating > 0, pairs_df)
    rated.ratio = rated.grid_rating ./ rated.aemo_rating
    rated.circuit_match = rated.grid_circuits .== rated.aemo_circuits
    q(v, p) = isempty(v) ? NaN : quantile(v, p)
    rating_stats = combine(
        groupby(filter(:kv => in(VOLTAGES), rated), :kv), nrow => :corridors,
        :ratio => (v -> q(v, 0.25)) => :ratio_p25, :ratio => median => :ratio_median, :ratio => (v -> q(v, 0.75)) => :ratio_p75,
        :circuit_match => (c -> pct(sum(c), length(c))) => :circuits_equal_pct,
    )
    sort!(rating_stats, order(:kv; rev = true))

    missing_hv = sort(filter(r -> r.both_matched && !r.found && r.kv >= 275, pairs_df), [:REGIONID, order(:kv; rev = true)])
    names_of = Dict(zip(subs.SUBSTATIONID, subs.DESCRIPTION))
    missing_hv.from_name = [get(names_of, s, s) for s in missing_hv.from]
    missing_hv.to_name = [get(names_of, s, s) for s in missing_hv.to]

    lines_out = String[
        "# Layer 1: grid against AEMO's equipment list",
        "",
        "Generated by `scripts/grid_validation/layer1_static.jl` on $(today()) from grid snapshot " *
            "$(last(grid_snapshots(CONFIG))) and the MMSDM `NETWORK` tables of $(Dates.format(MONTH, dateformat"yyyy-mm")).",
        "",
        "## Grid inventory (circuit-km by region and voltage)",
        "", md_table(inventory; digits = 0)...,
        "",
        "## AEMO substations matched to grid substations by name (substations ending a 66 kV+ circuit)",
        "", md_table(sub_cov; digits = 1)...,
        "",
        "## AEMO corridors present in the grid, by voltage",
        "",
        "A corridor is the set of AEMO circuits between two substations at one voltage. It is present when the grid joins any",
        "name candidates of the two substations at that voltage, directly or through tees and unnamed single-voltage substations.",
        "", md_table(recall; digits = 1)...,
        "", md_table(recall_region; digits = 1)...,
        "",
        "## Ratings and circuits of present corridors (grid thermal rating over AEMO normal rating)",
        "", md_table(rating_stats; digits = 2)...,
        "",
        "## Missing corridors at 275 kV and above (both ends matched)",
        "", md_table(first(missing_hv[:, [:REGIONID, :kv, :from_name, :to_name, :aemo_circuits]], 60); digits = 0)...,
    ]
    for (name, df) in (
            "layer1_inventory" => inventory, "layer1_substations" => sub_cov, "layer1_recall" => recall,
            "layer1_recall_region" => recall_region, "layer1_ratings" => rating_stats, "layer1_missing_hv" => missing_hv[:, [:REGIONID, :kv, :from_name, :to_name, :aemo_circuits]],
            "layer1_corridors" => transform(pairs_df[:, [:from, :to, :kv, :REGIONID, :aemo_circuits, :aemo_rating, :both_matched, :found, :grid_rating, :grid_circuits, :grid_from, :grid_to]], [:grid_from, :grid_to] .=> ByRow(c -> join(c, ";")); renamecols = false),
        )
        save_analysis(name, df)
    end
    write_report("layer1-static.md", lines_out)
    println(join(lines_out[1:min(end, 80)], "\n"))
    return
end

main()
