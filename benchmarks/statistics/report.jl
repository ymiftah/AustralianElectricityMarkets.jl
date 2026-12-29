# Run pooling (`analyze`), report assembly (`save_report`), and CLI entrypoint (`main`).

function provenance_signature(provenance)
    keys_ = ("revision", "psi", "aem", "aem_simulations", "hdf5", "julia", "optimization_level", "intervention", "mip_rel_gap", "mip_abs_gap", "package_source_hashes", "closed_loop")
    return to_json(Dict{String, Any}(k => get(provenance, k, nothing) for k in keys_); indent = 0)
end

"""
    analyze(runs; cache_windows = 24, hive = nothing) -> Dict{String, Any}

Summarises the NEMDE batch runs in `runs`, in pooling priority order: per-day comparisons and timings,
pooled NEMDE errors over the first compatible completed attempt per day (with and without over-constrained
intervals), error distributions by category, and warnings. With `hive`, dispatch errors are also grouped by
the units' region, dispatch type and schedule type from the cache's `DUDETAILSUMMARY`.

# Arguments
- `runs`: the run output folders.
- `cache_windows`: the window count used only to infer parameter-update cohorts.
- `hive`: the NEMWEB cache folder, or `nothing`.

# Returns
The result `Dict`, serialisable by [`save_report`](@ref).
"""
function analyze(runs; cache_windows = 24, hive = nothing)
    warnings = String[]
    result = Dict{String, Any}(
        "generated_utc" => string(now(UTC)) * "Z", "notes" => NOTES, "warnings" => warnings, "runs" => Any[], "days" => Any[], "cache_windows" => cache_windows,
    )
    pools, kept_pools = Dict{String, Vector{Float64}}(), Dict{String, Vector{Float64}}()
    categories = Dict{String, Dict{String, Dict{String, Vector{Float64}}}}()
    flagged_rows, selected, signature = Row[], Set{String}(), nothing
    tail_pairs = Tuple{String, Float64, Float64}[]
    written_intervals = Set{Tuple{String, String}}()
    load_times = Float64[]
    for root in unique(realpath.(abspath.(runs)))
        isdir(root) || throw(ArgumentError("Run directory does not exist: $root"))
        totals = Dict(field(r, "trading_day") => r for r in read_csv(joinpath(root, "days.csv"), warnings) if field(r, "status") == "completed")
        failures = read_csv(joinpath(root, "failures.csv"), warnings)
        failed = Set(field(r, "trading_day") for r in failures)
        phases = Dict{String, Vector{Row}}()
        phase_rows = read_csv(joinpath(root, "phases.csv"), warnings)
        # A phase ends at the next phase of the same worker; rows without a `pid` come from one worker.
        following, latest = Dict{Int, Int}(), Dict{Any, Int}()
        for (i, row) in enumerate(phase_rows)
            pid = field(row, "pid")
            haskey(latest, pid) && (following[latest[pid]] = i)
            latest[pid] = i
        end
        for (i, row) in enumerate(phase_rows)
            start = number(field(row, "elapsed_s"))
            stop = haskey(following, i) ? number(field(phase_rows[following[i]], "elapsed_s")) : nothing
            push!(row, "observed_span_s" => isnothing(start) || isnothing(stop) ? nothing : stop - start, "span_complete" => !isnothing(stop))
            push!(get!(() -> Row[], phases, field(row, "trading_day")), row)
        end
        push!(
            result["runs"], Dict{String, Any}(
                "path" => root, "status" => read_toml(joinpath(root, "status.toml"), warnings), "config" => read_toml(joinpath(root, "run.toml"), warnings),
                "outcome" => read_toml(joinpath(root, "outcome.toml"), warnings), "failures" => failures,
                "completed_days" => length(totals), "failed_days" => length(failures),
            ),
        )
        scheduled = Dict(field(r, "trading_day") => number(field(r, "n_intervals")) for r in read_csv(joinpath(root, "scheduled_days.csv"), warnings))
        append!(load_times, [x for x in (number(field(r, "package_load_s")) for r in read_csv(joinpath(root, "workers.csv"), warnings)) if !isnothing(x)])
        for day in sort!(readdir(root))
            folder = joinpath(root, day)
            (isdir(folder) && occursin(r"^\d{4}-\d{2}-\d{2}$", day)) || continue
            try
                Date(day)
            catch
                push!(warnings, "Invalid day directory ignored: $folder")
                continue
            end
            status = haskey(totals, day) ? "completed" : day in failed ? "failed" : "in_progress"
            provenance = read_toml(joinpath(folder, "provenance.toml"), warnings)
            day_totals = get(totals, day, Row())
            timing, day_written_aests = day_timing(folder, day_totals, cache_windows, warnings)
            for interval_aest in day_written_aests
                push!(written_intervals, (day, interval_aest))
            end
            item = Dict{String, Any}(
                "run" => root, "day" => day, "status" => status, "provenance" => provenance,
                "totals" => Row([k => (k in ("trading_day", "status") ? v : number(v)) for (k, v) in day_totals]),
                "phase_boundaries" => get(phases, day, Row[]), "timing" => timing,
                "comparisons" => Dict{String, Any}(), "pooled" => false,
            )
            if status == "completed"
                current = provenance_signature(provenance)
                eligible = !(day in selected) && (isnothing(signature) || signature == current)
                if day in selected
                    push!(warnings, "Completed-day overlap excluded from pooled errors: $folder")
                elseif !isnothing(signature) && signature != current
                    push!(warnings, "Different provenance excluded from pooled errors: $folder")
                end
                if eligible
                    signature = current
                    push!(selected, day)
                    item["pooled"] = true
                end
                cache = Dict{String, Vector{Row}}()
                read = f -> get!(() -> read_csv(joinpath(folder, f), warnings), cache, f)
                day_flags, flagged = over_constrained_intervals(folder, warnings; read)
                append!(flagged_rows, [Row(["run" => root; r]) for r in day_flags])
                units = eligible && !isnothing(hive) ? unit_categories(hive, day) : nothing
                for (metric, _) in METRICS
                    table = metric_spec(metric)[1]
                    comparison, errors, kept, by_entity, pairs = compare_day(
                        folder, metric, warnings;
                        flagged, rows = read("comparison_$table.csv"), expected_intervals = Int(something(get(scheduled, day, nothing), 288)),
                    )
                    item["comparisons"][metric] = comparison
                    comparison["file_present"] || push!(warnings, "Missing completed comparison: $folder: $metric")
                    eligible || continue
                    append!(tail_pairs, pairs)
                    append!(get!(() -> Float64[], pools, metric), errors)
                    append!(get!(() -> Float64[], kept_pools, metric), kept)
                    kinds = get!(() -> Dict{String, Dict{String, Vector{Float64}}}(), categories, metric)
                    for (entity, values) in by_entity, (kind, label) in _categories(metric, entity, units)
                        append!(get!(() -> Float64[], get!(() -> Dict{String, Vector{Float64}}(), kinds, kind), label), values)
                    end
                end
                if eligible
                    # Energy prices by four-hour block of the interval start.
                    blocks = get!(() -> Dict{String, Vector{Float64}}(), get!(() -> Dict{String, Dict{String, Vector{Float64}}}(), categories, "energy_price"), "time of day")
                    for row in read("comparison_prices.csv")
                        p, s, t = number(field(row, "ROP_published")), number(field(row, "ROP_solved")), normalize_timestamp(field(row, "SETTLEMENTDATE"))
                        (isnothing(p) || isnothing(s) || isnothing(t)) && continue
                        push!(get!(() -> Float64[], blocks, _block(t)), s - p)
                    end
                end
            end
            push!(result["days"], item)
        end
    end
    schemas = Set(d["timing"]["timing_schema"] for d in result["days"] if !isnothing(d["timing"]["timing_schema"]))
    length(schemas) > 1 && throw(ArgumentError("Schema 1 and schema 2 interval timings cannot be pooled across days: $(sort!(collect(schemas)))"))
    result["pooled"] = Dict{String, Any}(m => error_distribution(v) for (m, v) in pools)
    result["match_rates"] = match_rates(pools)
    result["time_breakdown"] = time_breakdown(result["days"], isempty(load_times) ? nothing : sum(load_times))
    result["memory"] = reduce(vcat, [memory_summary(run["path"], result["days"], warnings) for run in result["runs"]]; init = Row[])
    result["pooled_excluding_over_constrained"] = Dict{String, Any}(m => error_distribution(v) for (m, v) in kept_pools)
    result["categories"] = Dict{String, Any}(m => Dict{String, Any}(k => Dict{String, Any}(l => error_distribution(v) for (l, v) in labels) for (k, labels) in kinds) for (m, kinds) in categories)
    result["over_constrained_intervals"] = flagged_rows
    result["price_tail"], duration = price_tail(tail_pairs)
    result["price_duration"] = [Row(["position" => i, "interval" => t, "published" => p, "solved" => s]) for (i, (t, p, s)) in enumerate(duration)]
    result["unique_completed_days"] = length(Set(d["day"] for d in result["days"] if d["status"] == "completed"))
    result["pooled_completed_days"] = length(selected)
    result["unique_written_intervals"] = length(written_intervals)
    return result
end

function _collect_report_tables(result)
    runtime, errors, groups, timings, worst, native, boundaries, slow = (Row[] for _ in 1:8)
    for day in result["days"]
        context = Row(["run" => day["run"], "day" => day["day"], "status" => day["status"]])
        timing = day["timing"]
        series = timing["series"]
        push!(
            runtime, Row(
                [
                    context; day["totals"]; "timing_schema" => timing["timing_schema"]; "written_intervals" => timing["written_intervals"];
                    [p * "_s" => get(get(series, p, Dict()), "total_s", nothing) for p in ("parameter_update", "mip", "pricing", "auxiliary", "result_write", "solve_and_write")];
                    [k => timing[k] for k in ("native_state_s", "execution_unattributed_s", "outside_build_execute_compare_s", "instrumented_gc_s", "instrumented_compilation_s", "instrumented_allocated_bytes", "optimize_gc_s", "optimize_allocated_bytes")]
                ]
            ),
        )
        for phase in sort!(collect(keys(series)))
            push!(timings, Row([context; "phase" => phase; sort!(collect(pairs(series[phase])); by = first)]))
        end
        append!(native, [Row([context; r]) for r in timing["native_snapshots"]])
        for phase in sort!(collect(keys(timing["slowest_calls"]))), r in timing["slowest_calls"][phase]
            push!(slow, Row([context; "phase" => phase; r]))
        end
        append!(boundaries, [Row([context; r]) for r in day["phase_boundaries"]])
        for (metric, _) in METRICS
            haskey(day["comparisons"], metric) || continue
            c = day["comparisons"][metric]
            push!(
                errors, Row(
                    [
                        context; "metric" => metric; "unit" => c["unit"]; "pooled" => day["pooled"]; sort!(collect(pairs(c["errors"])); by = first);
                        [k => c[k] for k in ("rows", "missing_or_nonfinite", "missing_nonzero_published", "duplicate_keys", "out_of_day_rows")]
                    ]
                ),
            )
            for entity in sort!(collect(keys(c["groups"])))
                push!(groups, Row([context; "metric" => metric; "entity" => entity; "unit" => c["unit"]; sort!(collect(pairs(c["groups"][entity])); by = first)]))
            end
            append!(worst, [Row([context; "metric" => metric; "unit" => c["unit"]; r]) for r in c["worst"]])
        end
    end
    category_rows = Row[]
    for (metric, (_, _, _, unit)) in METRICS, kind in sort!(collect(keys(get(result["categories"], metric, Dict()))))
        labels = result["categories"][metric][kind]
        for label in sort!(collect(keys(labels)))
            push!(category_rows, Row(["metric" => metric; "unit" => unit; "category" => kind; "label" => label; sort!(collect(pairs(labels[label])); by = first)]))
        end
    end
    return (; runtime, errors, groups, category_rows, timings, worst, native, boundaries, slow)
end

# The headline tables of the report, also printed by the command line: match rates, time breakdown and memory.
function _headline_tables(result)
    stat(d, keys_) = [_get(d, k) for k in keys_]
    tolerance_keys = ["within_$(t)_pct" for t in MATCH_TOLERANCES]
    return [
        "## Accuracy against AEMO", "",
        "Share of pooled values within each absolute tolerance of the published NEMDE outcome, in the metric's unit.", "",
        markdown_table(
            ["Metric"; "Unit"; "n"; ["% within $t" for t in MATCH_TOLERANCES]; "MAE"; "Max"],
            [stat(r, ["metric"; "unit"; "n"; tolerance_keys; "mae"; "max"]) for r in result["match_rates"]],
        ),
        "", "## Where the time goes", "",
        "Completed days, summed. Phase rows partition the day wall time and within-execute rows partition the execute phase. " *
            "Overlapping rows are already inside the phases. Rows a run did not measure are absent.", "",
        markdown_table(
            ["Component", "Kind", "Seconds", "Share of wall %", "Seconds per interval"],
            [stat(r, ("component", "kind", "seconds", "share_of_wall_pct", "per_interval_s")) for r in result["time_breakdown"]],
        ),
        "", "## Memory", "",
        "MiB per worker process. Peak RSS is the high-water mark of the process; the end-of-day values are read after a " *
            "full garbage collection. Allocation is traffic per interval, not retained memory.", "",
        markdown_table(
            ["Run", "Worker pid", "Days", "Peak RSS", "End-of-day RSS (max)", "End-of-day GC live (max)", "Allocated per interval"],
            [[basename(field(r, "run")); stat(r, ("pid", "days", "peak_rss_mib", "end_of_day_rss_mib", "end_of_day_gc_live_mib", "allocated_mib_per_interval"))] for r in result["memory"]],
        ),
        "",
    ]
end

function _render_markdown_report(result, tables)
    stat(d, keys_) = [_get(d, k) for k in keys_]
    tail, duration = result["price_tail"], result["price_duration"]
    # The ten highest intervals and the top 1, 5, 10, 25 and 50 percent marks.
    extract = sort!(unique([1:min(10, length(duration)); [clamp(ceil(Int, length(duration) * q), 1, length(duration)) for q in (0.01, 0.05, 0.1, 0.25, 0.5)]]))
    isempty(duration) && empty!(extract)
    lines = String[
        "# Simulation statistics", "", "Snapshot: $(result["generated_utc"])", "",
        "Completed unique trading days: $(result["unique_completed_days"]); unique written interval identities: $(result["unique_written_intervals"]).", "",
        _headline_tables(result)...,
        "## Runtime", "", "Seconds. Partial days have timing prefixes only. Repeated days remain separate worker attempts.", "",
        markdown_table(
            ["Run", "Day", "Status", "Wall", "Build system/model", "Updates", "MIP", "Pricing", "Writes", "Solve and write"],
            [
                [
                    basename(field(r, "run")), field(r, "day"), field(r, "status"), field(r, "elapsed_s"),
                    isnothing(field(r, "elapsed_s")) ? nothing : something(field(r, "system_build_s"), 0.0) + something(field(r, "model_build_s"), 0.0),
                    stat(r, ("parameter_update_s", "mip_s", "pricing_s", "result_write_s", "solve_and_write_s"))...,
                ] for r in tables.runtime
            ],
        ),
        "", "## Timing distributions", "", "Seconds per instrumented call; nested phases are shown separately.", "",
        markdown_table(
            ["Day", "Phase/cohort", "n", "Total", "p5", "p25", "p50", "p75", "p90", "p95", "p99", "Max"],
            [[field(r, "day"); field(r, "phase"); stat(r, ("n", "total_s", "p5", "p25", "p50", "p75", "p90", "p95", "p99", "max"))] for r in tables.timings if !(field(r, "phase") in ("solve_impl", "solve_and_write", "parameter_update"))],
        ),
        "", "## Completed-day NEMDE absolute errors", "",
        markdown_table(
            ["Day", "Metric", "Unit", "n", "MAE", "p5", "p50", "p95", "p99", "Max"],
            [[field(r, "day"); field(r, "metric"); field(r, "unit"); stat(r, ("n", "mae", "p5", "p50", "p95", "p99", "max"))] for r in tables.errors],
        ),
        "", "## Pooled compatible unique-day errors", "",
        markdown_table(["Metric", "n", "MAE", "Bias", "p5", "p95", "p99", "Max"], [[m; stat(result["pooled"][m], ("n", "mae", "bias", "p5", "p95", "p99", "max"))] for (m, _) in METRICS if haskey(result["pooled"], m)]),
        "", "## Pooled errors excluding over-constrained intervals", "", "Same pool as above, with every row of a flagged interval removed.", "",
        markdown_table(
            ["Metric", "n", "MAE", "Bias", "p5", "p95", "p99", "Max"],
            [[m; stat(result["pooled_excluding_over_constrained"][m], ("n", "mae", "bias", "p5", "p95", "p99", "max"))] for (m, _) in METRICS if haskey(result["pooled_excluding_over_constrained"], m)],
        ),
        "", "## Energy price tail", "",
        "Pooled days; signed errors are solved minus published ROP in \$/MWh, comparable with nempy. Interval prices are the $(tail["weighting"]).", "",
        markdown_table(
            ["Series", "n", "Mean", "Median", "p5", "p95"],
            [[l; stat(tail[k], ("n", "mean", "median", "p5", "p95"))] for (l, k) in (("Regional ROP error", "regional_signed"), ("Interval price error", "interval_signed"))],
        ),
        "", "### Regional ROP error by published price band", "",
        markdown_table(
            ["Published ROP", "n", "Share %", "MAE", "RMSE", "Bias", "Signed p5", "Signed p95", "p99", "Max"],
            [[b; stat(tail["bands"][b], ("n", "share_pct", "mae", "rmse", "bias", "signed_p5", "signed_p95", "p99", "max"))] for b in PRICE_BANDS],
        ),
        "", "### Price-duration extract", "", "Ranked by published price, highest first; the full table is price_duration.csv.", "",
        markdown_table(["Position", "Interval", "Published", "Solved"], [stat(duration[i], ("position", "interval", "published", "solved")) for i in extract]),
        "", "## Error distributions by category", "",
        "Pooled days. Absolute errors except bias and the signed percentiles; within 1 is the share of cells within 1 unit.", "",
    ]
    for (metric, (_, _, _, unit)) in METRICS, kind in sort!(collect(keys(get(result["categories"], metric, Dict()))))
        labels = result["categories"][metric][kind]
        order = sort!(collect(keys(labels)); by = l -> kind == "time of day" ? l : -something(get(labels[l], "mae", nothing), -1.0))
        push!(lines, "### $metric by $kind ($unit)", "")
        push!(
            lines, markdown_table(
                ["$kind", "n", "MAE", "RMSE", "Bias", "Within 1 %", "p50", "p90", "p95", "p99", "Max", "Signed p5", "Signed p95"],
                [[l; stat(labels[l], ("n", "mae", "rmse", "bias", "within_1_pct", "p50", "p90", "p95", "p99", "max", "signed_p5", "signed_p95"))] for l in order],
            ), "",
        )
    end
    flagged = Set((field(r, "run"), field(r, "day"), field(r, "interval")) for r in result["over_constrained_intervals"])
    append!(
        lines, [
            "## Over-constrained intervals", "",
            "Flagged intervals: $(length(flagged)); rows are price triggers on intervals with a generic-constraint violation.", "",
            markdown_table(
                ["Run", "Day", "Interval", "Trigger", "Entity", "Published", "Solved", "Violated constraints"],
                [[basename(field(r, "run")); stat(r, ("day", "interval", "trigger", "entity", "published", "solved", "constraints"))] for r in result["over_constrained_intervals"]],
            ),
            "", "## Regional energy ROP errors", "", "Absolute errors in \$/MWh, with signed bias.", "",
            markdown_table(
                ["Day", "Region", "Paired intervals", "MAE", "Bias", "p5", "p50", "p95", "p99", "Max"],
                [[field(r, "day"); field(r, "entity"); stat(r, ("paired_intervals", "mae", "bias", "p5", "p50", "p95", "p99", "max"))] for r in tables.groups if field(r, "metric") == "energy_price"],
            ),
            "", "## Unit outliers by daily MAE", "", "The twenty highest daily unit MAEs; all units are retained in entity_errors.csv.", "",
            markdown_table(
                ["Day", "DUID", "Paired intervals", "MAE MW", "p95", "p99", "Max"],
                [
                    [field(r, "day"); field(r, "entity"); stat(r, ("paired_intervals", "mae", "p95", "p99", "max"))]
                        for r in first(sort([r for r in tables.groups if field(r, "metric") == "dispatch_mw"]; by = r -> something(field(r, "mae"), -1.0), rev = true), 20)
                ],
            ),
            "", "## Completed and failed days", "",
        ],
    )
    for run in result["runs"]
        push!(lines, "- $(run["path"]): $(run["completed_days"]) completed / $(run["failed_days"]) failed days.")
        for f in run["failures"]
            push!(lines, "  - Failed $(field(f, "trading_day")); preserved error in statistics.json and the source run.")
        end
    end
    append!(lines, ["", "## Interpretation and coverage", "", ("- " * n for n in result["notes"])..., "", "## Snapshot warnings", "", ("- " * w for w in result["warnings"])...])
    isempty(result["warnings"]) && push!(lines, "No parser or pooling warnings.")
    push!(
        lines, "",
        "See timing_percentiles.csv for per-day phase/cohort distributions, entity_errors.csv for unit/region/service/link " *
            "coverage and percentiles, category_errors.csv for the category distributions, worst_errors.csv for outliers, " *
            "price_duration.csv for the ranked interval prices, native_timers.csv for unaggregated nested snapshots, slowest_intervals.csv for timing outliers, " *
            "and phase_boundaries.csv for loading/preflight/build/execute/compare/export boundaries and observed spans. " *
            "Boundary spans include framework overhead and must not be added to their internal timers.", "",
    )
    return join(lines, "\n")
end

"""
    save_report(result, output)

Writes `report.md`, `statistics.json` and the CSV tables of [`analyze`](@ref)'s `result` into `output`.

# Arguments
- `result`: the result of [`analyze`](@ref).
- `output`: the report folder, created when absent.

# Returns
`nothing`.
"""
function save_report(result, output)
    mkpath(output)
    tables = _collect_report_tables(result)
    for (name, rows) in (
            "runtime.csv" => tables.runtime, "errors.csv" => tables.errors, "entity_errors.csv" => tables.groups,
            "category_errors.csv" => tables.category_rows, "timing_percentiles.csv" => tables.timings,
            "worst_errors.csv" => tables.worst, "native_timers.csv" => tables.native,
            "phase_boundaries.csv" => tables.boundaries, "slowest_intervals.csv" => tables.slow,
            "over_constrained_intervals.csv" => result["over_constrained_intervals"],
            "price_duration.csv" => result["price_duration"], "match_rates.csv" => result["match_rates"],
            "time_breakdown.csv" => result["time_breakdown"], "memory.csv" => result["memory"],
        )
        write_csv(joinpath(output, name), rows)
    end
    write(joinpath(output, "statistics.json"), to_json(filter(p -> first(p) != "price_duration", result)) * "\n")
    write(joinpath(output, "report.md"), _render_markdown_report(result, tables))
    return
end

const USAGE = """
usage: simulation_statistics.jl RUN [RUN...] [--output FOLDER] [--cache-windows N] [--hive FOLDER]

  RUN                NEMDE batch output folders, in pooling priority order
  --output FOLDER    Report folder (default: FIRST_RUN/simulation_statistics)
  --cache-windows N  Window count used only to infer update cohorts (default: 24)
  --hive FOLDER      NEMWEB cache; groups dispatch errors by unit region, dispatch and schedule type
"""

function main(args)
    runs, options = String[], Dict("cache-windows" => "24")
    i = 1
    while i <= length(args)
        a = args[i]
        if a in ("-h", "--help")
            print(USAGE)
            return 0
        elseif a in ("--output", "--cache-windows", "--hive")
            i < length(args) || (println(stderr, USAGE, "\n$a needs a value"); return 2)
            options[a[3:end]] = args[i + 1]
            i += 2
        elseif startswith(a, "--")
            println(stderr, USAGE, "\nunknown option $a")
            return 2
        else
            push!(runs, a)
            i += 1
        end
    end
    isempty(runs) && (println(stderr, USAGE); return 2)
    windows = tryparse(Int, options["cache-windows"])
    (isnothing(windows) || windows < 1) && (println(stderr, "--cache-windows must be positive"); return 2)
    hive = haskey(options, "hive") ? abspath(expanduser(options["hive"])) : nothing
    isnothing(hive) || isdir(hive) || (println(stderr, "cache directory does not exist: $hive"); return 2)
    result, output = try
        result = analyze(runs; cache_windows = windows, hive)
        output = abspath(get(options, "output", joinpath(first(runs), "simulation_statistics")))
        isdir(output) && realpath(output) in [realpath(r) for r in runs] &&
            throw(ArgumentError("--output must be a report subfolder, not a source run root"))
        save_report(result, output)
        result, output
    catch err
        err isa Union{ArgumentError, SystemError, Base.IOError} || rethrow()
        println(stderr, "simulation_statistics: ", sprint(showerror, err))
        return 2
    end
    println(join(_headline_tables(result), "\n"))
    println("Report: $(joinpath(output, "report.md"))")
    println("Unique completed days: $(result["unique_completed_days"]); unique written intervals: $(result["unique_written_intervals"]); warnings: $(length(result["warnings"]))")
    return 0
end
