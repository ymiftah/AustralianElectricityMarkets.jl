# Regenerates `AustralianElectricityMarkets/data/precompile_hive`, the mock NEMWEB cache that the precompile workloads of
# AustralianElectricityMarkets and AustralianElectricityMarketsSimulations build their NEMDE run from.
# Run it from the repository root after a change to `AustralianElectricityMarkets/test/fixtures/mock_data.jl` that the workloads need:
#
#     julia --project=AustralianElectricityMarkets/test scripts/precompile_hive.jl
#
# The root test group `precompile_hive` fails while the snapshot differs from the fixture. The script does not
# load AustralianElectricityMarkets, whose precompilation reads the snapshot being replaced.
using Dates
using DataFrames
using DuckDB

include(joinpath(@__DIR__, "..", "AustralianElectricityMarkets", "test", "fixtures", "mock_data.jl"))

function main()
    hive = normpath(joinpath(@__DIR__, "..", "AustralianElectricityMarkets", "data", "precompile_hive"))
    rm(hive; recursive = true, force = true)
    mkpath(hive)
    create_mock_data(hive; complete_inputs = true)
    write_mock_interconnector_results(hive)
    files = [f for (root, _, names) in walkdir(hive) for f in joinpath.(root, names)]
    println("Wrote $(length(files)) files to $hive")
    return
end

main()
