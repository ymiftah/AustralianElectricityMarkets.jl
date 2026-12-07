# Shared helpers of the open-data grid validation scripts. Each layer script includes this file and
# runs in the Simulations test environment:
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/<layer>.jl
module GridValidation

using AustralianElectricityMarkets
using DataFrames
using Dates
using DuckDB

const Cache = AustralianElectricityMarkets.AustralianElectricityMarketsCache
const grid_cache_path = Cache.grid_cache_path
const grid_snapshots = Cache.grid_snapshots

export HIVE, CONFIG, MONTH, IC_REGIONS, grid_snapshots, grid_query, write_report, save_analysis, md_table, pct, haversine_km

"Local NEMWEB and grid cache used by every validation script."
const HIVE = get(ENV, "AEM_HIVE", joinpath(homedir(), ".nemdb_cache"))
const CONFIG = HiveConfiguration(; hive_location = HIVE)

"Month of the NEMWEB sample of layers 2 to 4."
const MONTH = Date(2026, 6, 1)

"Metered direction of each interconnector, the direction of a positive flow and of its factor: from region, to region."
const IC_REGIONS = Dict(
    "V-SA" => ("VIC1", "SA1"), "VIC1-NSW1" => ("VIC1", "NSW1"), "NSW1-QLD1" => ("NSW1", "QLD1"),
    "T-V-MNSP1" => ("TAS1", "VIC1"), "V-S-MNSP1" => ("VIC1", "SA1"), "N-Q-MNSP1" => ("NSW1", "QLD1"),
)

"""
    grid_db(; snapshot = nothing) -> DuckDB.DB

Open the grid cache database read-only.
"""
function grid_db(; snapshot = nothing)
    return DuckDB.DB(grid_cache_path(CONFIG; snapshot); readonly = true)
end

"Run `sql` on the grid cache and return a `DataFrame`."
function grid_query(sql::AbstractString; snapshot = nothing)::DataFrame
    db = grid_db(; snapshot)
    try
        return DataFrame(DuckDB.execute(db, sql))
    finally
        DuckDB.close(db)
    end
end

"Directory of downloaded reference data and intermediate results, `<hive>/GRID/validation`."
function validation_dir(parts...)
    dir = joinpath(HIVE, "GRID", "validation", parts...)
    mkpath(dir)
    return dir
end

"Path of a layer's markdown report under `docs/analysis/grid-validation/`."
report_path(name) = joinpath(@__DIR__, "..", "..", "docs", "analysis", "grid-validation", name)

"Write `lines` to the report `name`, creating the folder."
function write_report(name::AbstractString, lines::Vector{String})
    path = report_path(name)
    mkpath(dirname(path))
    write(path, join(lines, "\n") * "\n")
    println("wrote ", normpath(path))
    return path
end

"""
    save_analysis(name, df) -> String

Write `df` to `<hive>/GRID/validation/analysis/<name>.csv`, the input of the grid validation report.
"""
function save_analysis(name::AbstractString, df::DataFrame)
    path = joinpath(validation_dir("analysis"), name * ".csv")
    db = DuckDB.DB()
    try
        DuckDB.register_data_frame(db, df, "t")
        DuckDB.execute(db, "COPY t TO '$(replace(path, "'" => "''"))' (HEADER, DELIMITER ',')")
    finally
        DuckDB.close(db)
    end
    return path
end

"Render a `DataFrame` as a markdown table, formatting floats with `digits`."
function md_table(df::DataFrame; digits = 2)::Vector{String}
    fmt(x) = x isa AbstractFloat ? (isfinite(x) ? string(round(x; digits)) : string(x)) : string(coalesce(x, ""))
    out = ["| " * join(names(df), " | ") * " |", "| " * join(fill("---", ncol(df)), " | ") * " |"]
    for r in eachrow(df)
        push!(out, "| " * join(fmt.(collect(r)), " | ") * " |")
    end
    return out
end

pct(a, b) = b == 0 ? NaN : 100 * a / b

const haversine_km = AustralianElectricityMarkets._haversine_km

end
