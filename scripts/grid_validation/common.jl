# Shared helpers of the open-data grid validation scripts. Each layer script includes this file and
# runs in the Simulations test environment:
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/<layer>.jl
module GridValidation

using AustralianElectricityMarkets
using DataFrames
using Dates
using DuckDB
using Printf

const Cache = AustralianElectricityMarkets.AustralianElectricityMarketsCache
const grid_cache_path = Cache.grid_cache_path
const grid_snapshots = Cache.grid_snapshots

export HIVE, CONFIG, grid_snapshots, grid_db, grid_query, validation_dir, mmsdm_table, report_path, write_report, save_analysis,
    md_table, pct, haversine_km, name_tokens, name_similarity, REGION_OF_STATE

"Local NEMWEB and grid cache used by every validation script."
const HIVE = get(ENV, "AEM_HIVE", joinpath(homedir(), ".nemdb_cache"))
const CONFIG = HiveConfiguration(; hive_location = HIVE)

const REGION_OF_STATE = Dict("QLD" => "QLD1", "NSW" => "NSW1", "ACT" => "NSW1", "VIC" => "VIC1", "SA" => "SA1", "TAS" => "TAS1")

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

"""
    mmsdm_table(table, month::Date) -> DataFrame

Download (once) the MMSDM archive CSV of `table` for `month` from NEMWEB and read it. Tables outside
the parquet cache's `TABLE_SPECS`, such as the `NETWORK_*` package, are read this way.
"""
function mmsdm_table(table::AbstractString, month::Date)::DataFrame
    raw = validation_dir("raw")
    stamp = Dates.format(month, dateformat"yyyymm")
    csv = joinpath(raw, "$(table)_$(stamp).csv")
    if !isfile(csv)
        url = "https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/$(year(month))/MMSDM_$(year(month))_" *
            Dates.format(month, dateformat"mm") * "/MMSDM_Historical_Data_SQLLoader/DATA/PUBLIC_ARCHIVE%23$(table)%23FILE01%23$(stamp)010000.zip"
        zip = joinpath(raw, "$(table)_$(stamp).zip")
        run(`curl -sSfL -o $zip $url`)
        unpacked = mktempdir(raw)
        run(`unzip -q -o $zip -d $unpacked`)
        source = only(filter(f -> occursin(r"\.csv$"i, f), readdir(unpacked; join = true)))
        mv(source, csv; force = true)
        rm(zip)
        rm(unpacked; recursive = true)
    end
    return _read_mms_csv(csv)
end

# MMS CSVs carry C/I/D record markers: `I` is the header and `D` rows are data.
function _read_mms_csv(path::AbstractString)::DataFrame
    db = DuckDB.DB()
    try
        df = DataFrame(
            DuckDB.execute(
                db,
                "SELECT * FROM read_csv('$path', delim = ',', quote = '\"', header = true, skip = 1, " *
                    "all_varchar = true, null_padding = true, strict_mode = false)",
            ),
        )
        return df[coalesce.(df[!, 1], "") .== "D", 5:end]
    finally
        DuckDB.close(db)
    end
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

function haversine_km(lon1, lat1, lon2, lat2)
    φ1, φ2 = deg2rad(lat1), deg2rad(lat2)
    a = sin((φ2 - φ1) / 2)^2 + cos(φ1) * cos(φ2) * sin(deg2rad(lon2 - lon1) / 2)^2
    return 2 * 6371.0088 * asin(min(1.0, sqrt(a)))
end

const _STOP_WORDS = Set(["substation", "sub", "station", "terminal", "switching", "switchyard", "zone", "ts", "zs", "kv", "the", "power", "transmission"])

"Lower-case alphabetic tokens of a substation name without generic words."
function name_tokens(name)::Vector{String}
    ismissing(name) && return String[]
    words = split(lowercase(replace(String(name), r"[^A-Za-z ]" => " ")))
    return [String(w) for w in words if length(w) > 1 && !(w in _STOP_WORDS)]
end

"Jaccard similarity of the token sets of two names, in [0, 1]."
function name_similarity(a, b)::Float64
    ta, tb = Set(name_tokens(a)), Set(name_tokens(b))
    (isempty(ta) || isempty(tb)) && return 0.0
    return length(intersect(ta, tb)) / length(union(ta, tb))
end

end
