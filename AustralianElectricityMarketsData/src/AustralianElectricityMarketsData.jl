"""
    AustralianElectricityMarketsData

Downloads AEMO's NEMWEB MMSDM archives and populates the Hive-partitioned parquet cache with
[`populate`](@ref) and [`populate_legacy_archive`](@ref).
"""
module AustralianElectricityMarketsData

using HTTP, ZipArchives, Dates, Mmap, JSON3
using DuckDB, DBInterface
using DataFrames
using SHA
using AustralianElectricityMarketsCache
import AustralianElectricityMarketsCache: DataSource, get_filesystem, islocal,
    local_tmp_dir, new_duckdb_connection, cached_months, TABLE_SPECS, ISP_IASR_SCHEMA, ISP_IASR_TABLES
using XML
import XLSX

export populate, populate_legacy_archive, get_table, list_available_tables
export ARCHIVE_MONTH_PARTITION
export HiveConfiguration, AEMDB, aem_connect
export ISPArchive, ISPRelease, ISPReleaseError, ISP_RELEASE_2026, acquire_isp_archives, isp_archives_dir
export isp_cache_path, isp_scenario_schema, isp_cache, populate_isp, build_isp_cache
export populate_iasr, iasr_line_flow_paths
export read_iasr_transfer_capability, read_iasr_loss_equations, read_iasr_flow_paths, read_iasr_reference_nodes
export grid_cache_path, grid_snapshots, populate_grid, build_grid_cache, grid_cache
public conflate_aemo_equipment!, read_aemo_network, download_aemo_network, aemo_network_path, match_aemo_substations,
    aemo_corridors, aemo_holdout, AEMO_NETWORK_MONTH, AEMO_LINE_OVERRIDES_CSV, AEMO_SUBSTATION_ALIASES_CSV,
    apply_line_in_service!, LINE_IN_SERVICE_CSV
public RESISTANCE_SCALE, RESISTANCE_SCALE_MLF_FIT, build_network!, build_load_participation!, MAJOR_INDUSTRIAL_LOADS, REGION_MEAN_DEMAND_MW, RIN_DNSPS

const NEMWEB_URL = "http://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/{year}/MMSDM_{year}_{month:02d}/MMSDM_Historical_Data_SQLLoader/DATA/PUBLIC_DVD_{table}_{year}{month:02d}010000.zip"
const NEMWEB_URL_ALT = "http://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/{year}/MMSDM_{year}_{month:02d}/MMSDM_Historical_Data_SQLLoader/DATA/PUBLIC_ARCHIVE%23{table}%23FILE{part:02d}%23{year}{month:02d}010000.zip"

include("types/errors.jl")
include("nemweb_load/column_types.jl")
include("nemweb_load/parquet.jl")
include("nemweb_load/download.jl")
include("nemweb_load/populate.jl")
include("nemweb_load/legacy.jl")
include("isp2026/xml.jl")
include("isp2026/release.jl")
include("isp2026/download.jl")
include("isp2026/cache.jl")
include("isp2026/traces.jl")
include("isp2026/iasr.jl")
include("isp2026/iasr_cache.jl")
include("grid/geometry.jl")
include("grid/download.jl")
include("grid/osm.jl")
include("grid/ga.jl")
include("grid/parameters.jl")
include("grid/topology.jl")
include("grid/aemo_equipment.jl")
include("grid/in_service.jl")
include("grid/participation.jl")
include("grid/areas.jl")
include("grid/rin.jl")
include("grid/cache.jl")

@doc (@doc AustralianElectricityMarketsCache.HiveConfiguration) HiveConfiguration
@doc (@doc AustralianElectricityMarketsCache.AEMDB) AEMDB
@doc (@doc AustralianElectricityMarketsCache.aem_connect) aem_connect
@doc (@doc AustralianElectricityMarketsCache.get_table) get_table
@doc (@doc AustralianElectricityMarketsCache.list_available_tables) list_available_tables
@doc (@doc AustralianElectricityMarketsCache.ARCHIVE_MONTH_PARTITION) ARCHIVE_MONTH_PARTITION
@doc (@doc AustralianElectricityMarketsCache.isp_cache_path) isp_cache_path
@doc (@doc AustralianElectricityMarketsCache.isp_scenario_schema) isp_scenario_schema
@doc (@doc AustralianElectricityMarketsCache.grid_cache_path) grid_cache_path
@doc (@doc AustralianElectricityMarketsCache.grid_snapshots) grid_snapshots

end
