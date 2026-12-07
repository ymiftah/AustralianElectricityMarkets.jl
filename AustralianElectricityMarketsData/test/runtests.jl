using AustralianElectricityMarketsData
using AustralianElectricityMarketsData: ISPArchive, ISPRelease, ISPReleaseError, ISP_RELEASE_2026,
    _read_plexos_xml, _acquire_isp_archives, _isp_archives_dir
using Test

using Dates
using DuckDB
using DataFrames: nrow, DataFrame

@testset "NEMWEB download/cache tests" begin
    include("test-nemweb-load.jl")
end

@testset "ISP 2026 PLEXOS parsing tests" begin
    include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "fixtures", "isp2026_fixture.jl"))
    include("isp2026.jl")
    include("isp2026_cache.jl")
    include("isp2026_traces.jl")
    include("isp2026_iasr.jl")
end

@testset "ISP 2026 release and archive acquisition tests" begin
    include("isp2026_release.jl")
end

@testset "Open-data grid tests" begin
    include("grid_ingest.jl")
    include("grid_topology.jl")
    include("grid_aemo.jl")
end

@testset "Aqua" begin
    include("aqua.jl")
end
