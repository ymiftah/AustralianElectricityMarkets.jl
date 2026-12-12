module BatchRunSupport

using Dates
using Random
using TOML
using SHA
using DataFrames
using DuckDB

export scheduled_days, trading_steps, batch_steps, may_start_day, parse_options, write_status,
    read_status, write_csv, supervise, run_schedule, two_curve_sample, ldc_day_sample, ldc_interval_sample, read_intervals_file,
    intervals_by_day, selected_intervals

include(joinpath(@__DIR__, "..", "common", "stdlib.jl"))

# Headers of the run-folder tables that every worker appends to. The supervisor writes them before the
# workers start, so parallel workers never race to write a header.
const PHASE_COLUMNS = ("timestamp_utc", "elapsed_s", "trading_day", "phase", "pid")
const MEMORY_COLUMNS = ("trading_day", "pid", "gc_live_mib", "rss_mib", "peak_rss_mib")
const WORKER_COLUMNS = ("pid", "started_utc", "package_load_s")

# Whether macOS Low Power Mode is on, which roughly halves the processor speed: "true", "false", or "unknown"
# off macOS or when `pmset` fails.
function low_power_mode()
    Sys.isapple() || return "unknown"
    try
        setting = match(r"lowpowermode\s+(\d)", readchomp(`pmset -g`))
        return isnothing(setting) ? "unknown" : string(setting.captures[1] == "1")
    catch
        return "unknown"
    end
end

# The number of performance cores: the macOS performance level, half the hardware threads elsewhere.
function performance_cores()
    if Sys.isapple()
        try
            return parse(Int, readchomp(`sysctl -n hw.perflevel0.physicalcpu`))
        catch
        end
    end
    return max(1, Sys.CPU_THREADS ÷ 2)
end

# The package files whose sources are hashed and snapshotted: a commit alone does not identify a dirty checkout.
function package_source_files(root)
    files = String[]
    for package in (
            "",
            "AustralianElectricityMarkets",
            "AustralianElectricityMarketsCache",
            "AustralianElectricityMarketsData",
            "AustralianElectricityMarketsSimulations",
            "benchmarks",
        )
        for name in ("Project.toml", "Manifest.toml", joinpath("test", "Project.toml"), joinpath("test", "Manifest.toml"))
            path = joinpath(root, package, name)
            isfile(path) && push!(files, path)
        end
        source = joinpath(root, package, "src")
        isdir(source) || continue
        for (folder, _, names) in walkdir(source), name in names
            endswith(name, ".jl") && push!(files, joinpath(folder, name))
        end
    end
    return files
end

# Copies each package file under `output` and returns the hashes of the bytes copied, reading each file once.
function snapshot_package_sources(root, output)
    hashes = Dict{String, String}()
    for path in package_source_files(root)
        relative = relpath(path, root)
        data = read(path)
        destination = joinpath(output, relative)
        mkpath(dirname(destination))
        write(destination, data)
        hashes[relative] = bytes2hex(sha256(data))
    end
    return hashes
end

function scheduled_days(first_day::Date, last_day::Date, seed::Integer)
    first_day <= last_day || throw(ArgumentError("first day must not follow last day"))
    return shuffle!(Xoshiro(seed), collect(first_day:Day(1):last_day))
end

function trading_steps(day::Date)
    return (DateTime(day) + Hour(4) + Minute(5)):Minute(5):(DateTime(day + Day(1)) + Hour(4))
end

function may_start_day(elapsed_s::Real, budget_s::Real)
    return elapsed_s < budget_s
end

"""
    batch_steps(options, day::Date) -> StepRange{DateTime}

Returns the interval-ending timestamps to run for `day`: the `intervals` five-minute steps from `start`
when `start` is set, otherwise the whole trading day.

# Arguments
- `options`: the parsed options or the `run.toml` configuration, with string values.
- `day`: the trading day.

# Returns
A `StepRange{DateTime}` with a five-minute step.
"""
function batch_steps(options, day::Date)
    isempty(options["start"]) && return trading_steps(day)
    start = DateTime(options["start"])
    return start:Minute(5):(start + Minute(5) * (parse(Int, options["intervals"]) - 1))
end

include("ldc_sample.jl")

"""
    read_intervals_file(path) -> Vector{DateTime}

Reads a CSV of interval-ending timestamps with the header `interval` and one ISO timestamp per row.

# Arguments
- `path`: the CSV file.

# Returns
The sorted `Vector{DateTime}`. Throws `ArgumentError` for a missing or other header, an unparsable
timestamp, a timestamp off the five-minute grid, a duplicate, or an empty list.
"""
function read_intervals_file(path)
    isfile(path) || throw(ArgumentError("intervals file does not exist: $path"))
    lines = filter(!isempty, strip.(readlines(path)))
    !isempty(lines) && first(lines) == "interval" || throw(ArgumentError("intervals file must start with the header `interval`: $path"))
    intervals = map(lines[2:end]) do text
        t = try
            DateTime(text)
        catch
            throw(ArgumentError("intervals file has an unparsable timestamp: $text"))
        end
        second(t) == 0 && millisecond(t) == 0 && minute(t) % 5 == 0 ||
            throw(ArgumentError("intervals file timestamp is off the 5-minute grid: $text"))
        return t
    end
    isempty(intervals) && throw(ArgumentError("intervals file has no intervals: $path"))
    allunique(intervals) || throw(ArgumentError("intervals file has duplicate timestamps: $path"))
    return sort!(intervals)
end

"""
    selected_intervals(options) -> Union{Nothing, Vector{DateTime}}

Returns the interval-ending timestamps selected by `--intervals-file` or `--sample`, or `nothing` when
neither is set.

# Arguments
- `options`: the parsed options or the `run.toml` configuration, with string values.

# Returns
The sorted `Vector{DateTime}`, or `nothing` for whole-day and `--start` runs.
"""
function selected_intervals(options)
    if !isempty(options["intervals-file"])
        return read_intervals_file(options["intervals-file"])
    elseif !isempty(options["sample"])
        return two_curve_sample(
            abspath(expanduser(options["hive"])), Date(options["first"]), Date(options["last"]);
            days = parse(Int, options["sample-days"]), intervals = parse(Int, options["sample"]),
            seed = parse(Int, options["seed"]),
        ).stamps
    end
    return nothing
end

"""
    intervals_by_day(intervals) -> Dict{Date, Vector{DateTime}}

Groups interval-ending timestamps by the trading day they belong to.

# Arguments
- `intervals`: the interval-ending timestamps.

# Returns
A `Dict` from trading day to the sorted timestamps of that day. An interval ending 00:05 through 04:00
belongs to the previous calendar day's trading day.
"""
function intervals_by_day(intervals)
    grouped = Dict{Date, Vector{DateTime}}()
    for t in sort(intervals)
        push!(get!(Vector{DateTime}, grouped, _trading_day(t)), t)
    end
    return grouped
end

# Requires `--start` and `--intervals` together, and a range that stays within one trading day.
function _validate_range(options)
    start_text, intervals_text = options["start"], options["intervals"]
    modes = count(!isempty, (start_text, options["intervals-file"], options["sample"], options["day"]))
    modes <= 1 || throw(ArgumentError("--day, --start/--intervals, --intervals-file and --sample are alternatives; give only one"))
    isempty(start_text) == isempty(intervals_text) ||
        throw(ArgumentError("--start and --intervals must be given together"))
    isempty(start_text) && return
    start = try
        DateTime(start_text)
    catch
        throw(ArgumentError("--start must be an ISO datetime such as 2026-06-04T04:05:00, got $start_text"))
    end
    second(start) == 0 && millisecond(start) == 0 && minute(start) % 5 == 0 ||
        throw(ArgumentError("--start must lie on a 5-minute boundary, got $start_text"))
    intervals = try
        parse(Int, intervals_text)
    catch
        throw(ArgumentError("--intervals must be an integer, got $intervals_text"))
    end
    intervals > 0 || throw(ArgumentError("--intervals must be positive"))
    day = _trading_day(start)
    start + Minute(5) * (intervals - 1) <= last(trading_steps(day)) ||
        throw(ArgumentError("--start with --intervals $intervals runs past trading day $day"))
    return
end

function parse_options(args)
    options = Dict(
        "first" => "2026-01-01", "last" => "2026-06-30", "hours" => "10",
        "seed" => "20261026", "hive" => joinpath(homedir(), ".nemdb_cache"),
        "output" => "", "intervals-file" => "", "sample" => "", "sample-days" => "20", "day" => "",
        "solver-threads" => "1", "cache-size-mib" => "64", "workers" => "1", "report" => "true",
        "time-series-in-memory" => "true", "closed-loop" => "false", "fast-start" => "true", "start" => "", "intervals" => "",
    )
    iseven(length(args)) || throw(ArgumentError("options require --name value pairs; use --help"))
    for i in 1:2:length(args)
        key = startswith(args[i], "--") ? args[i][3:end] : ""
        haskey(options, key) || throw(ArgumentError("unknown option $(args[i]); use --help"))
        options[key] = args[i + 1]
    end
    if !isempty(options["day"])
        day = tryparse(Date, options["day"])
        isnothing(day) && throw(ArgumentError("--day must be an ISO date such as 2025-04-15, got $(options["day"])"))
        # One whole trading day is the whole-day schedule of a one-day period.
        options["first"] = options["last"] = string(day)
    end
    Date(options["first"]) <= Date(options["last"]) || throw(ArgumentError("first day must not follow last day"))
    hours = parse(Float64, options["hours"])
    isfinite(hours) && hours > 0 || throw(ArgumentError("--hours must be finite and positive"))
    for key in ("solver-threads", "cache-size-mib", "workers")
        something(tryparse(Int, options[key]), 0) > 0 || throw(ArgumentError("--$key must be a positive integer"))
    end
    for key in ("time-series-in-memory", "closed-loop", "fast-start", "report")
        try
            parse(Bool, options[key])
        catch
            throw(ArgumentError("--$key must be true or false"))
        end
    end
    parse(Int, options["seed"])
    isempty(options["output"]) && throw(ArgumentError("--output FOLDER is required; use --help"))
    _validate_range(options)
    if !isempty(options["intervals-file"]) || !isempty(options["sample"])
        parse(Bool, options["closed-loop"]) &&
            throw(ArgumentError("--closed-loop true needs consecutive intervals; it cannot be combined with --sample or --intervals-file"))
        isempty(options["sample"]) || (parse(Int, options["sample"]) > 0 || throw(ArgumentError("--sample must be positive")))
        parse(Int, options["sample-days"]) > 0 || throw(ArgumentError("--sample-days must be positive"))
        options["intervals-file"] = isempty(options["intervals-file"]) ? "" : abspath(expanduser(options["intervals-file"]))
        isempty(options["intervals-file"]) || selected_intervals(options)
    end
    options["output"] = abspath(expanduser(options["output"]))
    options["hive"] = abspath(expanduser(options["hive"]))
    return options
end

function write_status(folder, phase; trading_day = "", details = "")
    path = joinpath(folder, "status.toml")
    # One temporary file per process: parallel workers and the supervisor all write this status.
    temporary = "$path.$(getpid()).tmp"
    open(temporary, "w") do io
        TOML.print(
            io, Dict(
                "phase" => phase, "trading_day" => trading_day, "details" => details,
                "updated_utc" => string(now(UTC))
            )
        )
    end
    # Replace the status atomically while the supervisor reads it.
    Base.Filesystem.rename(temporary, path)
    return
end

# The trading day and phase the worker last wrote to `status.toml`, or `("", "loading")` before it writes one.
function read_status(folder)
    path = joinpath(folder, "status.toml")
    status = isfile(path) ? TOML.parsefile(path) : Dict{String, Any}()
    return (; trading_day = get(status, "trading_day", ""), phase = get(status, "phase", "loading"))
end


"""
    run_schedule(execute_day, folder, days, budget_s; elapsed, workers = 1) -> NamedTuple

Runs `days` in order through `workers` slots that each take the next day when free. No day starts once
`elapsed()` reaches `budget_s`; a day that has started always finishes. A failed day is recorded in
`failures.csv` and its `error.txt`, and the schedule continues.

# Arguments
- `execute_day`: called as `execute_day(day, day_folder, slot)`; returns the day's totals for `days.csv`.
- `folder`: the run folder.
- `days`: the trading days, in the order to run them.
- `budget_s`: the wall-time budget in seconds.
- `elapsed`: returns the seconds since the run started.
- `workers`: the number of slots running days at the same time.

# Returns
A `NamedTuple` of `completed`, `failed` and `reason` (`"budget"` or `"exhausted"`).
"""
function run_schedule(execute_day, folder, days, budget_s; elapsed, workers::Integer = 1)
    completed, failed, next, reason = 0, 0, 1, "exhausted"
    function serve_slot(slot)
        while next <= length(days)
            if !may_start_day(elapsed(), budget_s)
                reason = "budget"
                return
            end
            day = days[next]
            next += 1
            day_folder = joinpath(folder, string(day))
            mkdir(day_folder)
            started = elapsed()
            write_status(folder, "starting_day"; trading_day = string(day))
            try
                totals = execute_day(day, day_folder, slot)
                row = (; trading_day = day, status = "completed", elapsed_s = elapsed() - started, totals...)
                write_csv(joinpath(folder, "days.csv"), keys(row), [values(row)]; append = true)
                completed += 1
            catch err
                err isa InterruptException && rethrow()
                message = sprint(showerror, err, catch_backtrace())
                write(joinpath(day_folder, "error.txt"), message * "\n")
                row = (; trading_day = day, status = "failed", elapsed_s = elapsed() - started, error = message)
                write_csv(joinpath(folder, "failures.csv"), keys(row), [values(row)]; append = true)
                @error "Trading day $day failed; continuing with the next scheduled day" exception = (err, catch_backtrace())
                failed += 1
            end
            write_status(folder, "between_days"; trading_day = string(day), details = "completed=$completed failed=$failed")
        end
        return
    end
    if workers == 1
        serve_slot(1)
    else
        # Cooperative tasks on one thread: the counters above are only touched between yields.
        @sync for slot in 1:workers
            @async serve_slot(slot)
        end
    end
    return (; completed, failed, reason)
end

function supervise(options)
    folder = options["output"]
    ispath(folder) && throw(ArgumentError("output already exists: $folder; choose a new run folder"))
    isdir(options["hive"]) || throw(ArgumentError("cache directory does not exist: $(options["hive"])"))
    workers = parse(Int, options["workers"])
    workers <= performance_cores() ||
        @warn "--workers $workers exceeds the $(performance_cores()) performance cores: the workers share cores, so the recorded run times are inflated"
    low_power = low_power_mode()
    low_power == "true" &&
        @warn "macOS Low Power Mode is on (the default on battery): the recorded run times are about twice those on mains power"
    # The sample is drawn before the run folder exists, so a rejected sample leaves nothing behind.
    sample = isempty(options["sample"]) ? nothing : two_curve_sample(
            options["hive"], Date(options["first"]), Date(options["last"]);
            days = parse(Int, options["sample-days"]), intervals = parse(Int, options["sample"]), seed = parse(Int, options["seed"]),
        )
    selected = isnothing(sample) ? selected_intervals(options) : sample.stamps
    mkpath(dirname(folder))
    mkdir(folder)
    started_ns = time_ns()
    config = merge(
        options, Dict(
            "started_ns" => string(started_ns), "started_utc" => string(now(UTC)),
            "julia_version" => string(VERSION), "mip_rel_gap" => "1e-9", "mip_abs_gap" => "1e-10",
            "low_power_mode" => low_power,
        )
    )
    config["git_revision"] = try
        readchomp(`git -C $(@__DIR__) rev-parse HEAD`)
    catch
        "unknown"
    end
    open(joinpath(folder, "run.toml"), "w") do io
        TOML.print(io, config)
    end
    by_day = isnothing(selected) ? nothing : intervals_by_day(selected)
    days = if !isnothing(by_day)
        if !isnothing(sample)
            write_csv(joinpath(folder, "ldc_days.csv"), names(sample.days), eachrow(sample.days))
            write_csv(joinpath(folder, "ldc_intervals.csv"), names(sample.intervals), eachrow(sample.intervals))
        end
        write_csv(joinpath(folder, "selected_intervals.csv"), ("interval",), ((t,) for t in selected))
        shuffle!(Xoshiro(parse(Int, options["seed"])), sort!(collect(keys(by_day))))
    elseif isempty(options["start"])
        scheduled_days(Date(options["first"]), Date(options["last"]), parse(Int, options["seed"]))
    else
        [_trading_day(DateTime(options["start"]))]
    end
    day_steps(day) = isnothing(by_day) ? batch_steps(options, day) : by_day[day]
    write_csv(
        joinpath(folder, "scheduled_days.csv"), ("order", "trading_day", "start", "stop", "n_intervals"),
        ((i, day, first(day_steps(day)), last(day_steps(day)), length(day_steps(day))) for (i, day) in enumerate(days))
    )
    for (name, columns) in ("phases.csv" => PHASE_COLUMNS, "worker_memory.csv" => MEMORY_COLUMNS, "workers.csv" => WORKER_COLUMNS)
        write_csv(joinpath(folder, name), columns, ())
    end
    write_status(folder, "loading")
    project = dirname(Base.active_project())
    script = joinpath(@__DIR__, "batch_run.jl")
    println("Run output: $folder\nDetailed log: $(joinpath(folder, "run.log"))")
    flush(stdout)
    command = `$(Base.julia_cmd()) --project=$project $script --worker-loop $folder`
    slots = [Ref{Union{Nothing, Base.Process}}(nothing) for _ in 1:workers]
    elapsed() = (time_ns() - started_ns) / 1.0e9
    outcome = open(joinpath(folder, "run.log"), "a") do log
        returned = false
        try
            result = run_schedule(folder, days, 3600 * parse(Float64, options["hours"]); elapsed, workers) do day, day_folder, slot
                # One worker reports its phases as they change; parallel workers report each finished day.
                run_day!(slots[slot], command, folder, day, day_folder, started_ns, log; notice = workers == 1)
                totals = TOML.parsefile(joinpath(day_folder, "worker_outcome.toml"))
                if workers > 1
                    println("$(now(UTC)) elapsed=$(round(elapsed(); digits = 1))s $day completed ($(totals["intervals"]) intervals)")
                    flush(stdout)
                end
                return (; (Symbol(k) => v for (k, v) in sort!(collect(totals); by = first))...)
            end
            returned = true
            result
        finally
            foreach(slot -> _stop_worker!(slot; graceful = returned), slots)
        end
    end
    open(joinpath(folder, "outcome.toml"), "w") do io
        TOML.print(
            io, Dict(
                "completed" => outcome.completed, "failed" => outcome.failed,
                "reason" => outcome.reason, "elapsed_s" => (time_ns() - started_ns) / 1.0e9
            )
        )
    end
    write_status(folder, "finished"; details = "$(outcome.reason): completed=$(outcome.completed) failed=$(outcome.failed)")
    println("Run finished. See $(joinpath(folder, "status.toml")) and days.csv.")
    outcome.completed > 0 || error("No trading days completed; inspect failures.csv and per-day worker_error.txt files")
    return
end

# Prints the worker's phase when it changes and at least once a minute; returns the updated notice state.
function _notify(folder, started_ns, worker, last; notice)
    elapsed_s = (time_ns() - started_ns) / 1.0e9
    status = read_status(folder)
    phase = "$(status.trading_day) $(status.phase)"
    (notice && (phase != last.phase || elapsed_s - last.at >= 60)) || return last
    println("$(now(UTC)) elapsed=$(round(elapsed_s; digits = 1))s $phase pid=$(getpid(worker))")
    flush(stdout)
    return (; at = elapsed_s, phase)
end

# Stops a worker that is still running: SIGTERM, then SIGKILL if it ignores SIGTERM for 5 s.
function _reap!(worker::Base.Process)
    if process_running(worker)
        kill(worker, Base.SIGTERM)
        # Reap even children that ignore SIGTERM, without waiting indefinitely.
        timedwait(() -> !process_running(worker), 5.0; pollint = 0.05) == :timed_out && kill(worker, Base.SIGKILL)
        try
            wait(worker)
        catch err
            err isa ProcessFailedException || rethrow()
        end
    end
    return
end

# Stops the worker in `worker_ref` and empties the reference. Graceful closes its stdin so its loop ends, and
# waits up to 30 s for it to exit before `_reap!`; otherwise it is reaped at once.
function _stop_worker!(worker_ref; graceful::Bool)
    running = worker_ref[]
    worker_ref[] = nothing
    isnothing(running) && return
    if graceful && process_running(running)
        close(running.in)
        timedwait(() -> !process_running(running), 30.0; pollint = 0.05)
    end
    _reap!(running)
    return
end

# Starts the worker in `worker_ref` unless one is running there, and returns it.
function _start_worker!(worker_ref, command::Cmd, folder, day::Date, log)
    if isnothing(worker_ref[]) || !process_running(worker_ref[])
        write_status(folder, "loading"; trading_day = string(day))
        worker_ref[] = open(pipeline(command; stdout = log, stderr = log), "w")
    end
    return worker_ref[]
end

# Runs one day in the persistent worker in `worker_ref`, starting it when none is running, and waits until the
# day's `worker_outcome.toml` or `worker_error.txt` appears. The supervisor polls the status every `poll_seconds`
# and never interrupts an admitted day. Throws `ProcessFailedException` when the worker exits without either file.
function run_day!(
        worker_ref, command::Cmd, folder, day::Date, day_folder, started_ns, log;
        poll_seconds = 5.0, notice = true, on_poll = nothing,
    )
    worker = _start_worker!(worker_ref, command, folder, day, log)
    try
        println(worker, day)
        flush(worker)
    catch err
        err isa Union{Base.IOError, EOFError} || rethrow()
        # The worker died before reading the day: restart it and send the day once more.
        _stop_worker!(worker_ref; graceful = false)
        worker = _start_worker!(worker_ref, command, folder, day, log)
        println(worker, day)
        flush(worker)
    end
    outcome_path = joinpath(day_folder, "worker_outcome.toml")
    error_path = joinpath(day_folder, "worker_error.txt")
    last = (; at = -Inf, phase = "")
    while !isfile(outcome_path) && !isfile(error_path) && process_running(worker)
        isnothing(on_poll) || on_poll(worker)
        last = _notify(folder, started_ns, worker, last; notice)
        # Wake as soon as the day's files appear or the worker exits rather than at the next poll.
        timedwait(() -> isfile(outcome_path) || isfile(error_path) || !process_running(worker), poll_seconds; pollint = 0.05)
    end
    isfile(outcome_path) && return
    isfile(error_path) && error(read(error_path, String))
    _stop_worker!(worker_ref; graceful = false)
    throw(ProcessFailedException(worker))
end

end
