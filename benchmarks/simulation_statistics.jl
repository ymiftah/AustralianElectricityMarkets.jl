# Summarises saved NEM run batch runs: NEMDE errors, error distributions by category, timings and
# provenance. From the repository root:
#
#     julia --project=benchmarks benchmarks/simulation_statistics.jl \
#         RUN [RUN...] [--output FOLDER] [--cache-windows N] [--hive FOLDER]
module SimulationStatistics

    using Dates
    using DuckDB
    using Printf
    using TOML

    export analyze, save_report, read_csv, distribution, error_distribution

    const REGIONS = ("NSW1", "QLD1", "SA1", "TAS1", "VIC1")
    const SERVICES = Tuple(side * speed for side in ("LOWER", "RAISE") for speed in ("1SEC", "6SEC", "60SEC", "5MIN", "REG"))
    # metric => (comparison table, field, entity columns, unit), in report order.
    const METRICS = [
        "dispatch_mw" => ("dispatch", "TOTALCLEARED", ("DUID",), "MW"),
        "energy_price" => ("prices", "ROP", ("REGIONID",), "\$/MWh"),
        "fcas_price" => ("fcas_prices", "ROP", ("REGIONID", "BIDTYPE"), "\$/MWh"),
        "interconnector_flow_mw" => ("interconnectors", "MWFLOW", ("INTERCONNECTORID",), "MW"),
        "interconnector_losses_mw" => ("interconnectors", "MWLOSSES", ("INTERCONNECTORID",), "MW"),
    ]
    # (Small constant tables are lookups rather than `Dict`s: each Dict type costs compile time in a fresh process.)
    metric_spec(metric) = last(METRICS[findfirst(p -> first(p) == metric, METRICS)])
    const PERCENTILES = (5, 25, 50, 75, 90, 95, 99)
    # Absolute-error tolerances of the headline match rates, in each metric's unit.
    const MATCH_TOLERANCES = (0.001, 0.01, 1.0)
    # Published ROP above \$300/MWh, from \$0 to \$300/MWh, below \$0/MWh.
    const PRICE_BANDS = ("above_300", "0_to_300", "below_0")
    # Mirrors MARKET_PRICE_CAP_BY_FINANCIAL_YEAR in AustralianElectricityMarkets/src/system/penalties.jl, keyed by financial-year start.
    const MARKET_PRICE_CAP_BY_FINANCIAL_YEAR = [
        Date(2021, 7, 1) => 15_100.0, Date(2022, 7, 1) => 15_500.0, Date(2023, 7, 1) => 16_600.0,
        Date(2024, 7, 1) => 17_500.0, Date(2025, 7, 1) => 20_300.0, Date(2026, 7, 1) => 23_200.0,
    ]
    const MARKET_FLOOR_PRICE = -1000.0
    const VIOLATION_FAMILY = "generic_constraint"
    const NOTES = [
        "Errors are solved minus published; unqualified error percentiles are absolute errors.",
        "Energy prices compare ROP with ROP, not RRP. Market timestamps use fixed AEST UTC+10.",
        "Energy price tail: interval prices are unweighted regional means, not demand-weighted, because regional demand is not in the comparison files.",
        "Percentiles use linear interpolation between adjacent ordered observations.",
        "Accuracy summaries use completed days only. Partial and failed timing prefixes remain visible.",
        "Duplicate comparison keys are excluded entirely; missing values are never filled with zero.",
        "Pooled errors use the first completed attempt per day and compatible recorded provenance; exclusions are listed.",
        "Over-constrained intervals (generic-constraint violation with a price at or above MPC, at or below the floor) are flagged; the excluding pool drops all their rows.",
        "Dispatch/interconnector expected entity inventories are inferred from exports; absent entities cannot be certified complete.",
        "OPTIMAL is not an independent feasibility audit. Full numerical-audit coverage is not established by this report.",
        "Solve-wrapper time contains MIP, pricing and auxiliary work. Nested timings must not be added to parents.",
        "Compilation/GC are included in measured wall time and cover instrumented calls only. Allocations are traffic, not retained RAM.",
        "Cold/refill cohorts infer the configured cache-window pattern; they are not a measured IO attribution.",
        "Summed worker times across parallel runs are not elapsed host wall time.",
    ]
    # Schema 1 wrote solve_impl and result_write rows. Schema 2 writes one solve_and_write row per step,
    # whose span also covers the result write, the native state update and the warm start.
    const SOLVER_PHASES = ("solve_impl", "solve_and_write")
    const WRITE_PHASES = ("result_write", "solve_and_write")

    include("statistics/io.jl")
    include("statistics/accuracy.jl")
    include("statistics/timing.jl")
    include("statistics/report.jl")

end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(SimulationStatistics.main(ARGS))
end
