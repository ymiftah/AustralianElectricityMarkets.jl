"""
    AustralianElectricityMarketsData

Downloads AEMO's NEMWEB MMSDM archives and populates the Hive-partitioned parquet cache with
[`populate`](@ref) and [`populate_legacy_archive`](@ref).

Downloaded market data is copyright Australian Energy Market Operator Limited (AEMO) and subject to
AEMO's Copyright Permissions and Privacy and Legal Notices. This project is not affiliated with or
endorsed by AEMO.
"""
module AustralianElectricityMarketsData

import AustralianElectricityMarketsCache
import AustralianElectricityMarketsCache: DataSource, get_filesystem, islocal,
    local_tmp_dir, new_duckdb_connection, cached_months, sql_quote
import DBInterface
import Dates
import HTTP
import Mmap

using AustralianElectricityMarketsCache: ARCHIVE_MONTH_PARTITION, HiveConfiguration, AEMDB,
    aem_connect, get_table, list_available_tables
using Dates: Date, DateTime, Month
using ZipArchives: ZipReader, zip_names, zip_openentry, zip_readentry

export populate, populate_legacy_archive, get_table, list_available_tables
export ARCHIVE_MONTH_PARTITION
export HiveConfiguration, AEMDB, aem_connect

public MissingDataError, TransientDownloadError, DownloadError, CONSTRAINT_DEFINITION_TABLES

const NEMWEB_URL = "https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/{year}/MMSDM_{year}_{month:02d}/MMSDM_Historical_Data_SQLLoader/DATA/PUBLIC_DVD_{table}_{year}{month:02d}010000.zip"
const NEMWEB_URL_ALT = "https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/{year}/MMSDM_{year}_{month:02d}/MMSDM_Historical_Data_SQLLoader/DATA/PUBLIC_ARCHIVE%23{table}%23FILE{part:02d}%23{year}{month:02d}010000.zip"

include("types/errors.jl")
include("nemweb_load/column_types.jl")
include("nemweb_load/parquet.jl")
include("nemweb_load/download.jl")
include("nemweb_load/populate.jl")
include("nemweb_load/legacy.jl")

@doc (@doc AustralianElectricityMarketsCache.HiveConfiguration) HiveConfiguration
@doc (@doc AustralianElectricityMarketsCache.AEMDB) AEMDB
@doc (@doc AustralianElectricityMarketsCache.aem_connect) aem_connect
@doc (@doc AustralianElectricityMarketsCache.get_table) get_table
@doc (@doc AustralianElectricityMarketsCache.list_available_tables) list_available_tables
@doc (@doc AustralianElectricityMarketsCache.ARCHIVE_MONTH_PARTITION) ARCHIVE_MONTH_PARTITION

end
