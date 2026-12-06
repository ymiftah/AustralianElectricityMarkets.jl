using AustralianElectricityMarkets
using AustralianElectricityMarketsSimulations
using DataFrames
using Dates
using DuckDB
import PowerSimulations
using PowerSystems
using Test

const PSI = PowerSimulations

include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "fixtures", "mock_data.jl"))

const AEM_TEST_NEMDE_HIVE_DIR = mktempdir()
create_mock_data(AEM_TEST_NEMDE_HIVE_DIR; complete_inputs = true)
write_mock_interconnector_results(AEM_TEST_NEMDE_HIVE_DIR)

@testset "benchmarks" begin
    include("problem_workflow.jl")
end
