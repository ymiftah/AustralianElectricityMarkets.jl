# Fails when a benchmark run matches AEMO's published outcome less often than the recorded floors.
# Usage: julia --project=benchmarks benchmarks/nempy/check_thresholds.jl [<run>/analysis]
# The analysis folder is the one `benchmarks/nempy/nempy_benchmark.jl` writes; it defaults to the LDC 2025 run.

using CSV, DataFrames

# Floors set just below the 1000-interval LDC 2025 run: (file, metric, tolerance, floor).
const FLOORS = [
    ("price_errors.csv", "energy ROP within 0.001 \$/MWh", 1.0e-3, 0.985),
    ("dispatch_errors.csv", "dispatch target within 0.01 MW", 1.0e-2, 0.999),
    ("dispatch_errors.csv", "dispatch target within 1 MW", 1.0, 0.9995),
    ("fcas_errors.csv", "FCAS price within 0.001 \$/MWh", 1.0e-3, 0.98),
    ("interconnector_errors.csv", "interconnector flow within 0.01 MW", 1.0e-2, 0.97),
]

# The solved-minus-published gaps of a benchmark table, finite pairs only.
function gaps(table::DataFrame, file::AbstractString)
    solved, published = if file == "price_errors.csv"
        table.ROP_solved, table.ROP_published
    elseif file == "dispatch_errors.csv"
        table.TOTALCLEARED_solved, table.TOTALCLEARED_published
    elseif file == "fcas_errors.csv"
        table.ROP_solved, table.ROP_published
    else
        table.MWFLOW_solved, table.MWFLOW_published
    end
    values = [s - p for (s, p) in zip(solved, published) if !ismissing(s) && !ismissing(p)]
    return filter(isfinite, values)
end

function main(analysis::AbstractString)
    failed = false
    for (file, metric, tolerance, floor) in FLOORS
        values = gaps(CSV.read(joinpath(analysis, file), DataFrame), file)
        share = count(g -> abs(g) <= tolerance, values) / length(values)
        ok = share >= floor
        failed |= !ok
        println(rpad(ok ? "ok" : "FAIL", 6), rpad(metric, 40), round(100share; digits = 3), "% (floor ", 100floor, "%, n = ", length(values), ")")
    end
    failed && error("benchmark accuracy fell below a floor")
    return
end

main(isempty(ARGS) ? joinpath(homedir(), "aem_validation", "ldc-2025", "analysis") : only(ARGS))
