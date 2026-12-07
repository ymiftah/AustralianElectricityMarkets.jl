"""
    AustralianElectricityMarketsCache

Configuration, DuckDB connections and metadata of the Hive-partitioned NEMWEB parquet cache:
[`HiveConfiguration`](@ref), [`aem_connect`](@ref), the supported tables and the cached archive months.
"""
module AustralianElectricityMarketsCache

using Dates
using DuckDB
using DBInterface

export HiveConfiguration, AEMDB, aem_connect
export get_table, list_available_tables, ARCHIVE_MONTH_PARTITION
export isp_cache_path, isp_scenario_schema
export grid_cache_path, grid_snapshots
# Shared with AustralianElectricityMarketsData and AustralianElectricityMarkets.
public DataSource, get_filesystem, islocal, parse_hive_root, local_tmp_dir, new_duckdb_connection, cached_months,
    TABLE_SPECS, GRID_TABLES, grid_root, ISP_IASR_SCHEMA, ISP_IASR_TABLES

"The Hive partition column of every cached table: the first day of the NEMWEB archive month."
const ARCHIVE_MONTH_PARTITION = "archive_month"

include("types/hive_configuration.jl")
include("types/database.jl")
include("paths.jl")
include("isp_cache.jl")
include("grid_cache.jl")
include("types/data_source.jl")
include("connection.jl")
include("partitions.jl")
include("tables.jl")
include("display.jl")

end
