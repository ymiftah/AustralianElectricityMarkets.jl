# Interval timing schemas, TimerOutputs snapshots, and per-day timing aggregation.

function native_snapshots(folder, warnings)
    snapshots, states = Row[], Tuple{Any, Float64}[]
    paths = filter(f -> occursin(r"^timers_.*_chunk_\d+\.toml$", f), readdir(folder))
    sort!(paths; by = f -> parse(Int, match(r"_(\d+)\.toml$", f).captures[1]))
    for name in paths
        data = read_toml(joinpath(folder, name), warnings)
        function walk(node, parts)
            isempty(parts) || push!(
                snapshots, Row(
                    [
                        "file" => name, "timer" => join(parts, "/"), "calls" => get(node, "n_calls", nothing),
                        "time_s" => something(number(get(node, "time_ns", nothing)), 0.0) / 1.0e9,
                    ]
                ),
            )
            inner = get(node, "inner_timers", Dict{String, Any}())
            for child in sort!(collect(keys(inner)))
                walk(inner[child], [parts; child])
            end
            return
        end
        walk(data, String[])
        if startswith(name, "timers_execute")
            execute = get(get(data, "inner_timers", Dict()), "Execute Simulation", Dict())
            dispatch = get(get(execute, "inner_timers", Dict()), "Execute dispatch", Dict())
            state = get(get(dispatch, "inner_timers", Dict()), "Update State", nothing)
            isnothing(state) || push!(states, (get(execute, "n_calls", nothing), something(number(get(state, "time_ns", nothing)), 0.0) / 1.0e9))
        end
    end
    total = nothing
    if length(states) == 1
        total = states[1][2]
    elseif !isempty(states)
        calls = first.(states)
        if all(==(1), calls)
            total = sum(last.(states))
        elseif all(c -> c isa Integer, calls) && all(calls[i] < calls[i + 1] for i in 1:(length(calls) - 1))
            total = last(states)[2]
        else
            push!(warnings, "Ambiguous cumulative native timers; state total withheld: $folder")
        end
    end
    return snapshots, total
end

function timing_schema(row)
    haskey_row(row, "schema_version") || return 1
    v = field(row, "schema_version")
    v in ("1", "2") || throw(ArgumentError("Unsupported interval timing schema_version: $(repr(v))"))
    return parse(Int, v)
end

function single_timing_schema(schemas, folder)
    length(schemas) > 1 && throw(ArgumentError("Schema 1 and schema 2 interval timings cannot be pooled: $folder"))
    return isempty(schemas) ? nothing : first(schemas)
end

# The recorder's gc, compilation and allocation totals that `schema` measured: schema 1 the whole solve
# wrapper, schema 2 `JuMP.optimize!` only.
function instrumented_totals(schema, instrumented, optimizer)
    total(v) = sum(x for x in v if !isnothing(x); init = 0.0)
    keys_ = ("instrumented_gc_s", "instrumented_compilation_s", "instrumented_allocated_bytes", "optimize_gc_s", "optimize_allocated_bytes")
    out = Dict{String, Any}(k => nothing for k in keys_)
    if schema == 1
        out["instrumented_gc_s"] = total(get(instrumented, "gc_s", []))
        out["instrumented_compilation_s"] = total(get(instrumented, "compilation_s", []))
        out["instrumented_allocated_bytes"] = total(get(instrumented, "allocated_bytes", []))
    elseif schema == 2
        out["optimize_gc_s"] = total(get(optimizer, "gc_s", []))
        out["optimize_allocated_bytes"] = total(get(optimizer, "allocated_bytes", []))
    end
    return out
end

_files_named(folder, name) = sort!([joinpath(d, f) for (d, _, fs) in walkdir(folder) for f in fs if f == name])

function day_timing(folder, totals, cache_windows, warnings)
    series = Dict{String, Vector{Any}}()
    calls = Dict{String, Vector{Row}}()
    instrumented, optimizer = Dict{String, Vector{Any}}(), Dict{String, Vector{Any}}()
    seen, schemas, written = Set{Tuple}(), Set{Int}(), 0
    written_interval_aests = Set{String}()
    add!(d, k, v) = push!(get!(() -> Any[], d, k), v)
    for path in _files_named(folder, "interval_timings.csv")
        first_update = true
        for row in read_csv(path, warnings)
            phase = field(row, "phase")
            interval_aest = field(row, "interval_aest")
            # Collect written interval identities before the wall-time filter so `analyze` does not re-read CSVs.
            if phase in WRITE_PHASES && !isempty(something(interval_aest, ""))
                push!(written_interval_aests, String(interval_aest))
            end
            schema = timing_schema(row)
            push!(schemas, schema)
            key = (path, phase, field(row, "execution_count"), interval_aest)
            if key in seen
                push!(warnings, "Duplicate interval timing omitted: $key")
                continue
            end
            push!(seen, key)
            wall = number(field(row, "wall_s"))
            (isnothing(wall) || wall < 0) && continue
            add!(series, phase, wall)
            push!(get!(() -> Row[], calls, phase), Row(["interval_aest" => interval_aest, "wall_s" => wall]))
            written += phase in WRITE_PHASES
            for f in ("gc_s", "compilation_s", "allocated_bytes")
                value = number(field(row, f))
                add!(instrumented, f, value)
                schema == 2 && phase == "solve_and_write" && f != "compilation_s" && add!(optimizer, f, value)
            end
            if phase in SOLVER_PHASES
                children = Any[]
                for (f, label) in (("timed_solve_s", "mip"), ("pricing_s", "pricing"), ("auxiliary_s", "auxiliary"))
                    value = number(field(row, f))
                    add!(series, label, value)
                    push!(children, value)
                    isnothing(value) || push!(get!(() -> Row[], calls, label), Row(["interval_aest" => interval_aest, "wall_s" => value]))
                end
                all(!isnothing, children) && add!(series, schema == 1 ? "solve_wrapper_residual" : "solve_and_write_residual", wall - sum(children))
            end
            if phase == "parameter_update"
                n = number(field(row, "execution_count"))
                cohort = first_update ? "cold" : !isnothing(n) && mod(n, cache_windows) == 1 ? "refill_candidate" : "ordinary"
                add!(series, "updates_" * cohort, wall)
                first_update = false
            end
        end
    end
    schema = single_timing_schema(schemas, folder)
    native, state = native_snapshots(folder, warnings)
    execute = number(field(totals, "execute_s"))
    measured = sum((v for p in (schema == 1 ? ("parameter_update", "solve_impl", "result_write") : schema == 2 ? ("parameter_update", "solve_and_write") : ()) for v in get(series, p, []) if !isnothing(v)); init = 0.0)
    # The native state update sits inside schema 2's solve_and_write span, so it is not subtracted again.
    unattributed = isnothing(execute) || isnothing(schema) ? nothing : execute - measured - (schema == 1 ? something(state, 0.0) : 0.0)
    result = Dict{String, Any}(
        "timing_schema" => schema, "series" => Dict{String, Any}(k => distribution(v) for (k, v) in series),
        instrumented_totals(schema, instrumented, optimizer)..., "native_state_s" => state, "native_snapshots" => native,
        "execution_unattributed_s" => unattributed,
        "slowest_calls" => Dict{String, Any}(p => first(sort(rows; by = r -> field(r, "wall_s"), rev = true), 10) for (p, rows) in calls),
        "written_intervals" => written,
    )
    !isnothing(unattributed) && unattributed < -0.1 && push!(warnings, "Negative execution residual; timer boundaries require review: $folder")
    wall = number(field(totals, "elapsed_s"))
    parts = [number(field(totals, f)) for f in ("system_build_s", "model_build_s", "execute_s", "compare_s")]
    # A sampled day times its result reads apart from `execute_s`.
    results = something(number(field(totals, "results_s")), 0.0)
    result["outside_build_execute_compare_s"] = !isnothing(wall) && all(!isnothing, parts) ? wall - sum(parts) - results : nothing
    return result, written_interval_aests
end

"""
    time_breakdown(days, package_load_s) -> Vector{Row}

Where the wall time of the completed days went, summed over them. `phase` rows partition the day wall time;
`within execute` rows partition the execute phase; `overlapping` rows (compilation, garbage collection) are
already inside the phases. A worker loads its packages inside the first day it serves, so that load is a phase.

# Arguments
- `days`: the day items of [`analyze`](@ref).
- `package_load_s`: the summed package load time of the workers, or `nothing` when not recorded.

# Returns
One `Row` per component: `component`, `kind`, `seconds`, `share_of_wall_pct` and `per_interval_s`. A component
the runs did not measure is left out.
"""
function time_breakdown(days, package_load_s)
    completed = [d for d in days if d["status"] == "completed"]
    isempty(completed) && return Row[]
    measured(key) = any(!isnothing(number(field(d["totals"], key))) for d in completed)
    total(key) = sum(something(number(field(d["totals"], key)), 0.0) for d in completed; init = 0.0)
    wall, intervals = total("elapsed_s"), total("intervals")
    rows = Row[]
    function add!(component, kind, seconds)
        push!(
            rows, Row(
                [
                    "component" => component, "kind" => kind, "seconds" => seconds,
                    "share_of_wall_pct" => wall > 0 ? 100 * seconds / wall : nothing,
                    "per_interval_s" => intervals > 0 ? seconds / intervals : nothing,
                ]
            ),
        )
        return seconds
    end
    phases = 0.0
    for (component, key) in (
            "System build" => "system_build_s", "Model build" => "model_build_s", "Execute" => "execute_s",
            "Result reads" => "results_s", "Compare with AEMO" => "compare_s",
        )
        measured(key) && (phases += add!(component, "phase", total(key)))
    end
    # A worker starts inside the first day it serves, so its package load is part of that day's wall time.
    isnothing(package_load_s) || (phases += add!("Worker package load", "phase", package_load_s))
    add!("Worker start, export and scheduling", "phase", wall - phases)
    # A whole-day run has no per-interval update total; its interval timings give it.
    updates = if measured("parameter_update_s")
        total("parameter_update_s")
    else
        sum(something(get(get(d["timing"]["series"], "parameter_update", Dict()), "total_s", nothing), 0.0) for d in completed; init = 0.0)
    end
    inside = add!("Dispatch solve", "within execute", total("timed_solve_s"))
    measured("commitment_solve_s") && (inside += add!("Fast-start commitment solve", "within execute", total("commitment_solve_s")))
    inside += add!("Dual calculation", "within execute", total("dual_calculation_s"))
    inside += add!("Parameter updates", "within execute", updates)
    add!("Other execute (state update, result write)", "within execute", total("execute_s") - inside)
    measured("compile_s") && add!("Compilation", "overlapping", total("compile_s"))
    measured("gc_s") && add!("Garbage collection", "overlapping", total("gc_s"))
    add!("Day wall time", "total", wall)
    return rows
end

"""
    memory_summary(root, days, warnings) -> Vector{Row}

The memory of each worker of the run in `root`, from `worker_memory.csv`: the peak resident set size of the
process, and the largest resident set size and live GC memory left after a day's garbage collection.

# Arguments
- `root`: the run folder.
- `days`: the day items of [`analyze`](@ref), whose totals give the allocation per interval of the run.
- `warnings`: the `Vector{String}` that collects warnings.

# Returns
One `Row` per worker: `run`, `pid`, `days`, `peak_rss_mib`, `end_of_day_rss_mib`, `end_of_day_gc_live_mib` and the
run's `allocated_mib_per_interval`. Values the run did not record are `nothing`.
"""
function memory_summary(root, days, warnings)
    by_pid = Dict{String, Vector{Row}}()
    for row in read_csv(joinpath(root, "worker_memory.csv"), warnings)
        push!(get!(() -> Row[], by_pid, something(field(row, "pid"), "")), row)
    end
    function largest(rows, key)
        values = [x for x in (number(field(r, key)) for r in rows) if !isnothing(x)]
        return isempty(values) ? nothing : maximum(values)
    end
    completed = [d for d in days if d["run"] == root && d["status"] == "completed"]
    allocated = [x for x in (number(field(d["totals"], "allocated_mib")) for d in completed) if !isnothing(x)]
    intervals = sum(something(number(field(d["totals"], "intervals")), 0.0) for d in completed; init = 0.0)
    per_interval = isempty(allocated) || intervals == 0 ? nothing : sum(allocated) / intervals
    return [
        Row(
            [
                "run" => root, "pid" => pid, "days" => length(by_pid[pid]),
                "peak_rss_mib" => largest(by_pid[pid], "peak_rss_mib"),
                "end_of_day_rss_mib" => largest(by_pid[pid], "rss_mib"),
                "end_of_day_gc_live_mib" => largest(by_pid[pid], "gc_live_mib"),
                "allocated_mib_per_interval" => per_interval,
            ]
        ) for pid in sort!(collect(keys(by_pid)))
    ]
end
