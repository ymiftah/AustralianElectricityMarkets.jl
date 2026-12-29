"""
    AustralianElectricityMarketsCache

Configuration, DuckDB connections and metadata of the Hive-partitioned NEMWEB parquet cache:
[`HiveConfiguration`](@ref), [`aem_connect`](@ref), the supported tables and the cached archive months.
"""
module AustralianElectricityMarketsCache

import DBInterface
import DuckDB

using Dates: Dates, Date

export HiveConfiguration, AEMDB, aem_connect
export get_table, list_available_tables, ARCHIVE_MONTH_PARTITION
# Shared with AustralianElectricityMarketsData and AustralianElectricityMarkets.
public DataSource, get_filesystem, islocal, parse_hive_root, local_tmp_dir,
    new_duckdb_connection, cached_months, cached_date_range, TABLE_SPECS, sql_quote

"The Hive partition column of every cached table: the first day of the NEMWEB archive month."
const ARCHIVE_MONTH_PARTITION = "archive_month"

include("types/hive_configuration.jl")
include("types/database.jl")
include("paths.jl")
include("types/data_source.jl")
include("connection.jl")
include("partitions.jl")
include("tables.jl")
include("display.jl")

end
