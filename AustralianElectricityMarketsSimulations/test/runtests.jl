using AustralianElectricityMarketsSimulations
using AustralianElectricityMarkets
using DataFrames
using Dates
using DuckDB
using PowerSystems
using Test

# The tests also exercise the public, unexported names of AEM and AEMSim.
for name in names(AustralianElectricityMarkets)
    Base.isexported(AustralianElectricityMarkets, name) || @eval using AustralianElectricityMarkets: $name
end
for name in names(AustralianElectricityMarketsSimulations)
    Base.isexported(AustralianElectricityMarketsSimulations, name) || @eval using AustralianElectricityMarketsSimulations: $name
end

const AEMS = AustralianElectricityMarketsSimulations

include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "fixtures", "mock_data.jl"))
include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "integration", "pscb_fixture.jl"))
include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "integration", "pscb_nemweb_data.jl"))
include(joinpath(@__DIR__, "..", "..", "AustralianElectricityMarkets", "test", "fixtures", "input_builders.jl"))
include(joinpath(@__DIR__, "template_helpers.jl"))
include(joinpath(@__DIR__, "toy_fixture.jl"))
include(joinpath(@__DIR__, "stock_helpers.jl"))

# Test groups, in run order: name => (testset title, file). Pass group names as arguments to run
# only those, e.g. `julia --project=test test/runtests.jl fcas_market pipeline`.
const TEST_GROUPS = [
    "aqua" => ("Aqua", "aqua.jl"),
    "time_basis" => ("Time basis", "time_basis.jl"),
    "state" => ("AEMSim state types", "state.jl"),
    "psi_compat" => ("PSI compat", "psi_compat.jl"),
    "nem_constraints" => ("NEM constraints", "nem_constraints.jl"),
    "nem_dispatch" => ("NEM dispatch formulation", "nem_dispatch.jl"),
    "nem_dispatch_toy" => ("NEM dispatch on a toy PSCB system", "nem_dispatch_toy.jl"),
    "effective_offers" => ("Effective offers", "effective_offers.jl"),
    "fcas_market" => ("FCAS market", "fcas_market.jl"),
    "interconnector_losses" => ("Interconnector losses", "interconnector_losses.jl"),
    "interconnector_lossless" => ("Lossless interconnector", "interconnector_lossless.jl"),
    "loss_breakpoints" => ("Loss breakpoint thinning", "loss_breakpoints.jl"),
    "problem_validation" => ("Run validation regressions", "problem_validation.jl"),
    "templates" => ("Template presets", "templates.jl"),
    "nemde_inputs" => ("Required NEMDE inputs", "nemde_inputs.jl"),
    "storage_availability" => ("Elastic storage availability", "storage_availability.jl"),
    "energy_offer_violations" => ("Elastic energy offer totals", "energy_offer_violations.jl"),
    "energy_limits" => ("Elastic energy limits", "energy_limits.jl"),
    "recurrent_objective_cache" => ("Recurrent objective forecast cache", "recurrent_objective_cache.jl"),
    "stock_simulation" => ("Stock simulation run", "stock_simulation.jl"),
    "fast_start" => ("Two-run fast-start dispatch", "fast_start.jl"),
    "ocd_rerun" => ("Over-constrained dispatch re-run", "ocd_rerun.jl"),
    "solved_prices" => ("Regional reference prices of a run", "solved_prices.jl"),
    "fcas_availability" => ("FCAS actual availability of a run", "fcas_availability.jl"),
    "problem_workflow" => ("Run workflow on the mock cache", "problem_workflow.jl"),
]

const SELECTED_GROUPS = let known = first.(TEST_GROUPS)
    unknown = setdiff(ARGS, known)
    isempty(unknown) || error("Unknown test group(s) $(unknown); choose from $(known).")
    isempty(ARGS) ? known : ARGS
end

# Populate only the mock hives that `SELECTED_GROUPS` actually read.
const AEM_TEST_HIVE_DIR = mktempdir()
if any(in(("nem_dispatch", "effective_offers", "nemde_inputs", "energy_limits")), SELECTED_GROUPS)
    create_mock_data(AEM_TEST_HIVE_DIR)
    write_mock_interconnector_results(AEM_TEST_HIVE_DIR)
end
const AEM_TEST_NEMDE_HIVE_DIR = mktempdir()
if any(in(("effective_offers", "nemde_inputs", "problem_workflow")), SELECTED_GROUPS)
    create_mock_data(AEM_TEST_NEMDE_HIVE_DIR; complete_inputs = true)
    write_mock_interconnector_results(AEM_TEST_NEMDE_HIVE_DIR)
end

@testset "AustralianElectricityMarketsSimulations" begin
    for (name, (title, file)) in TEST_GROUPS
        name in SELECTED_GROUPS || continue
        @testset "$title" begin
            include(file)
        end
    end
end
