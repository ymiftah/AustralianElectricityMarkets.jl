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
    result["outside_build_execute_compare_s"] = !isnothing(wall) && all(!isnothing, parts) ? wall - sum(parts) : nothing
    return result, written_interval_aests
end
