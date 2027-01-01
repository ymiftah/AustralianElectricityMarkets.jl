# Overnight batch runner for NEMDE dispatch. The supervisor samples trading days and runs them in one
# persistent worker process per supervisor (`--worker-loop <folder>`, days on stdin), which loads the
# market and optimisation packages.
isdefined(@__MODULE__, :BatchRunSupport) || include("batch_run_support.jl")
using .BatchRunSupport
using Dates

function main(args = ARGS)
    if "--help" in args || "-h" in args
        println(
            """
            Run randomly ordered trading days, or selected intervals, against published NEMDE outcomes.

            julia --project=benchmarks benchmarks/runner/batch_run.jl [options]

              --first DATE          First trading day, inclusive (2026-01-01)
              --last DATE           Last trading day, inclusive (2026-06-30)
              --day DATE            Run this one whole trading day: 288 intervals from 04:05, one model build,
                                    parameters updated in place between intervals
              --start DATETIME      First interval-ending time of a single range (off: whole days)
              --intervals N         Number of 5-minute intervals in that range (with --start)
              --sample-days N       Trading days that --sample draws its intervals from (20)
              --intervals-file PATH CSV of interval-ending times (header `interval`) to run instead of whole days
              --sample N            Run N intervals drawn across the demand and price load duration curves of
                                    --sample-days whole trading days of --first..--last (seed --seed)
              --hours NUMBER        Stop starting days after this wall time (10); finish the current day
              --seed INTEGER        Reproducible shuffle seed (20261026); no repeated days
              --output FOLDER       New run folder (required; must not exist)
              --hive FOLDER         Existing local market cache (~/.nemdb_cache)
              --workers N           Worker processes running trading days in parallel (1). Keep 1 to measure
                                    run times; more than the performance cores inflates them
              --report B            Write the statistics report to <output>/simulation_statistics at the end (true)
              --solver-threads N    HiGHS threads per worker (1)
              --cache-size-mib N    PSI results write cache in MiB (64)
              --time-series-in-memory B  hold time series in memory (true)
              --closed-loop B       start each interval from the previous solve, not AEMO's state (false);
                                    not allowed with --sample or --intervals-file
              --fast-start B        run NEMDE's two fast-start runs when the system has a fast-start unit (true);
                                    false solves the single model, without inflexibility profiles

            HiGHS mip_rel_gap=1e-9, mip_abs_gap=1e-10.
            See benchmarks/BATCH_RUN.md for outputs and overnight launch commands.
            """
        )
        return
    end
    options = parse_options(args)
    supervise(options)
    if parse(Bool, options["report"])
        isdefined(@__MODULE__, :SimulationStatistics) || include(joinpath(@__DIR__, "..", "statistics", "simulation_statistics.jl"))
        # The module is defined after this function was compiled, so it is reached through the latest world.
        statistics = Base.invokelatest(getglobal, @__MODULE__, :SimulationStatistics)
        report = Base.invokelatest(getglobal, statistics, :main)
        Base.invokelatest(report, [options["output"], "--hive", options["hive"]])
    end
    return
end

if abspath(PROGRAM_FILE) == @__FILE__
    if length(ARGS) == 2 && ARGS[1] == "--worker-loop"
        package_load_s = @elapsed include("batch_run_worker.jl")
        BatchRunWorker.serve(ARGS[2]; package_load_s)
    else
        main()
    end
end
