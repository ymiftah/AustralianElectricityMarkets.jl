# Economic dispatch on the nodal system built from the mock grid under `template_nodal_dispatch`.

using HiGHS
using Logging
import PowerSimulations as PSI
import PowerSystems as PSY

# The nodal mock system over the first `n` intervals of the mock data, with the forecast windows a DecisionModel reads.
function nodal_dispatch_system(hive, n; demand_factor = 1.0)
    db = aem_connect(HiveConfiguration(hive_location = hive, filesystem = "file"))
    date_range = DateTime(2025, 1, 1, 0, 5):Minute(5):(DateTime(2025, 1, 1, 0, 5) + Minute(5) * n)
    # The shipped overrides name buses of the real grid, which the mock grid lacks.
    cfg = NodalNetworkConfiguration(; overrides = joinpath(mktempdir(), "no_overrides.csv"))
    sys = with_logger(NullLogger()) do
        nem_system(db, cfg; date_range)
    end
    demand_factor == 1.0 || scale_nodal_demand!(sys, demand_factor)
    PSY.transform_single_time_series!(sys, Minute(5), Minute(5))
    return sys
end

# Builds and solves the first interval of `sys` under `template`; returns the results.
function nodal_dispatch_solve(sys, template)
    model = PSI.DecisionModel(
        template, sys; optimizer = PSI.optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false),
        initial_time = DateTime(2025, 1, 1, 0, 5),
    )
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    return PSI.OptimizationProblemResults(model)
end

@testset "template carries the nodal models" begin
    template = template_nodal_dispatch()
    formulations = Dict(PSI.get_component_type(m) => PSI.get_formulation(m) for m in values(PSI.get_branch_models(template)))
    @test formulations[PSY.Line] === PSI.StaticBranch
    @test formulations[PSY.Transformer2W] === PSI.StaticBranch
    @test formulations[PSY.TwoTerminalGenericHVDCLine] === PSI.HVDCTwoTerminalLossless
    @test PSI.get_network_formulation(template) === PSI.PTDFPowerModel
    @test PSI.get_network_formulation(template_nodal_dispatch(; network_model = PSI.DCPPowerModel)) === PSI.DCPPowerModel
    @test_throws ArgumentError template_nodal_dispatch(; network_model = PSI.CopperPlatePowerModel)
end

# Scales the demand series of every PowerLoad of `sys` by `factor`.
function scale_nodal_demand!(sys, factor)
    for load in PSY.get_components(PSY.PowerLoad, sys)
        array = PSY.get_time_series_array(PSY.SingleTimeSeries, load, "max_active_power"; ignore_scaling_factors = true)
        data = PSY.TimeSeries.TimeArray(PSY.TimeSeries.timestamp(array), factor .* PSY.TimeSeries.values(array))
        PSY.remove_time_series!(sys, PSY.SingleTimeSeries, load, "max_active_power")
        PSY.add_time_series!(sys, load, PSY.SingleTimeSeries("max_active_power", data; scaling_factor_multiplier = PSY.get_max_active_power))
    end
    return
end

# The sum of the values of the variable `name` of `results` over its components and intervals.
nodal_total(results, name) = sum(PSI.read_variable(results, name).value)

# Total demand of the PowerLoads of `sys` at the first interval, in MW.
function nodal_demand(sys)
    return sum(
        first(
            PSY.with_units_base(sys, "NATURAL_UNITS") do
                PSY.get_time_series_values(PSY.SingleTimeSeries, load, "max_active_power")
            end
        ) for load in PSY.get_components(PSY.PowerLoad, sys)
    )
end

# Flows of the Line and Transformer2W branches of `results`, in MW: variables under DCP, PTDF expressions under PTDF.
function nodal_branch_flows(results, network_model)
    flows = Dict{String, Vector{Float64}}()
    for T in (PSY.Line, PSY.Transformer2W)
        name = "$(nameof(T))"
        frame = if network_model === PSI.DCPPowerModel
            PSI.read_variable(results, "FlowActivePowerVariable__$name")
        else
            PSI.read_expression(results, "PTDFBranchFlow__$name")
        end
        for g in PSY.IS.Optimization.DataFrames.groupby(frame, :name)
            flows[only(unique(g.name))] = abs.(g.value)
        end
    end
    return flows
end

@testset "dispatch on the mock grid" begin
    hive = joinpath(mktempdir(), "hive")
    cp(AEM_TEST_HIVE_DIR, hive)
    write_mock_grid(hive)
    objectives = Float64[]
    # Demand is scaled so that the mock generators (a few hundred MW) can serve it without balance slacks.
    for network_model in (PSI.PTDFPowerModel, PSI.DCPPowerModel)
        @testset "$network_model, demand served by generation" begin
            sys = nodal_dispatch_system(hive, 2; demand_factor = 0.02)
            results = nodal_dispatch_solve(sys, template_nodal_dispatch(; network_model))
            push!(objectives, PSI.get_objective_value(results))
            slack_name(kind) = network_model === PSI.PTDFPowerModel ? "$(kind)__System" : "$(kind)__ACBus"
            @test nodal_total(results, slack_name("SystemBalanceSlackUp")) == 0.0
            @test nodal_total(results, slack_name("SystemBalanceSlackDown")) == 0.0
            generation = nodal_total(results, "ActivePowerVariable__ThermalStandard") +
                nodal_total(results, "ActivePowerVariable__RenewableDispatch")
            @test generation - nodal_total(results, "ActivePowerVariable__InterruptiblePowerLoad") ≈ nodal_demand(sys) atol = 1.0e-4
            base = PSY.get_base_power(sys)
            for (name, flow) in nodal_branch_flows(results, network_model)
                branch = PSY.get_component(PSY.ACTransmission, sys, name)
                @test maximum(flow) <= PSY.get_rating(branch) * base + 1.0e-4
            end
        end
    end
    @test objectives[1] ≈ objectives[2] rtol = 1.0e-6

    @testset "DCPPowerModel, demand beyond generation is carried by slacks" begin
        sys = nodal_dispatch_system(hive, 2)
        results = nodal_dispatch_solve(sys, template_nodal_dispatch(; network_model = PSI.DCPPowerModel))
        @test nodal_total(results, "SystemBalanceSlackUp__ACBus") > 0.0
    end
end
