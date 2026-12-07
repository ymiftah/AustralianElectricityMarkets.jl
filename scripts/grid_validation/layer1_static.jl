# Layer 1: static checks of the grid cache against AEMO's own equipment list.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer1_static.jl
# AEMO's NETWORK package (MMSDM) lists every line circuit at both end substations, with its voltage
# and ratings. The matching of AEMO substations and corridors to the grid lives in
# AustralianElectricityMarketsData (src/grid/aemo_equipment.jl), the code the grid build conflates with;
# this script measures substation coverage, corridor recall, circuit counts and ratings, separating
# the corridors the build left out of the conflation (holdout) from those it conflated, and writes
# docs/analysis/grid-validation/layer1-static.md.
include(joinpath(@__DIR__, "common.jl"))
using .GridValidation
using AustralianElectricityMarketsData
using DataFrames, Dates, Statistics, Printf

const AEMData = AustralianElectricityMarketsData
const VOLTAGES = [500.0, 330.0, 275.0, 220.0, 132.0, 110.0, 66.0]

# AEMO nodes that are not substations: tees, line pockets and power-station connection nodes.
is_non_substation(id, name) = occursin(r"TEE$|^LINPKT"i, id) || occursin(r"\btee\b|\bps\b|power station|wind ?farm|solar farm"i, coalesce(name, ""))

function main()
    raw_dir = joinpath(dirname(GridValidation.grid_cache_path(CONFIG)), "raw")
    all(isfile, [AEMData.aemo_network_path(raw_dir, t) for t in ("SUBSTATIONDETAIL", "EQUIPMENTDETAIL", "STATICRATING")]) ||
        AEMData.download_aemo_network(raw_dir)
    subs, circuits = values(AEMData.read_aemo_network(raw_dir))
    grid_subs = grid_query("SELECT * FROM NETWORK_SUBSTATION")
    buses = grid_query("SELECT * FROM NETWORK_BUS")
    lines = grid_query("SELECT * FROM NETWORK_LINE ORDER BY line_id")
    meta = grid_query("SELECT key, value FROM GRID_METADATA")
    metadata = Dict(zip(meta.key, meta.value))
    build_report = grid_query("SELECT metric, value FROM NETWORK_BUILD_REPORT")
    report = Dict(zip(build_report.metric, build_report.value))
    conflated_build = get(metadata, "aemo_conflation", "false") == "true"
    holdout_build = get(metadata, "aemo_holdout", "false") == "true"
    matches = AEMData.match_aemo_substations(subs, grid_subs)
    corridors = AEMData.aemo_corridors(circuits, matches, grid_subs, buses, lines)
    plain = AEMData.aemo_corridors(circuits, matches, grid_subs, buses, lines; relaxed = false)
    corridors.via_plain = plain.via
    pairs_df = corridors
    names_of = Dict(zip(subs.SUBSTATIONID, subs.DESCRIPTION))

    # 1. Grid inventory.
    region_of = Dict(zip(buses.bus_id, buses.region))
    lines.region = [region_of[b] for b in lines.from_bus]
    inventory = combine(groupby(filter(:voltage_kv => in(VOLTAGES), lines), [:region, :voltage_kv]), nrow => :lines, [:length_km, :circuits] => ((l, c) -> sum(l .* c)) => :circuit_km)
    sort!(inventory, [:region, order(:voltage_kv; rev = true)])

    # 2. Substation coverage: AEMO substations that end at least one 66 kV+ circuit.
    used = Set(vcat(circuits.from, circuits.to))
    msubs = leftjoin(filter(:SUBSTATIONID => in(used), subs), matches; on = :SUBSTATIONID)
    msubs.non_substation = is_non_substation.(msubs.SUBSTATIONID, msubs.DESCRIPTION)
    cover(df) = combine(groupby(df, :REGIONID), nrow => :aemo_nodes, :candidates => (c -> count(!isempty, c)) => :matched)
    sub_cov = cover(msubs)
    sub_cov.pct = pct.(sub_cov.matched, sub_cov.aemo_nodes)
    only_subs = cover(filter(:non_substation => !, msubs))
    only_subs.pct_substations_only = pct.(only_subs.matched, only_subs.aemo_nodes)
    sub_cov = leftjoin(sub_cov, rename(only_subs, :aemo_nodes => :substations_only, :matched => :matched_substations_only); on = :REGIONID)
    excluded = sort(msubs[msubs.non_substation, [:REGIONID, :SUBSTATIONID, :DESCRIPTION, :candidates]], [:REGIONID, :SUBSTATIONID])
    excluded.matched = .!isempty.(excluded.candidates)
    excluded = excluded[:, [:REGIONID, :SUBSTATIONID, :DESCRIPTION, :matched]]

    # 3. Corridor recall by voltage: tees only, then with the relaxed pass-through, and the corridors each adds.
    recall = combine(
        groupby(filter(:kv => in(VOLTAGES), pairs_df), :kv), nrow => :aemo_corridors, :both_matched => sum => :both_ends_matched,
        :via_plain => (v -> count(!isempty, v)) => :found_tees_only,
        :via => (v -> count(==("relaxed"), v)) => :added_by_relaxation,
        :via => (v -> count(==("through"), v)) => :added_by_through,
        :found => sum => :found,
    )
    recall.recall_tees_only_pct = pct.(recall.found_tees_only, recall.both_ends_matched)
    recall.recall_pct = pct.(recall.found, recall.both_ends_matched)
    recall.recall_without_through_pct = pct.(recall.found .- recall.added_by_through, recall.both_ends_matched)
    sort!(recall, order(:kv; rev = true))
    recall_region = combine(
        groupby(filter(r -> r.both_matched && r.kv >= 220, pairs_df), :REGIONID), nrow => :corridors_220kV_plus,
        :via_plain => (v -> count(!isempty, v)) => :found_tees_only, :found => sum => :found,
    )
    recall_region.recall_tees_only_pct = pct.(recall_region.found_tees_only, recall_region.corridors_220kV_plus)
    recall_region.recall_pct = pct.(recall_region.found, recall_region.corridors_220kV_plus)

    # 4. Ratings and circuits of present corridors, by what the build did to them.
    hascol = "circuits_source" in names(lines) && "rating_source" in names(lines)
    on_aemo(rows) = hascol && !isempty(rows) && all(r -> lines.circuits_source[r] == "AEMO" && lines.rating_source[r] == "AEMO", rows)
    pairs_df.class = [!r.found ? "" : on_aemo(r.line_rows) ? "conflated" : r.holdout ? "held_out" : "other" for r in eachrow(pairs_df)]
    rated = filter(r -> r.found && isfinite(r.grid_rating) && r.aemo_rating > 0, pairs_df)
    rated.ratio = rated.grid_rating ./ rated.aemo_rating
    rated.circuit_match = rated.grid_circuits .== rated.aemo_circuits
    q(v, p) = isempty(v) ? NaN : quantile(v, p)
    stats(df) = isempty(df) ? DataFrame(kv = Float64[]) : combine(
            groupby(filter(:kv => in(VOLTAGES), df), :kv), nrow => :corridors,
            :ratio => (v -> q(v, 0.25)) => :ratio_p25, :ratio => median => :ratio_median, :ratio => (v -> q(v, 0.75)) => :ratio_p75,
            :circuit_match => (c -> pct(sum(c), length(c))) => :circuits_equal_pct,
        )
    overall(df) = combine(df, nrow => :corridors, :ratio => median => :ratio_median, :circuit_match => (c -> pct(sum(c), length(c))) => :circuits_equal_pct)
    classes = ["held_out", "conflated", "other"]
    stats_by = Dict(c => sort(stats(filter(:class => ==(c), rated)), :kv; rev = true) for c in classes)
    rating_stats = sort(stats(filter(:class => !=("conflated"), rated)), :kv; rev = true)
    totals = vcat([insertcols(overall(filter(:class => ==(c), rated)), 1, :class => c) for c in classes if any(rated.class .== c)]...)

    missing_hv = sort(filter(r -> !r.found && r.kv >= 220, pairs_df), [:REGIONID, order(:kv; rev = true)])
    missing_hv.from_name = [get(names_of, s, s) for s in missing_hv.from]
    missing_hv.to_name = [get(names_of, s, s) for s in missing_hv.to]
    missing_hv.reason = [r.both_matched ? "both ends matched, no path" : (isempty(r.grid_from) && isempty(r.grid_to) ? "neither end matched" : "one end unmatched") for r in eachrow(missing_hv)]
    gaps = missing_hv[missing_hv.both_matched, :]
    aemo_metrics = sort([k for k in keys(report) if startswith(k, "aemo_")])

    build = "conflation $(conflated_build ? "on" : "off"), holdout $(holdout_build ? "on" : "off")"
    lines_out = String[
        "# Layer 1: grid against AEMO's equipment list",
        "",
        "Generated by `scripts/grid_validation/layer1_static.jl` on $(today()) from grid snapshot " *
            "$(last(grid_snapshots(CONFIG))) ($build) and the MMSDM `NETWORK` tables of $(Dates.format(AEMData.AEMO_NETWORK_MONTH, dateformat"yyyy-mm")).",
        "",
        "## Grid inventory (circuit-km by region and voltage)",
        "", md_table(inventory; digits = 0)...,
        "",
        "## AEMO substations matched to grid substations (nodes ending a 66 kV+ circuit)",
        "",
        "Names are matched within a region (token Jaccard of at least 0.5) after the reviewed alias table. `substations_only` leaves out",
        "AEMO nodes that are not substations: tees, line pockets and power-station nodes, by name.",
        "", md_table(sub_cov; digits = 1)...,
        "",
        "Excluded as non-substation nodes:",
        "", md_table(excluded; digits = 0)...,
        "",
        "## AEMO corridors present in the grid, by voltage",
        "",
        "A corridor is the set of AEMO circuits between two substations at one voltage. It is present when the grid joins any",
        "name candidates of the two substations at that voltage directly or through tees and unnamed single-voltage substations",
        "(`found_tees_only`), or also through at most three grid substations that match no AEMO name over a path of at most",
        "1.5 times the straight distance plus 5 km (`added_by_relaxation`), or also through matched substations (`added_by_through`, a corridor",
        "that passes substations where other AEMO circuits end); `found` counts all of them and `recall_without_through_pct` leaves the last kind out.",
        "", md_table(recall; digits = 1)...,
        "", md_table(recall_region; digits = 1)...,
        "",
        "## Ratings and circuits of present corridors (grid thermal rating over AEMO normal rating)",
        "",
        "AEMO's rating of a corridor is the sum of its circuits' median normal ratings, scaled to circuits without a rating.",
        "`held_out` corridors are the deterministic holdout sample the build leaves unconflated (empty unless the build used the",
        "holdout option): the honest measure of the OSM and GA data. `conflated` corridors took AEMO's values.",
        "",
        "Overall, by class:",
        "", md_table(totals; digits = 2)...,
    ]
    for c in classes
        isempty(stats_by[c]) && continue
        append!(lines_out, ["", "$c corridors, by voltage:", "", md_table(stats_by[c]; digits = 2)...])
    end
    append!(
        lines_out, [
            "",
            "## Missing corridors at 220 kV and above, both ends matched",
            "", md_table(first(gaps[:, [:REGIONID, :kv, :from_name, :to_name, :aemo_circuits]], 80); digits = 0)...,
            "",
            "## Build report (AEMO conflation)",
            "", md_table(DataFrame(metric = aemo_metrics, value = [report[k] for k in aemo_metrics]); digits = 0)...,
        ]
    )
    for (name, df) in (
            "layer1_inventory" => inventory, "layer1_substations" => sub_cov, "layer1_recall" => recall,
            "layer1_recall_region" => recall_region, "layer1_ratings" => rating_stats, "layer1_missing_hv" => missing_hv[:, [:REGIONID, :kv, :from, :to, :from_name, :to_name, :aemo_circuits, :reason]],
            "layer1_corridors" => transform(pairs_df[:, [:from, :to, :kv, :REGIONID, :aemo_circuits, :aemo_rating, :both_matched, :found, :via, :class, :grid_rating, :grid_circuits, :grid_from, :grid_to]], [:grid_from, :grid_to] .=> ByRow(c -> join(c, ";")); renamecols = false),
        )
        save_analysis(name, df)
    end
    write_report("layer1-static.md", lines_out)
    println(join(lines_out[1:min(end, 140)], "\n"))
    return
end

main()
