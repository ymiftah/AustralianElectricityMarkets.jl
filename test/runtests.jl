using AustralianElectricityMarkets
using Test

using Dates
using DuckDB
using Chain
using DataFrames: nrow, DataFrame
using PowerSystems

# The tests also exercise the public, unexported names of AustralianElectricityMarkets.
for name in names(AustralianElectricityMarkets)
    Base.isexported(AustralianElectricityMarkets, name) || @eval using AustralianElectricityMarkets: $name
end

include("fixtures/mock_data.jl")
include("fixtures/input_builders.jl")
include("fixtures/grid_fixture.jl")
include("integration/pscb_fixture.jl")
include("integration/pscb_nemweb_data.jl")

# The complete NEMDE mock hive and its NEMDE systems, built on first use and shared read-only:
# a test that edits a system works on a `deepcopy`, and one that damages the hive on a `damaged_cache`.
const _NEMDE_FIXTURES = Dict{Any, Any}()
function nemde_test_hive()
    return get!(_NEMDE_FIXTURES, :hive) do
        hive = mktempdir()
        create_mock_data(hive; complete_inputs = true)
        write_mock_interconnector_results(hive)
        return hive
    end
end
nemde_test_db() = aem_connect(HiveConfiguration(hive_location = nemde_test_hive()))
function nemde_test_system(date_range = DateTime(2025, 1, 1, 0, 5):Minute(5):DateTime(2025, 1, 1, 0, 25))
    return get!(() -> nem_system(nemde_test_db(), NEMDEConfiguration(); date_range), _NEMDE_FIXTURES, date_range)
end

# The mock hive with metered Basslink (IC2) flows at 11:55 and 12:00, which the MNSP offers read as starting flows.
function mnsp_test_hive()
    return get!(_NEMDE_FIXTURES, :mnsp_hive) do
        hive = joinpath(mktempdir(), "hive")
        cp(AEM_TEST_HIVE_DIR, hive)
        rows = DataFrame(
            SETTLEMENTDATE = repeat([DateTime(2025, 1, 1, 11, 55), DateTime(2025, 1, 1, 12)], 2),
            INTERCONNECTORID = fill("IC2", 4), METEREDMWFLOW = [125.0, -75.0, -125.0, 75.0],
            INTERVENTION = [0, 0, 1, 1], MWFLOW = fill(999.0, 4), EXPORTLIMIT = fill(500.0, 4), IMPORTLIMIT = fill(-500.0, 4),
        )
        db = DuckDB.DB()
        DuckDB.register_data_frame(db, rows, "mnsp_flow")
        file = joinpath(hive, "DISPATCHINTERCONNECTORRES", "archive_month=2025-01", "mnsp.parquet")
        mkpath(dirname(file))
        DuckDB.execute(db, "COPY mnsp_flow TO '$file' (FORMAT PARQUET)")
        DuckDB.close(db)
        return hive
    end
end

# Test groups, in run order: name => (testset title, files). Pass group names as test arguments
# to run only those, e.g. `Pkg.test(; test_args = ["fcas", "timeseries_setters"])`.
const TEST_GROUPS = [
    "package_boundaries" => ("Package boundaries", ["package_boundaries.jl"]),
    "raw_readers" => ("Raw reader tests", ["readers/raw.jl", "readers/intervals.jl"]),
    "intervention" => ("Intervention run selection", ["readers/intervention.jl"]),
    "isp" => ("ISP reader tests", ["readers/isp.jl"]),
    "reader_aggregation" => ("Reader aggregation and historical regions", ["readers/aggregation.jl"]),
    "network_models" => (
        "Network models",
        ["network_models/common.jl"],
    ),
    "grid_nodal" => ("Nodal network configuration", ["network_models/nodal.jl"]),
    "grid_isp" => ("ISP sub-regional network configuration", ["network_models/isp_subregional.jl"]),
    "nemde_network" => ("NEMDE network configuration", ["network_models/nemde_network_configuration.jl"]),
    "hdf5_storage" => ("HDF5 storage resource lifetime", ["hdf5_storage.jl"]),
    "timeseries_setters" => ("Time series setter tests", ["timeseries_setters.jl"]),
    "market_bids" => ("Market bids", ["market_bids.jl"]),
    "interval_inputs" => ("Per-interval inputs", ["interval_inputs.jl"]),
    "mnsp" => ("MNSP offers", ["mnsp_offers.jl"]),
    "fcas" => ("FCAS types", ["fcas/fcas.jl"]),
    "fcas_scaling" => ("FCAS trapezium scaling", ["fcas/scaling.jl"]),
    "constraints" => ("Constraint types", ["constraints/constraints.jl"]),
    "interconnector_losses" => ("Interconnector losses", ["interconnector_losses.jl"]),
    "pscb_constraints" => ("PSCB constraints and FCAS", ["integration/pscb_constraints.jl"]),
    "fcas_service" => ("PSCB FCASService", ["fcas/fcas_service.jl"]),
    "system_build_coverage" => ("System build coverage and JSON round-trip", ["integration/system_build_coverage.jl"]),
    "nem_offer_cost" => ("NEMOfferCost", ["types/nem_offer_cost.jl"]),
    "unit_data" => ("NEM unit data structs", ["types/unit_data.jl"]),
    "network_data" => ("NEM network data structs", ["types/network_data.jl"]),
    "nemde_inputs_stage" => ("NEMDE inputs stage", ["nemde_inputs/stage.jl"]),
    "nemde_inputs_energy" => ("NEMDE inputs energy offers", ["nemde_inputs/energy.jl"]),
    "nemde_inputs_mnsp" => ("NEMDE inputs MNSP fixed loads", ["nemde_inputs/mnsp.jl"]),
    "nemde_inputs_ramps" => ("NEMDE inputs ramp rates", ["nemde_inputs/ramps.jl"]),
    "nemde_inputs_state" => ("NEMDE inputs observed state", ["nemde_inputs/state.jl"]),
    "nemde_inputs_fcas_kernels" => ("NEMDE inputs FCAS kernels", ["nemde_inputs/fcas_kernels.jl"]),
    "nemde_inputs_fcas" => ("NEMDE inputs FCAS effective offers", ["nemde_inputs/fcas.jl", "nemde_inputs/fcas_inputs.jl"]),
    "nemde_inputs_tie_break" => ("NEMDE inputs tie-break scales", ["nemde_inputs/tie_break.jl"]),
    "nemde_inputs_prices" => ("NEMDE inputs energy band prices", ["nemde_inputs/prices.jl"]),
    "nemde_inputs_loss_demand" => ("NEMDE inputs loss demand coefficients", ["nemde_inputs/loss_demand.jl"]),
    "nemde_inputs_constraints" => ("NEMDE inputs constraint availability", ["nemde_inputs/constraints.jl"]),
    "nemde_inputs_units" => ("NEMDE inputs run-unit series and accessors", ["nemde_inputs/nemde_units.jl"]),
    "nemde_inputs_range" => ("NEMDE inputs forecasts and date-range rules", ["nemde_inputs/range.jl"]),
    "nemde_inputs_closed_loop" => ("NEMDE inputs of a closed-loop interval", ["nemde_inputs/closed_loop.jl"]),
    "fast_start" => ("Fast-start state and two-run kernel", ["fast_start.jl"]),
    "precompile_hive" => ("Shipped precompile hive", ["precompile_hive.jl"]),
    "aqua" => ("Aqua", ["aqua.jl"]),
]

const SELECTED_GROUPS = let known = first.(TEST_GROUPS)
    unknown = setdiff(ARGS, known)
    isempty(unknown) || error("Unknown test group(s) $(unknown); choose from $(known).")
    isempty(ARGS) ? known : ARGS
end

# Populate only the mock hives that `SELECTED_GROUPS` actually read.
const _HIVE_FREE_GROUPS = Set(
    [
        "package_boundaries", "fcas_scaling", "nem_offer_cost", "unit_data", "network_data",
        "nemde_inputs_fcas_kernels", "fast_start", "aqua",
    ]
)
const _PSCB_HIVE_GROUPS = Set(["pscb_constraints", "fcas_service", "system_build_coverage"])
const AEM_TEST_HIVE_DIR = mktempdir()
any(!in(_HIVE_FREE_GROUPS), SELECTED_GROUPS) && create_mock_data(AEM_TEST_HIVE_DIR)
const AEM_TEST_PSCB_HIVE_DIR = mktempdir()
any(in(_PSCB_HIVE_GROUPS), SELECTED_GROUPS) && create_pscb_nemweb_data(AEM_TEST_PSCB_HIVE_DIR)

for (name, (title, files)) in TEST_GROUPS
    name in SELECTED_GROUPS || continue
    @testset "$title" begin
        foreach(include, files)
    end
end
