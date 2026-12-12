using Dates
using DataFrames
using Test

isdefined(@__MODULE__, :BatchRunSupport) ||
    include(joinpath(@__DIR__, "..", "runner", "batch_run_support.jl"))
using .BatchRunSupport

@testset "overnight day selection and budget" begin
    days = scheduled_days(Date(2026, 1, 1), Date(2026, 6, 30), 17)
    @test sort(days) == collect(Date(2026, 1, 1):Day(1):Date(2026, 6, 30))
    @test days == scheduled_days(Date(2026, 1, 1), Date(2026, 6, 30), 17)
    @test days != scheduled_days(Date(2026, 1, 1), Date(2026, 6, 30), 18)
    @test trading_steps(Date(2026, 6, 30)) == DateTime(2026, 6, 30, 4, 5):Minute(5):DateTime(2026, 7, 1, 4)
    @test may_start_day(35999.0, 36000.0)
    @test !may_start_day(36000.0, 36000.0)
    @test_throws ArgumentError scheduled_days(Date(2026, 7, 1), Date(2026, 1, 1), 1)
    @test_throws ArgumentError parse_options(String[])
    defaults = parse_options(["--output", "runs/x"])
    @test defaults["output"] == abspath("runs/x")
    @test batch_steps(parse_options(["--output", "x", "--start", "2026-06-04T04:05:00", "--intervals", "10"]), Date(2026, 6, 4)) ==
        DateTime(2026, 6, 4, 4, 5):Minute(5):DateTime(2026, 6, 4, 4, 50)
    @test batch_steps(defaults, Date(2026, 6, 4)) == trading_steps(Date(2026, 6, 4))
    out = ["--output", "x"]
    for extra in (
            ["--hours", "0"], ["--hours", "NaN"], ["--sample-seconds", "5"], ["--unknown", "x"], ["--output"],
            ["--time-series-in-memory", "yes"], ["--closed-loop", "maybe"],
            ["--start", "2026-06-04T04:05:00"], ["--intervals", "10"],
            ["--start", "2026-06-04T04:07:00", "--intervals", "10"], ["--start", "2026-06-04T04:05:00", "--intervals", "0"],
            ["--start", "2026-06-05T04:00:00", "--intervals", "2"],
        )
        @test_throws ArgumentError parse_options([out; extra])
    end
    @test_throws ArgumentError parse_options(["--output"])
end

@testset "interval sampling options, reproducibility and trading-day grouping" begin
    # Synthetic days and intervals: the samplers need the cache only for the reads, not for the draw itself.
    daily = DataFrame(
        trading_day = [Date(2025, 1, 1) + Day(i) for i in 0:49],
        mean_mw = [15_000.0 + 300.0 * i^1.3 for i in 0:49],
        mean_price = [50.0 * sin(i / 3) + (i == 7 ? 4000.0 : 0.0) for i in 0:49],
    )
    days = ldc_day_sample(daily, 20, 1)
    @test nrow(days) == 20 && issorted(days.trading_day) && allunique(days.trading_day)
    @test days == ldc_day_sample(daily, 20, 1)
    @test ldc_day_sample(daily, 20, 1) != ldc_day_sample(daily, 20, 2)
    @test sort(days.pick) == 1:20
    @test ldc_day_sample(daily, 50, 3).trading_day == daily.trading_day
    @test_throws ArgumentError ldc_day_sample(daily, 51, 3)

    pool = DataFrame(
        interval = [DateTime(2025, 1, 1, 4, 5) + Minute(5i) for i in 0:1499],
        demand_mw = [10_000.0 + 20.0 * i for i in 0:1499],
        price = [-100.0 + 0.2 * i^1.5 for i in 0:1499],
    )
    drawn = ldc_interval_sample(pool, 1000, 1)
    @test nrow(drawn) == 1000 && issorted(drawn.interval) && allunique(drawn.interval)
    @test drawn == ldc_interval_sample(pool, 1000, 1)
    @test ldc_interval_sample(pool, 1000, 1) != ldc_interval_sample(pool, 1000, 2)
    @test_throws ArgumentError ldc_interval_sample(pool, 1501, 3)

    # The sample reaches both ends of each curve, which a uniform draw of 1000 of 1500 would not guarantee.
    @test minimum(drawn.demand_rank) == 0.0 && maximum(drawn.demand_rank) == 1.0
    @test minimum(drawn.price_rank) == 0.0 && maximum(drawn.price_rank) == 1.0

    grouped = intervals_by_day(
        [DateTime(2026, 7, 1, 0, 5), DateTime(2026, 6, 30, 4, 5), DateTime(2026, 7, 1, 4), DateTime(2026, 7, 1, 4, 5)],
    )
    @test grouped == Dict(
        Date(2026, 6, 30) => [DateTime(2026, 6, 30, 4, 5), DateTime(2026, 7, 1, 0, 5), DateTime(2026, 7, 1, 4)],
        Date(2026, 7, 1) => [DateTime(2026, 7, 1, 4, 5)],
    )
    @test sum(length, values(intervals_by_day(drawn.interval))) == 1000

    sampled = parse_options(["--output", "x", "--sample", "50", "--sample-days", "5"])
    @test sampled["sample-days"] == "5" && sampled["sample"] == "50"
    @test parse_options(["--output", "x", "--sample", "50"])["sample-days"] == "20"
    @test isnothing(selected_intervals(parse_options(["--output", "x"])))

    mktempdir() do dir
        path = joinpath(dir, "intervals.csv")
        write(path, "interval\n2026-06-04T04:10:00\n2026-06-04T04:05:00\n")
        @test read_intervals_file(path) == [DateTime(2026, 6, 4, 4, 5), DateTime(2026, 6, 4, 4, 10)]
        @test selected_intervals(parse_options(["--output", "x", "--intervals-file", path])) ==
            read_intervals_file(path)
        for (name, text) in (
                "header" => "time\n2026-06-04T04:05:00\n", "off-grid" => "interval\n2026-06-04T04:07:00\n",
                "duplicate" => "interval\n2026-06-04T04:05:00\n2026-06-04T04:05:00\n", "empty" => "interval\n",
                "garbage" => "interval\nsoon\n",
            )
            bad = joinpath(dir, "$name.csv")
            write(bad, text)
            @test_throws ArgumentError read_intervals_file(bad)
        end
        @test_throws ArgumentError parse_options(["--output", "x", "--intervals-file", joinpath(dir, "missing.csv")])
    end

    for extra in (
            ["--sample", "0"], ["--sample", "x"], ["--sample", "10", "--closed-loop", "true"],
            ["--sample", "10", "--start", "2026-06-04T04:05:00", "--intervals", "2"],
            ["--sample", "10", "--intervals-file", "a.csv"], ["--sample", "10", "--sample-days", "0"],
        )
        @test_throws ArgumentError parse_options(["--output", "x", extra...])
    end
end

@testset "durable status and CSV escaping" begin
    mktempdir() do dir
        @test read_status(dir) == (; trading_day = "", phase = "loading")
        write_status(dir, "model_build"; trading_day = "2026-01-01")
        @test read_status(dir) == (; trading_day = "2026-01-01", phase = "model_build")
        path = joinpath(dir, "escaped.csv")
        write_csv(path, ("name", "value"), [("a,\"b", missing), ("c\nd", 2)])
        @test read(path, String) == "name,value\n\"a,\"\"b\",\n\"c\nd\",2\n"
    end
end

@testset "budget stops only between complete days; failures are retained" begin
    mktempdir() do dir
        elapsed = Ref(0.0)
        days = [Date(2026, 1, 1), Date(2026, 1, 2), Date(2026, 1, 3)]
        completed = Date[]
        outcome = run_schedule(dir, days, 10.0; elapsed = () -> elapsed[]) do day, folder, slot
            push!(completed, day)
            elapsed[] += 7.0
            write(joinpath(folder, "complete.txt"), "done")
            return (; intervals = 288)
        end
        @test completed == days[1:2]
        @test outcome == (; completed = 2, failed = 0, reason = "budget")
        @test isfile(joinpath(dir, "2026-01-02", "complete.txt"))
        @test !isdir(joinpath(dir, "2026-01-03"))
        @test length(readlines(joinpath(dir, "days.csv"))) == 3
    end
    mktempdir() do dir
        days = [Date(2026, 1, 1), Date(2026, 1, 2)]
        outcome = run_schedule(dir, days, 10.0; elapsed = () -> 1.0) do day, folder, slot
            day == first(days) && error("missing cached offers")
            write(joinpath(folder, "complete.txt"), "done")
            return (; intervals = 288)
        end
        @test outcome == (; completed = 1, failed = 1, reason = "exhausted")
        @test occursin("missing cached offers", read(joinpath(dir, "2026-01-01", "error.txt"), String))
        @test isfile(joinpath(dir, "2026-01-02", "complete.txt"))
    end
end

@testset "parallel slots share the schedule and the budget" begin
    mktempdir() do dir
        days = [Date(2026, 1, 1) + Day(i) for i in 0:4]
        served = Tuple{Date, Int}[]
        outcome = run_schedule(dir, days, 10.0; elapsed = () -> 1.0, workers = 2) do day, folder, slot
            push!(served, (day, slot))
            # Yield as a worker wait does, so the other slot takes the next day.
            sleep(0.01)
            day == days[2] && error("missing cached offers")
            return (; intervals = 3)
        end
        @test outcome == (; completed = 4, failed = 1, reason = "exhausted")
        @test sort(first.(served)) == days
        @test Set(last.(served)) == Set(1:2)
        @test length(readlines(joinpath(dir, "days.csv"))) == 5
        @test length(readlines(joinpath(dir, "failures.csv"))) >= 2
    end
    mktempdir() do dir
        elapsed = Ref(0.0)
        days = [Date(2026, 1, 1) + Day(i) for i in 0:5]
        outcome = run_schedule(dir, days, 10.0; elapsed = () -> elapsed[], workers = 2) do day, folder, slot
            sleep(0.01)
            elapsed[] += 6.0
            return (; intervals = 3)
        end
        # Both slots start a day at 0 s; the first to finish, at 6 s, starts a third, and the budget is spent after that.
        @test outcome == (; completed = 3, failed = 0, reason = "budget")
        @test !isdir(joinpath(dir, "2026-01-04"))
    end
end

@testset "worker and report options; concurrent status writes" begin
    options = parse_options(["--output", "run", "--workers", "3", "--report", "false"])
    @test options["workers"] == "3" && options["report"] == "false"
    @test parse_options(["--output", "run"])["workers"] == "1"
    @test_throws ArgumentError parse_options(["--output", "run", "--workers", "0"])
    @test_throws ArgumentError parse_options(["--output", "run", "--workers", "two"])
    @test_throws ArgumentError parse_options(["--output", "run", "--report", "maybe"])
    one_day = parse_options(["--output", "run", "--day", "2025-04-15"])
    @test one_day["first"] == one_day["last"] == "2025-04-15"
    @test collect(batch_steps(one_day, Date(one_day["day"]))) == collect(trading_steps(Date(2025, 4, 15)))
    @test_throws ArgumentError parse_options(["--output", "run", "--day", "15 April"])
    @test_throws ArgumentError parse_options(["--output", "run", "--day", "2025-04-15", "--sample", "10"])
    @test BatchRunSupport.performance_cores() >= 1
    @test BatchRunSupport.low_power_mode() in ("true", "false", "unknown")
    mktempdir() do dir
        @sync for i in 1:20
            @async write_status(dir, "phase_$i"; trading_day = "2026-01-01")
        end
        @test startswith(read_status(dir).phase, "phase_")
        @test readdir(dir) == ["status.toml"]
    end
end

@testset "one persistent worker serves its days and restarts after a crash" begin
    mktempdir() do folder
        # Writes each day's outcome with this process's PID; exits without an outcome on 2026-01-03.
        fake = joinpath(folder, "fake_worker.jl")
        write(
            fake, """
            for line in eachline(stdin)
                day = strip(line)
                isempty(day) && continue
                day == "2026-01-03" && exit(2)
                # Published through a rename, as the real worker does, so the supervisor never reads a partial file.
                tmp = joinpath(ARGS[1], day, "worker_outcome.toml.tmp")
                write(tmp, "pid = \$(Libc.getpid())\\n")
                Base.Filesystem.rename(tmp, joinpath(ARGS[1], day, "worker_outcome.toml"))
            end
            """
        )
        command = `$(Base.julia_cmd()) --startup-file=no $fake $folder`
        worker = Ref{Union{Nothing, Base.Process}}(nothing)
        function serve_day(day)
            day_folder = joinpath(folder, string(day))
            mkpath(day_folder)
            BatchRunSupport.run_day!(
                worker, command, folder, day, day_folder, time_ns(), devnull; poll_seconds = 0.01, notice = false,
            )
            return parse(Int, last(split(read(joinpath(day_folder, "worker_outcome.toml"), String))))
        end
        first_pid = serve_day(Date(2026, 1, 1))
        second_pid = serve_day(Date(2026, 1, 2))
        @test first_pid == second_pid == getpid(worker[])
        @test_throws ProcessFailedException serve_day(Date(2026, 1, 3))
        @test isnothing(worker[])
        restarted_pid = serve_day(Date(2026, 1, 4))
        @test restarted_pid != first_pid
        @test restarted_pid == getpid(worker[])
        # Closing stdin ends the worker's loop, as the supervisor does at the end of a run.
        close(worker[].in)
        wait(worker[])
    end
end

@testset "a supervisor failure reaps its owned child" begin
    mktempdir() do folder
        day_folder = joinpath(folder, "2026-01-01")
        mkpath(day_folder)
        worker = Ref{Union{Nothing, Base.Process}}(nothing)
        owned = Ref(0)
        @test_throws ErrorException BatchRunSupport.run_day!(
            worker, `$(Base.julia_cmd()) --startup-file=no -e 'sleep(30)'`, folder, Date(2026, 1, 1), day_folder,
            time_ns(), devnull; poll_seconds = 0.01, notice = false,
            on_poll = proc -> (owned[] = getpid(proc); error("polling failed")),
        )
        # The supervisor's `finally` stops the worker it still holds, without waiting for it to exit.
        @test owned[] > 0 && !isnothing(worker[]) && process_running(worker[])
        BatchRunSupport._stop_worker!(worker; graceful = false)
        @test isnothing(worker[])
        # `kill -0` probes the process without signalling it; it fails once the child is reaped.
        @test !success(ignorestatus(`kill -0 $(owned[])`))
    end
end

@testset "a worker error fails only its day and the same worker serves the next" begin
    mktempdir() do folder
        # Publishes worker_error.txt for 2026-01-02 and an outcome with this process's PID otherwise.
        fake = joinpath(folder, "fake_error_worker.jl")
        write(
            fake, """
            for line in eachline(stdin)
                day = strip(line)
                isempty(day) && continue
                if day == "2026-01-02"
                    tmp = joinpath(ARGS[1], day, "worker_error.txt.tmp")
                    write(tmp, "boom\\n")
                    Base.Filesystem.rename(tmp, joinpath(ARGS[1], day, "worker_error.txt"))
                else
                    tmp = joinpath(ARGS[1], day, "worker_outcome.toml.tmp")
                    write(tmp, "pid = \$(Libc.getpid())\\n")
                    Base.Filesystem.rename(tmp, joinpath(ARGS[1], day, "worker_outcome.toml"))
                end
            end
            """
        )
        command = `$(Base.julia_cmd()) --startup-file=no $fake $folder`
        worker = Ref{Union{Nothing, Base.Process}}(nothing)
        function serve_day(day)
            day_folder = joinpath(folder, string(day))
            mkpath(day_folder)
            BatchRunSupport.run_day!(
                worker, command, folder, day, day_folder, time_ns(), devnull; poll_seconds = 0.01, notice = false,
            )
            return parse(Int, last(split(read(joinpath(day_folder, "worker_outcome.toml"), String))))
        end
        first_pid = serve_day(Date(2026, 1, 1))
        @test_throws ErrorException serve_day(Date(2026, 1, 2))
        @test read(joinpath(folder, "2026-01-02", "worker_error.txt"), String) == "boom\n"
        @test serve_day(Date(2026, 1, 3)) == first_pid == getpid(worker[])
        BatchRunSupport._stop_worker!(worker; graceful = true)
        @test isnothing(worker[])
    end
end

@testset "_stop_worker! exits an idle worker through stdin" begin
    mktempdir() do folder
        idle = joinpath(folder, "idle_worker.jl")
        write(idle, "for line in eachline(stdin) end\n")
        idle_ref = Ref{Union{Nothing, Base.Process}}(
            open(pipeline(`$(Base.julia_cmd()) --startup-file=no $idle`; stdout = devnull, stderr = devnull), "w"),
        )
        idle_process = idle_ref[]
        BatchRunSupport._stop_worker!(idle_ref; graceful = true)
        # Exit status 0 shows the worker left its loop on stdin EOF rather than being signalled.
        @test success(idle_process)
        @test isnothing(idle_ref[])
    end
end

@testset "source provenance changes with package code" begin
    mktempdir() do root
        mkpath(joinpath(root, "src"))
        write(joinpath(root, "Project.toml"), "name = \"fixture\"\n")
        source = joinpath(root, "src", "fixture.jl")
        write(source, "value() = 1\n")
        first = BatchRunSupport.snapshot_package_sources(root, joinpath(root, "snap1"))
        @test haskey(first, "src/fixture.jl")
        @test haskey(first, "Project.toml")
        write(source, "value() = 2\n")
        snapshot = joinpath(root, "snap2")
        copied = BatchRunSupport.snapshot_package_sources(root, snapshot)
        @test copied != first
        @test read(joinpath(snapshot, "src", "fixture.jl"), String) == "value() = 2\n"
    end
end
