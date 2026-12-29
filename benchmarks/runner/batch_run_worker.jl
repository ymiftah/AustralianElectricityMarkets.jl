# Worker of the overnight batch runner: runs trading days in this process and writes their
# outputs into the day folders. Included only by `batch_run.jl --worker-loop`, so the
# supervisor never loads the market packages.

module BatchRunWorker

using AustralianElectricityMarkets
using AustralianElectricityMarketsSimulations
using Chain
using DataFrames
using Dates
using DuckDB
using HiGHS
import HDF5
using TOML
using SHA
import PowerSimulations as PSI
using ..BatchRunSupport

const _SIMULATION_NAME = "problem_workflow"
const _DECISION_NAME = "dispatch"
const _TIMING_COLUMNS = (
    "timestamp_utc", "interval_aest", "execution_count", "phase", "wall_s", "allocated_bytes",
    "gc_s", "compilation_s", "timed_solve_s", "pricing_s", "auxiliary_s", "schema_version",
)
const _TIMING_SCHEMA_VERSION = 2
const _TimingRow = NamedTuple{
    Symbol.(_TIMING_COLUMNS),
    Tuple{String, String, Int, String, Float64, Float64, Float64, Float64, Float64, Float64, Float64, Int},
}
const _QUARTER_HOUR_MS = 900_000

_no_phase(phase; kwargs...) = nothing

const _MIB = 2^20

# PSI's measured solve time of each step of the fast-start `commitment` model, or zeros when there is no such model.
function _commitment_solve_times(simulation_results, commitment, n::Integer)
    isnothing(commitment) && return zeros(n)
    stats = PSI.read_optimizer_stats(PSI.get_decision_problem_results(simulation_results, string(PSI.get_name(commitment))))
    nrow(stats) == n || error("Commitment model: $(nrow(stats)) optimizer stat rows for $n steps.")
    return Float64.(stats.timed_solve_time)
end

# Logs the skipped-constraint count by reason, for a build or solve that failed.
function _log_skipped_constraints(skipped::DataFrame)
    by_reason = combine(groupby(skipped, :reason), nrow => :n)
    counts = join(("$(r.reason)=$(r.n)" for r in eachrow(sort(by_reason, :reason))), ", ")
    @error "Skipped constraints at failure: $(nrow(skipped)) ($counts)" skipped
    return
end

# The NEMDE system over `first_step` through `last_step` (half-open `date_range`).
function _build_system(db, first_step, last_step, folder, time_series_in_memory)
    horizon = first_step:DISPATCH_INTERVAL:(last_step + DISPATCH_INTERVAL)
    ts_directory = time_series_in_memory ? nothing : joinpath(folder, "time_series")
    time_series_in_memory || mkpath(ts_directory)
    return nem_system(
        db, NEMDEConfiguration(); date_range = horizon, intervention = 0, interval_flow_limits = false,
        time_series_in_memory, time_series_directory = ts_directory,
    )
end

# The solver statistics of `results` as the `solver_stats.csv` table, one row per entry of `steps`, with the
# fast-start commitment run's solve time of each step beside the dispatch run's.
function _solver_stats_table(results, steps, k, commitment_solve_time)
    stats = PSI.read_optimizer_stats(results)
    nrow(stats) == length(steps) || error("Chunk $k: $(nrow(stats)) optimizer stat rows for $(length(steps)) steps.")
    return DataFrame(
        SETTLEMENTDATE = collect(steps), chunk = fill(k, length(steps)),
        objective_value = stats.objective_value, solver_solve_time = stats.solver_solve_time,
        timed_solve_time = stats.timed_solve_time, commitment_solve_time = commitment_solve_time,
        timed_calculate_dual_variables = stats.timed_calculate_dual_variables,
        termination_status = stats.termination_status,
    )
end

# The ramp-limited unit rows of the constraint violations, as `ramp_violations.csv`.
function _ramp_violations(violations)
    return @chain violations begin
        subset(:family => ByRow(==("unit_ramp")))
        select(:name => :DUID, :DateTime, :MW, :direction)
    end
end

# Builds, executes and compares one chunk of `steps` in `folder`; returns its tables and phase timings.
function _run_chunk(
        db, steps::StepRange{DateTime}, k::Integer, folder::AbstractString;
        optimizer, time_series_in_memory::Bool, cache_size_mib::Integer, on_phase, problem = NEMDispatchProblem,
        fast_start::Bool = true,
    )
    template = template_nemde()
    on_phase(:system_build)
    t0 = time()
    sys = _build_system(db, first(steps), last(steps), folder, time_series_in_memory)
    system_build_s = time() - t0

    on_phase(:model_build)
    t1 = time()
    (; models, sequence, dispatch, commitment) = nem_dispatch_sequence(
        problem, template, sys; optimizer, initial_time = first(steps), name = _DECISION_NAME, fast_start,
    )
    skipped = template_skipped_constraints(sys, template)
    simulation = PSI.Simulation(;
        name = _SIMULATION_NAME, steps = length(steps), models, sequence,
        simulation_folder = folder, initial_time = first(steps),
    )
    status = PSI.build!(simulation; store_systems_in_results = false)
    simulation_build_s = time() - t1
    if status != PSI.SimulationBuildStatus.BUILT
        _log_skipped_constraints(skipped)
        error("Range from $(first(steps)) failed to build ($status); see the simulation logs.")
    end

    on_phase(:execute)
    t2 = time()
    status = try
        PSI.execute!(simulation; cache_size_mib)
    catch
        _log_skipped_constraints(skipped)
        rethrow()
    end
    execute_s = time() - t2
    if status != PSI.RunStatus.SUCCESSFULLY_FINALIZED
        _log_skipped_constraints(skipped)
        error("Range from $(first(steps)) failed to execute ($status); see the simulation logs.")
    end
    simulation_results = PSI.SimulationResults(simulation)
    results = PSI.get_decision_problem_results(simulation_results, _DECISION_NAME)
    _write_interval_timings!(simulation, dispatch, results)

    on_phase(:compare)
    t3 = time()
    solved = read_solved_interval(results, sys; administered = _administered_periods(db, steps))
    comparison = compare_intervals(read_published_interval(db, steps), solved)
    violations = read_constraint_violations(results, sys)
    ramp = _ramp_violations(violations)
    solver_stats = _solver_stats_table(
        results, steps, k, _commitment_solve_times(simulation_results, commitment, length(steps)),
    )
    compare_s = time() - t3
    return (;
        timings = (; system_build_s, simulation_build_s, execute_s, results_s = NaN, compare_s), comparison,
        skipped_constraints = insertcols(skipped, 1, :chunk => fill(k, nrow(skipped))),
        constraint_violations = violations, ramp_violations = ramp, solver_stats, interval_runtimes = DataFrame(),
    )
end

"""
    _problem_day(db, steps::StepRange{DateTime}, folder; optimizer, time_series_in_memory, cache_size_mib, on_phase = _no_phase, problem = NEMDispatchProblem, fast_start = true) -> NamedTuple

Runs the intervals `steps` in consecutive [`dispatch_chunks`](@ref) written to
`folder/chunk_<k>`. Each chunk is built on a one-chunk `nem_system`, executed and compared with the
published outcome. `on_phase` receives `:system_build`, `:model_build`, `:execute` and `:compare` for each
chunk.

# Arguments
- `db`: the `AEMDB` connection to the cache.
- `steps`: the interval-ending timestamps.
- `folder`: the output folder of the chunks.
- `optimizer`: the JuMP optimizer, e.g. from [`nemde_optimizer`](@ref).
- `time_series_in_memory`: whether time series are held in memory rather than written per chunk.
- `cache_size_mib`: the PSI results write cache in MiB.
- `on_phase`: optional callback receiving the phase names.
- `problem`: the NEM dispatch problem type, `NEMDispatchProblem` or `NEMClosedLoopDispatchProblem`.
- `fast_start`: run NEMDE's two fast-start runs when the system has a fast-start unit; `false` solves the single model.

# Returns
A `NamedTuple` of `chunks` (`chunk`, `start`, `stop`, `n_steps`, `folder`, `system_build_s`,
`simulation_build_s`, `execute_s`, `results_s`, `compare_s`), `skipped_constraints`, `comparison`,
`ramp_violations`, `constraint_violations`, `solver_stats` and `interval_runtimes`, stacked over the chunks.
`results_s` is `NaN` and `interval_runtimes` is empty here: only [`_dispatch_intervals`](@ref) measures them.
"""
function _problem_day(
        db, steps::StepRange{DateTime}, folder::AbstractString;
        optimizer, time_series_in_memory::Bool, cache_size_mib::Integer, on_phase = _no_phase, problem = NEMDispatchProblem,
        fast_start::Bool = true,
    )
    chunks = dispatch_chunks(steps)
    folders = [joinpath(folder, "chunk_$k") for k in eachindex(chunks)]
    outs = map(eachindex(chunks)) do k
        _run_chunk(
            db, chunks[k], k, mkpath(folders[k]); optimizer, time_series_in_memory, cache_size_mib, on_phase, problem, fast_start,
        )
    end
    return _stack_chunks(outs, chunks, folders, length.(chunks))
end

"""
    _dispatch_intervals(db, intervals::Vector{DateTime}, folder; optimizer, time_series_in_memory, on_phase = _no_phase, fast_start = true) -> NamedTuple

Runs the selected `intervals` of one trading day, which need not be consecutive, as one chunk: a single
`nem_system` over the day span shared by all of them. Each selected interval then gets a one-step simulation of the
[`nem_dispatch_sequence`](@ref) (open loop, from AEMO's observed state, with both fast-start runs when the system
has a fast-start unit), compared with the dispatch run's published outcome.

# Arguments
- `db`: the `AEMDB` connection to the cache.
- `intervals`: the sorted interval-ending timestamps, all in one trading day.
- `folder`: the output folder of the chunks.
- `optimizer`: the JuMP optimizer, e.g. from [`nemde_optimizer`](@ref).
- `time_series_in_memory`: whether time series are held in memory rather than written per chunk.
- `on_phase`: optional callback receiving `:system_build`, `:execute` and `:compare` for each chunk.
- `fast_start`: run NEMDE's two fast-start runs when the system has a fast-start unit; `false` solves the single model.

# Returns
The `NamedTuple` of [`_problem_day`](@ref), where `chunks` counts the selected intervals in `n_steps` and
`simulation_build_s`, `execute_s` and `results_s` sum the per-interval model builds, executions and result reads.
`interval_runtimes` has one row per interval.
"""
function _dispatch_intervals(
        db, intervals::Vector{DateTime}, folder::AbstractString;
        optimizer, time_series_in_memory::Bool, on_phase = _no_phase, fast_start::Bool = true,
    )
    chunks = [collect(intervals)]
    folders = [joinpath(folder, "chunk_$k") for k in eachindex(chunks)]
    outs = map(eachindex(chunks)) do k
        _sampled_chunk(db, chunks[k], k, mkpath(folders[k]); optimizer, time_series_in_memory, on_phase, fast_start)
    end
    return _stack_chunks(outs, chunks, folders, length.(chunks))
end

# AEMO's administered price periods from the first to the last of `intervals`, which cap the solved RRP.
_administered_periods(db, intervals) =
    read_administered_periods(db, first(intervals):DISPATCH_INTERVAL:(last(intervals) + DISPATCH_INTERVAL))

# Solves each of `intervals` as a one-step simulation of the run sequence on one shared system, keeping their
# comparison rows.
function _sampled_chunk(
        db, intervals::Vector{DateTime}, k::Integer, folder::AbstractString;
        optimizer, time_series_in_memory::Bool, on_phase, fast_start::Bool = true,
    )
    template = template_nemde()
    on_phase(:system_build)
    t0 = time()
    sys = _build_system(db, first(intervals), last(intervals), folder, time_series_in_memory)
    # The skipped-constraint report depends on the system and template only.
    skipped = template_skipped_constraints(sys, template)
    system_build_s = time() - t0

    on_phase(:execute)
    # PSI resets its timers on every build and execute, so they are summed over the intervals here.
    build_timer, execute_timer = PSI.TimerOutputs.TimerOutput(), PSI.TimerOutputs.TimerOutput()
    timing_rows = _TimingRow[]
    administered = _administered_periods(db, intervals)
    parts = map(intervals) do t
        built = @timed begin
            sequence = nem_dispatch_sequence(
                NEMDispatchProblem, template, sys; optimizer, initial_time = t, name = _DECISION_NAME, fast_start,
            )
            output_dir = mktempdir(folder)
            simulation = PSI.Simulation(;
                name = _SIMULATION_NAME, steps = 1, sequence.models, sequence.sequence,
                simulation_folder = output_dir, initial_time = t,
            )
            status = PSI.build!(simulation; store_systems_in_results = false)
            (; simulation, output_dir, status, sequence.dispatch, sequence.commitment)
        end
        (; simulation, output_dir, dispatch, commitment) = built.value
        merge!(build_timer, PSI.BUILD_PROBLEMS_TIMER)
        if built.value.status != PSI.SimulationBuildStatus.BUILT
            _log_skipped_constraints(skipped)
            error("Interval $t failed to build ($(built.value.status)); see the logs.")
        end
        ran = @timed try
            PSI.execute!(simulation; enable_progress_bar = false)
        catch
            _log_skipped_constraints(skipped)
            rethrow()
        end
        merge!(execute_timer, PSI.RUN_SIMULATION_TIMER)
        ran.value == PSI.RunStatus.SUCCESSFULLY_FINALIZED || error("Interval $t failed to solve ($(ran.value)).")
        read = @timed begin
            simulation_results = PSI.SimulationResults(simulation)
            results = PSI.get_decision_problem_results(simulation_results, _DECISION_NAME)
            (;
                solved = read_solved_interval(results, sys; administered), violations = read_constraint_violations(results, sys),
                stats = _solver_stats_table(results, [t], k, _commitment_solve_times(simulation_results, commitment, 1)),
                rows = _interval_timing_rows(simulation, dispatch, results),
            )
        end
        rm(output_dir; recursive = true)
        (; solved, violations, stats, rows) = read.value
        append!(timing_rows, rows)
        steps = (built, ran, read)
        runtime = (;
            interval = t, simulation_build_s = built.time, execute_s = ran.time, results_s = read.time,
            commitment_solve_s = only(stats.commitment_solve_time), dispatch_solve_s = only(stats.timed_solve_time),
            dual_calculation_s = only(stats.timed_calculate_dual_variables),
            parameter_update_s = sum(row.wall_s for row in rows if row.phase == "parameter_update"; init = 0.0),
            allocated_mib = sum(step.bytes for step in steps) / _MIB, gc_s = sum(step.gctime for step in steps),
            compile_s = sum(step.compile_time for step in steps),
            rss_mib = _rss_mib(), peak_rss_mib = Sys.maxrss() / _MIB,
        )
        return (; solved, violations, stats, runtime)
    end
    write_csv(joinpath(folder, "interval_timings.csv"), _TIMING_COLUMNS, timing_rows)

    on_phase(:compare; build_timer, execute_timer)
    t3 = time()
    selected = Set(intervals)
    published = read_published_interval(db, first(intervals):DISPATCH_INTERVAL:last(intervals))
    published = NamedTuple(
        table => subset(frame, :SETTLEMENTDATE => ByRow(in(selected))) for (table, frame) in pairs(published)
    )
    solved = NamedTuple(
        table => reduce(vcat, [getproperty(part.solved, table) for part in parts]) for table in keys(first(parts).solved)
    )
    violations = reduce(vcat, [part.violations for part in parts])
    comparison = compare_intervals(published, solved)
    compare_s = time() - t3
    # The system build and the comparison are shared by the day's intervals, so each carries an equal share.
    n = length(intervals)
    runtimes = DataFrame([part.runtime for part in parts])
    insertcols!(runtimes, 2, :system_build_s => system_build_s / n)
    insertcols!(runtimes, 6, :compare_s => compare_s / n)
    transform!(
        runtimes,
        [:system_build_s, :simulation_build_s, :execute_s, :results_s, :compare_s] => ByRow(+) => :total_s,
    )
    return (;
        timings = (;
            system_build_s, simulation_build_s = sum(runtimes.simulation_build_s),
            execute_s = sum(runtimes.execute_s), results_s = sum(runtimes.results_s), compare_s,
        ),
        comparison, skipped_constraints = insertcols(skipped, 1, :chunk => fill(k, nrow(skipped))),
        constraint_violations = violations, ramp_violations = _ramp_violations(violations),
        solver_stats = reduce(vcat, [part.stats for part in parts]), interval_runtimes = runtimes,
    )
end

# Stacks the per-chunk tables of a day and tabulates the chunks, with `n_steps` intervals each.
function _stack_chunks(outs, chunks, folders, n_steps)
    stacked(field) = reduce(vcat, [getproperty(out, field) for out in outs])
    chunk_table = DataFrame(
        chunk = eachindex(chunks), start = first.(chunks), stop = last.(chunks), n_steps = n_steps,
        folder = folders,
    )
    for field in (:system_build_s, :simulation_build_s, :execute_s, :results_s, :compare_s)
        chunk_table[!, field] = [getproperty(out.timings, field) for out in outs]
    end
    comparison = NamedTuple(
        table => reduce(vcat, [getproperty(out.comparison, table) for out in outs])
            for table in keys(first(outs).comparison)
    )
    return (;
        chunks = chunk_table, skipped_constraints = stacked(:skipped_constraints), comparison,
        ramp_violations = stacked(:ramp_violations), constraint_violations = stacked(:constraint_violations),
        solver_stats = stacked(:solver_stats), interval_runtimes = stacked(:interval_runtimes),
    )
end

function _write_frame(path, frame)
    write_csv(path, names(frame), zip(eachcol(frame)...))
    return
end

function save_day(folder, result)
    for table in keys(result.comparison)
        _write_frame(joinpath(folder, "comparison_$table.csv"), result.comparison[table])
    end
    for field in (:chunks, :solver_stats, :skipped_constraints, :constraint_violations, :ramp_violations)
        _write_frame(joinpath(folder, "$field.csv"), result[field])
    end
    _write_frame(joinpath(folder, "summary.csv"), comparison_summary(result.comparison))
    runtimes = result.interval_runtimes
    isempty(runtimes) || _write_frame(joinpath(folder, "interval_runtimes.csv"), runtimes)
    # Totals that only the per-interval rows of a sampled day measure; `NaN` on a whole-day run.
    measured(column) = isempty(runtimes) ? NaN : sum(runtimes[!, column])
    return (;
        intervals = nrow(result.solver_stats), chunks = nrow(result.chunks),
        system_build_s = sum(result.chunks.system_build_s),
        model_build_s = sum(result.chunks.simulation_build_s),
        execute_s = sum(result.chunks.execute_s), results_s = sum(result.chunks.results_s),
        compare_s = sum(result.chunks.compare_s),
        solver_s = sum(result.solver_stats.solver_solve_time),
        timed_solve_s = sum(result.solver_stats.timed_solve_time),
        commitment_solve_s = sum(result.solver_stats.commitment_solve_time),
        dual_calculation_s = sum(result.solver_stats.timed_calculate_dual_variables),
        parameter_update_s = measured(:parameter_update_s), compile_s = measured(:compile_s),
        gc_s = measured(:gc_s), allocated_mib = measured(:allocated_mib), peak_rss_mib = Sys.maxrss() / _MIB,
    )
end

# The local clock's offset from UTC, rounded to a quarter hour to absorb the skew between the two reads.
function _utc_offset()
    return _round_utc_offset(Dates.value(Dates.now() - Dates.now(Dates.UTC)))
end

# `value` as a `Float64`, or `NaN` when it is missing.
_nan_if_missing(value) = ismissing(value) ? NaN : Float64(value)

# Rounds a UTC offset in milliseconds to the nearest quarter hour.
function _round_utc_offset(offset_ms::Real)
    return Dates.Millisecond(round(Int, offset_ms / _QUARTER_HOUR_MS) * _QUARTER_HOUR_MS)
end

"""
    _interval_timing_rows(simulation, model, results) -> Vector{_TimingRow}

Builds the `parameter_update` and `solve_and_write` rows of every executed step of `model`.
`parameter_update` runs from the step's start event to its last `ParameterUpdateEvent` (zero when
none is logged); `solve_and_write` runs from there to the step's done event.

# Arguments

  - `simulation`: the simulation whose recorder events are read.
  - `model`: the decision model whose steps are read.
  - `results`: the simulation results whose optimizer statistics supply the solver fields.

# Returns

  - `Vector{_TimingRow}`: one row per phase per step, with the fields of `_TIMING_COLUMNS`.
"""
function _interval_timing_rows(simulation, model, results)
    folder = PSI.get_simulation_dir(simulation)
    name = string(PSI.get_name(model))
    executions = filter(
        e -> string(e.model_name) == name,
        PSI.list_simulation_events(PSI.ProblemExecutionEvent, folder),
    )
    starts = sort(filter(e -> e.status == "start", executions); by = e -> e.step)
    dones = Dict(e.step => e for e in executions if e.status == "done")
    stats = PSI.read_optimizer_stats(results)
    nrow(stats) == length(starts) ||
        error("Model $name: $(nrow(stats)) optimizer stat rows for $(length(starts)) executions.")

    updates = Dict{DateTime, Vector{DateTime}}()
    for event in PSI.list_simulation_events(PSI.ParameterUpdateEvent, folder)
        string(event.model_name) == name || continue
        push!(get!(Vector{DateTime}, updates, event.simulation_time), PSI.IS.get_timestamp(event))
    end

    offset = _utc_offset()
    rows = _TimingRow[]
    for (i, start) in enumerate(starts)
        done = get(dones, start.step, nothing)
        isnothing(done) && error("Model $name: step $(start.step) has no done event.")
        started, finished = PSI.IS.get_timestamp(start), PSI.IS.get_timestamp(done)
        in_window = filter(t -> started <= t <= finished, get(updates, start.simulation_time, DateTime[]))
        updated = isempty(in_window) ? started : maximum(in_window)
        interval = string(start.simulation_time)
        count = start.step - 1
        stat = stats[i, :]
        push!(
            rows, (;
                timestamp_utc = string(updated - offset), interval_aest = interval, execution_count = count,
                phase = "parameter_update", wall_s = Dates.value(updated - started) / 1000,
                allocated_bytes = NaN, gc_s = NaN, compilation_s = NaN,
                timed_solve_s = NaN, pricing_s = NaN, auxiliary_s = NaN,
                schema_version = _TIMING_SCHEMA_VERSION,
            ),
        )
        push!(
            rows, (;
                timestamp_utc = string(finished - offset), interval_aest = interval, execution_count = count,
                phase = "solve_and_write", wall_s = Dates.value(finished - updated) / 1000,
                allocated_bytes = _nan_if_missing(stat.solve_bytes_alloc), gc_s = _nan_if_missing(stat.sec_in_gc),
                compilation_s = NaN, timed_solve_s = stat.timed_solve_time,
                pricing_s = stat.timed_calculate_dual_variables, auxiliary_s = stat.timed_calculate_aux_variables,
                schema_version = _TIMING_SCHEMA_VERSION,
            ),
        )
    end
    return rows
end

"""
    _write_interval_timings!(simulation, model, results) -> String

Writes `interval_timings.csv` into the model's output directory, one row per phase per step from
[`_interval_timing_rows`](@ref). Fields the recorder does not provide are `NaN`. `timestamp_utc` is
the end of each phase, converted from local time with one offset, so a run spanning a DST change is
off by an hour after the change.

# Arguments

  - `simulation`: the simulation whose recorder events are read.
  - `model`: the decision model whose output directory receives the CSV.
  - `results`: the simulation results whose optimizer statistics supply the solver fields.

# Returns

  - `String`: the path of the written `interval_timings.csv`.
"""
function _write_interval_timings!(simulation, model, results)
    path = joinpath(PSI.get_output_dir(model), "interval_timings.csv")
    rows = _interval_timing_rows(simulation, model, results)
    write_csv(path, _TIMING_COLUMNS, rows)
    return path
end

# Writes `text` to `path` through a temporary file, so a polling supervisor never reads a partial file.
function _publish(path, text)
    open(path * ".tmp", "w") do io
        write(io, text)
    end
    Base.Filesystem.rename(path * ".tmp", path)
    return
end

# The provenance of this worker process, captured once at start: its revision, checkout state, and
# snapshots of the package and runner sources it loaded, under `folder/worker_<pid>`.
function _worker_provenance(folder)
    pid = getpid()
    worker_folder = joinpath(folder, "worker_$pid")
    package_root = dirname(dirname(pathof(AustralianElectricityMarkets)))
    revision = try
        readchomp(`git -C $package_root rev-parse HEAD`)
    catch
        "unknown"
    end
    checkout_status = try
        readchomp(`git -C $package_root status --porcelain`)
    catch
        "unknown"
    end
    package_source = joinpath(worker_folder, "package_source")
    package_hashes = BatchRunSupport.snapshot_package_sources(package_root, package_source)
    runner_source = joinpath(worker_folder, "runner_source")
    mkpath(runner_source)
    for name in readdir(@__DIR__)
        any(ext -> endswith(name, ext), (".jl", ".py", ".md")) && cp(joinpath(@__DIR__, name), joinpath(runner_source, name))
    end
    source_hashes = Dict(
        name => bytes2hex(sha256(read(joinpath(runner_source, name)))) for name in readdir(runner_source) if endswith(name, ".jl")
    )
    return (;
        pid, started_utc = string(now(UTC)), revision, checkout_status, package_source,
        package_source_hashes = package_hashes, runner_source, source_hashes,
    )
end

function main(folder, day::Date; worker = _worker_provenance(folder))
    config = TOML.parsefile(joinpath(folder, "run.toml"))
    day_folder = joinpath(folder, string(day))
    time_series_in_memory = parse(Bool, config["time-series-in-memory"])
    closed_loop = parse(Bool, get(config, "closed-loop", "false"))
    fast_start = parse(Bool, get(config, "fast-start", "true"))
    sampled = !isempty(config["sample"]) || !isempty(config["intervals-file"])
    day_intervals = sampled ? get(
            BatchRunSupport.intervals_by_day(BatchRunSupport.read_intervals_file(joinpath(folder, "selected_intervals.csv"))),
            day, DateTime[],
        ) : DateTime[]
    sampled && isempty(day_intervals) && error("No selected intervals fall in trading day $day.")
    provenance = Dict(
        "interval_sampling" => Dict{String, Any}(
            "mode" => isempty(config["sample"]) ? (isempty(config["intervals-file"]) ? "none" : "file") : "two_curve",
            "sample" => config["sample"], "intervals_file" => config["intervals-file"],
            "seed" => config["seed"], "first" => config["first"], "last" => config["last"],
            "day_intervals" => length(day_intervals),
        ),
        "revision" => worker.revision, "supervisor_revision" => config["git_revision"],
        "worker_pid" => worker.pid, "worker_started_utc" => worker.started_utc,
        "package_source" => worker.package_source, "runner_source" => worker.runner_source,
        "time_series_in_memory" => time_series_in_memory, "closed_loop" => closed_loop, "fast_start" => fast_start,
        "checkout_status" => worker.checkout_status, "package_source_hashes" => worker.package_source_hashes,
        "optimization_level" => Int(Base.JLOptions().opt_level),
        "julia" => string(VERSION), "psi" => string(Base.pkgversion(PSI)),
        "highs_package" => string(Base.pkgversion(HiGHS)),
        "hdf5" => string(Base.pkgversion(HDF5)),
        "aem" => string(Base.pkgversion(AustralianElectricityMarkets)),
        "aem_simulations" => string(Base.pkgversion(AustralianElectricityMarketsSimulations)),
        "interval_time_zone" => "fixed AEST UTC+10", "intervention" => 0,
        "mip_rel_gap" => Dict(NEMDE_HIGHS_OPTIONS)["mip_rel_gap"], "mip_abs_gap" => Dict(NEMDE_HIGHS_OPTIONS)["mip_abs_gap"],
        "highs_options" => Dict{String, Any}(name => value for (name, value) in NEMDE_HIGHS_OPTIONS),
        "instrumentation" => "interval_timings.csv is read from PSI recorder events and optimizer stats after execute!; TimerOutputs trees in timers_*.toml overlap",
        "source_hashes" => worker.source_hashes,
    )
    mkpath(day_folder)
    open(joinpath(day_folder, "provenance.toml"), "w") do io
        TOML.print(io, provenance)
    end
    started_ns = parse(UInt64, config["started_ns"])
    elapsed() = (time_ns() - started_ns) / 1.0e9
    optimizer = nemde_optimizer(; output_flag = false, threads = parse(Int, config["solver-threads"]))
    try
        chunk_index = 0
        # A whole-day chunk builds once, so its build timer is final at `:execute`; a sampled chunk passes the
        # timers it summed over its intervals at `:compare`.
        function on_phase(phase; build_timer = PSI.BUILD_PROBLEMS_TIMER, execute_timer = PSI.RUN_SIMULATION_TIMER)
            phase == :system_build && (chunk_index += 1)
            timers = if phase == :execute && !sampled
                ("build" => build_timer,)
            elseif phase == :compare
                sampled ? ("build" => build_timer, "execute" => execute_timer) : ("execute" => execute_timer,)
            else
                ()
            end
            for (label, timer) in timers
                open(joinpath(day_folder, "timers_$(label)_chunk_$(chunk_index).toml"), "w") do io
                    TOML.print(io, PSI.TimerOutputs.todict(timer))
                end
            end
            write_status(folder, string(phase); trading_day = string(day))
            event = (; timestamp_utc = string(now(UTC)), elapsed_s = elapsed(), trading_day = day, phase, pid = getpid())
            write_csv(joinpath(folder, "phases.csv"), BatchRunSupport.PHASE_COLUMNS, [values(event)]; append = true)
            println("$(event.timestamp_utc) $day $phase elapsed=$(round(event.elapsed_s; digits = 2))s")
            flush(stdout)
            return
        end
        db = aem_connect(HiveConfiguration(hive_location = config["hive"]))
        try
            result = if sampled
                _dispatch_intervals(db, day_intervals, day_folder; optimizer, time_series_in_memory, on_phase, fast_start)
            else
                _problem_day(
                    db, BatchRunSupport.batch_steps(config, day), day_folder;
                    optimizer, time_series_in_memory, cache_size_mib = parse(Int, config["cache-size-mib"]), on_phase,
                    problem = closed_loop ? NEMClosedLoopDispatchProblem : NEMDispatchProblem, fast_start,
                )
            end
            on_phase(:export)
            totals = save_day(day_folder, result)
            println("Completed $day: $totals")
            flush(stdout)
            _publish(
                joinpath(day_folder, "worker_outcome.toml"),
                sprint(TOML.print, Dict(string(k) => v for (k, v) in pairs(totals))),
            )
        finally
            DuckDB.close(db.db)
        end
    catch err
        _publish(joinpath(day_folder, "worker_error.txt"), sprint(showerror, err, catch_backtrace()) * "\n")
        rethrow()
    end
    return
end

# Runs each trading day named on stdin, one per line, in this process until stdin closes. A failed day
# is recorded in its folder and the next day runs.
function serve(folder; package_load_s = NaN)
    worker = _worker_provenance(folder)
    write_csv(
        joinpath(folder, "workers.csv"), BatchRunSupport.WORKER_COLUMNS,
        [(worker.pid, worker.started_utc, package_load_s)]; append = true,
    )
    for line in eachline(stdin)
        isempty(strip(line)) && continue
        day = Date(strip(line))
        try
            main(folder, day; worker)
        catch err
            err isa InterruptException && rethrow()
            error_path = joinpath(folder, string(day), "worker_error.txt")
            isfile(error_path) || _publish(error_path, sprint(showerror, err, catch_backtrace()) * "\n")
        end
        # Timers are reset between days so a sampled day's first timer file does not hold the previous day's last build.
        PSI.TimerOutputs.reset_timer!(PSI.BUILD_PROBLEMS_TIMER)
        PSI.TimerOutputs.reset_timer!(PSI.RUN_SIMULATION_TIMER)
        GC.gc()
        # WeakKeyDict entries are purged only on access, so purging drops the finished day's model and system.
        AustralianElectricityMarketsSimulations.purge_container_state!()
        GC.gc()
        write_csv(
            joinpath(folder, "worker_memory.csv"), BatchRunSupport.MEMORY_COLUMNS,
            [(day, getpid(), Base.gc_live_bytes() / _MIB, _rss_mib(), Sys.maxrss() / _MIB)]; append = true,
        )
    end
    return
end

# Resident set size of this process in MiB, read from `ps` (KiB on Linux and macOS), or `NaN` when `ps` fails.
function _rss_mib()
    kib = try
        parse(Float64, strip(readchomp(`ps -o rss= -p $(getpid())`)))
    catch
        return NaN
    end
    return kib / 2^10
end

end
