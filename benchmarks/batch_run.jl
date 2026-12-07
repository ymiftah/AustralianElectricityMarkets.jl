# Overnight batch runner for run dispatch. The supervisor samples trading days and runs them in one
# persistent worker process per supervisor (`--worker-loop <folder>`, days on stdin), which loads the
# market and optimisation packages.
isdefined(@__MODULE__, :BatchRunSupport) || include("batch_run_support.jl")
using .BatchRunSupport
using Dates

function main(args = ARGS)
    if args == ["--help"]
        println(
            """
            Run randomly ordered trading days, or selected intervals, against published NEMDE outcomes.

            julia --project=benchmarks benchmarks/batch_run.jl [options]

              --first DATE          First trading day, inclusive (2026-01-01)
              --last DATE           Last trading day, inclusive (2026-06-30)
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
              --solver-threads N    HiGHS threads (1)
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
    supervise(parse_options(args))
    return
end

if abspath(PROGRAM_FILE) == @__FILE__
    if length(ARGS) == 2 && ARGS[1] == "--worker-loop"
        include("batch_run_worker.jl")
        BatchRunWorker.serve(ARGS[2])
    else
        main()
    end
end
