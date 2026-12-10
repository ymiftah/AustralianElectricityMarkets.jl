using HiGHS
using PowerSimulations
import PowerSimulations as PSI
import PowerSystems as PSY

const AEMS = AustralianElectricityMarketsSimulations
# Reached through PSI so the test environment needs no extra dependency.
const JuMP = PSI.JuMP
const IS = AEMS.IS
const TimeSeries = PSY.TimeSeries

const NEM_DISPATCH_RESOLUTION = Minute(5)
const NEM_DISPATCH_START = DateTime(2025, 1, 1, 0, 0)
const NEM_DISPATCH_HORIZON = Hour(1)

# Bids and dispatch limits are all `SingleTimeSeries`; the transform below turns them into the
# forecast windows the model reads.
function nem_dispatch_system(;
        mutate! = identity, data_span = NEM_DISPATCH_HORIZON,
        db = aem_connect(HiveConfiguration(hive_location = AEM_TEST_HIVE_DIR, filesystem = "file")),
    )
    sys = first(nem_network(db; date_range = MOCK_DATE_RANGE))
    date_range = NEM_DISPATCH_START:NEM_DISPATCH_RESOLUTION:(NEM_DISPATCH_START + data_span)
    attach_demand!(sys, db, date_range; resolution = NEM_DISPATCH_RESOLUTION)
    set_market_bids!(sys, db, date_range; resolution = NEM_DISPATCH_RESOLUTION)
    attach_dispatch_limits!(sys, db, date_range)
    AustralianElectricityMarkets.set_nemde_inputs!(sys)
    mutate!(sys)
    # One window spanning the whole span, matching the single window the bid forecast carries.
    PSY.transform_single_time_series!(sys, data_span, NEM_DISPATCH_RESOLUTION)
    return sys
end

# Overwrites one device's series with a flat value, to make a chosen limit the binding one.
function flatten_series!(sys, ::Type{T}, duid, name, value) where {T}
    device = PSY.get_component(T, sys, duid)
    stamps = PSY.get_time_series_timestamps(PSY.SingleTimeSeries, device, name)
    existing = PSY.get_time_series(PSY.SingleTimeSeries, device, name)
    multiplier = IS.get_scaling_factor_multiplier(existing)
    remove_series_and_forecast!(sys, device, name)
    PSY.add_time_series!(
        sys, device,
        PSY.SingleTimeSeries(;
            name = name,
            data = TimeSeries.TimeArray(stamps, fill(value, length(stamps))),
            scaling_factor_multiplier = multiplier,
        ),
    )
    return sys
end
flatten_series!(sys, duid, name, value) = flatten_series!(sys, ThermalStandard, duid, name, value)

function nem_dispatch_model(sys; horizon = NEM_DISPATCH_HORIZON, name = "nem_dispatch_test")
    template = ProblemTemplate(NetworkModel(AreaBalancePowerModel; use_slacks = true))
    set_nem_dispatch_models!(template, sys)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    return DecisionModel(
        template, sys;
        optimizer = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false),
        horizon = horizon,
        resolution = NEM_DISPATCH_RESOLUTION,
        interval = NEM_DISPATCH_RESOLUTION,
        initial_time = NEM_DISPATCH_START,
        name = name,
        store_variable_names = true,
    )
end

# One read-only mock dispatch system for the testsets that do not mutate it.
const NEM_DISPATCH_SYS = nem_dispatch_system()

# The variables a constraint's affine expression actually references.
# Power variables of a ramp row, ignoring its elastic slack.
function constraint_vars(ref)
    return Set(v for v in keys(JuMP.constraint_object(ref).func.terms) if !startswith(JuMP.name(v), "UnitRamp"))
end

@testset "a System with no dispatch limits throws, naming the setter" begin
    db = aem_connect(HiveConfiguration(hive_location = AEM_TEST_HIVE_DIR, filesystem = "file"))
    bare = first(nem_network(db; date_range = MOCK_DATE_RANGE))
    template = ProblemTemplate(NetworkModel(AreaBalancePowerModel; use_slacks = true))
    @test_throws r"nem_system\(db, NEMDEConfiguration\(\)" set_nem_dispatch_models!(template, bare)
end

@testset "a wholesale demand response unit is built as a generator that bids GEN only" begin
    # WDR1 is a LOAD that bids GEN; with DISPATCHSUBTYPE = WDR it is registered as a generator.
    wdr_db = damaged_cache(
        AEM_TEST_HIVE_DIR, :DUDETAILSUMMARY,
        ["ALTER TABLE input ADD COLUMN DISPATCHSUBTYPE VARCHAR", "UPDATE input SET DISPATCHSUBTYPE = 'WDR' WHERE DUID = 'WDR1'"],
    )
    sys = nem_dispatch_system(; db = wdr_db)
    wdr = PSY.get_component(ThermalStandard, sys, "WDR1")
    @test isnothing(PSY.get_component(InterruptiblePowerLoad, sys, "WDR1"))
    @test AustralianElectricityMarkets.energy_offer_sides(wdr) == (OfferSide.GEN,)
    model = nem_dispatch_model(sys)
    build!(model; output_dir = mktempdir())
    @test solve!(model) == IS.Simulation.RunStatus.SUCCESSFULLY_FINALIZED
    # Dispatched on its GEN bid, its target is a non-negative load reduction.
    dispatch = PSI.read_variable(PSI.OptimizationProblemResults(model), "ActivePowerVariable__ThermalStandard")
    @test all(>=(-1.0e-9), dispatch[dispatch.name .== "WDR1", :value])
end

@testset "energy-limit preflight validates raw inputs before a build" begin
    sys = nem_dispatch_system(; mutate! = s -> flatten_series!(s, "ER02", AustralianElectricityMarkets.bid_series_name(BidType.ENERGY, :max_avail, AustralianElectricityMarkets.BidDirection.GEN), -1.0))
    template = ProblemTemplate(NetworkModel(AreaBalancePowerModel; use_slacks = true))
    set_nem_dispatch_models!(template, sys)
    @test_throws r"ER02 at interval 1: invalid" check_dispatch_envelope(template, sys)
    # With one window per interval the invalid series is still caught.
    PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries)
    PSY.transform_single_time_series!(sys, NEM_DISPATCH_RESOLUTION, NEM_DISPATCH_RESOLUTION)
    @test_throws r"ER02 at interval 1: invalid" check_dispatch_envelope(template, sys)
end

@testset "a missing ramp series is reported, naming the setter" begin
    # Strip one device's rates before the System is transformed, so the type is still a
    # participant but that device has nothing to read.
    sys = nem_dispatch_system(;
        mutate! = function (s)
            device = PSY.get_component(ThermalStandard, s, "ER02")
            for name in ("ramp_up_rate", "ramp_down_rate")
                remove_series_and_forecast!(s, device, name)
            end
            return s
        end
    )
    model = nem_dispatch_model(sys; name = "nem_dispatch_missing_rates")
    @test build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.FAILED
end

@testset "a single dispatch interval chains no other interval into its ramp" begin
    # PSY rejects a one-point time series, so the System spans two intervals and the model
    # horizon takes the first.
    sys = nem_dispatch_system(; data_span = Minute(10))
    model = nem_dispatch_model(sys; horizon = Minute(5))

    build!(model; output_dir = mktempdir())
    container = PSI.get_optimization_container(model)

    power = PSI.get_variable(container, PSI.ActivePowerVariable(), ThermalStandard)
    for meta in ("up", "dn")
        constraint = PSI.get_constraint(
            container, PSI.RampConstraint(), ThermalStandard, meta,
        )
        @test constraint_vars(constraint["ER02", 1]) == Set([power["ER02", 1]])
        slack_meta = meta == "up" ? "unit_ramp|up" : "unit_ramp|down"
        other_meta = meta == "up" ? "unit_ramp|down" : "unit_ramp|up"
        func = JuMP.constraint_object(constraint["ER02", 1]).func
        slack = PSI.get_variable(container, AEMS.NEMUnitSlack(), ThermalStandard, slack_meta)["ER02", 1]
        other = PSI.get_variable(container, AEMS.NEMUnitSlack(), ThermalStandard, other_meta)["ER02", 1]
        @test JuMP.coefficient(func, slack) == -1.0
        @test JuMP.coefficient(func, other) == 0.0
    end
end

@testset "a unit carrying NEM unit data under a stock formulation is rejected" begin
    template = ProblemTemplate(NetworkModel(AreaBalancePowerModel; use_slacks = true))
    PSI.set_device_model!(template, ThermalStandard, PSI.ThermalBasicDispatch)
    @test_throws r"ThermalStandard.*AbstractNEMDispatch" check_template_against_sys(template, NEM_DISPATCH_SYS)
end
