function offered_band_system(; bands = [(40.0, 20.0)], target = 60.0, weight = 1160.0, max_avail = 100.0)
    return nem_toy_system(
        [
            TOY_CHEAP => toy_unit(100.0, bands; initial = 60.0, ramp_up = 100.0, availability = max_avail),
            TOY_EXPENSIVE => toy_unit(200.0, [(200.0, 80.0)]; initial = 20.0, ramp_up = 100.0),
        ],
        80.0; horizon = TOY_RESOLUTION,
        mutate! = function (sys, stamps)
            add_toy_generic_constraint!(sys, stamps, TOY_CHEAP, target; sense = ConstraintSense.EQ)
            only(PSY.get_components(GenericConstraint, sys)).constraint_weight = weight
            return
        end,
    )
end

@testset "an energy offer curve must start at 0 MW" begin
    sys = nem_toy_system(
        [
            TOY_CHEAP => toy_unit(100.0, [(40.0, 20.0)]; initial = 10.0, ramp_up = 100.0),
            TOY_EXPENSIVE => toy_unit(100.0, [(100.0, 80.0)]; initial = 20.0, ramp_up = 100.0),
        ],
        80.0;
        mutate! = function (sys, stamps)
            cheap = PSY.get_component(ThermalStandard, sys, TOY_CHEAP)
            curve = PSY.PiecewiseStepData([10.0, 50.0], [20.0])
            _toy_energy_bid!(sys, cheap, AustralianElectricityMarkets.BidDirection.GEN, stamps, fill(curve, length(stamps)), fill(100.0, length(stamps)))
            return
        end,
    )
    status, log = _toy_build_log(toy_model(sys; template = problem_template(sys)))
    @test status == PSI.ModelBuildStatus.FAILED
    @test occursin("energy offer curves must start at 0 MW", log)
end

@testset "non-conformance may exceed the total offered energy bands" begin
    sys = offered_band_system()
    out = solve_toy(sys; generic_slacks = true)
    @test out.dispatch_mw[TOY_CHEAP] ≈ 60.0 atol = 1.0e-6
    @test out.band_mw[(TOY_CHEAP, 1)] ≈ 40.0 atol = 1.0e-6
    rows = filter(:family => ==("energy_offer"), read_constraint_violations(out.results, sys))
    @test only(rows.MW) ≈ 20.0 atol = 1.0e-6
    @test only(rows.direction) == "up"
    expected = (40.0 * 20.0 + 20.0 * 80.0 + 20.0 * 1135.0 * 17500.0) * interval_hours(DISPATCH_INTERVAL)
    @test out.objective ≈ expected atol = 1.0e-4
end

@testset "total-band priority and cumulative availability penalties" begin
    for (weight, availability, expected) in ((1130.0, 100.0, 40.0), (1160.0, 30.0, 40.0), (1600.0, 30.0, 60.0))
        sys = offered_band_system(; weight, max_avail = availability)
        out = solve_toy(sys; generic_slacks = true)
        @test out.dispatch_mw[TOY_CHEAP] ≈ expected atol = 1.0e-6
    end
end

@testset "zero total offered quantity remains an elastic boundary" begin
    sys = offered_band_system(; bands = [(0.0, 20.0)])
    out = solve_toy(sys; generic_slacks = true)
    @test out.dispatch_mw[TOY_CHEAP] ≈ 60.0 atol = 1.0e-6
    @test only(filter(:family => ==("energy_offer"), read_constraint_violations(out.results, sys)).MW) ≈ 60.0 atol = 1.0e-6
end

@testset "recurrent offered-band widths update step by step" begin
    sys = offered_band_system(; bands = [[(40.0, 20.0)], [(80.0, 20.0)]])
    out = run_problem(sys, TOY_START:TOY_RESOLUTION:(TOY_START + TOY_RESOLUTION); optimizer = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false))
    rows = filter(:family => ==("energy_offer"), read_constraint_violations(out.results, sys))
    @test only(rows.MW) ≈ 20.0 atol = 1.0e-6
    @test only(rows.DateTime) == TOY_START
end

@testset "energy offer band widths update cleanly under rebuild_model = true" begin
    sys = nem_toy_system(
        [
            TOY_CHEAP => toy_unit(100.0, [[(40.0, 20.0)], [(80.0, 20.0)]]; initial = 40.0, ramp_up = 100.0),
            TOY_EXPENSIVE => toy_unit(200.0, [(200.0, 80.0)]; initial = 40.0, ramp_up = 100.0),
        ],
        80.0; horizon = TOY_RESOLUTION,
    )
    template = template_energy_only()
    optimizer = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)
    steps = TOY_START:TOY_RESOLUTION:(TOY_START + TOY_RESOLUTION)
    mktempdir() do folder
        model = DecisionModel(NEMDispatchProblem, template, sys; name = "RebuildEnergy", optimizer, rebuild_model = true)
        sim = PSI.Simulation(;
            name = "rebuild_energy",
            steps = length(steps),
            models = PSI.SimulationModels(; decision_models = [model]),
            sequence = PSI.SimulationSequence(; models = PSI.SimulationModels(; decision_models = [model]), ini_cond_chronology = PSI.InterProblemChronology()),
            simulation_folder = folder,
            initial_time = first(steps),
        )
        @test PSI.build!(sim; console_level = Base.CoreLogging.Error) == PSI.SimulationBuildStatus.BUILT
        @test PSI.execute!(sim) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
        container = PSI.get_optimization_container(model)
        @test all(isempty, values(AEMS._runtime_state(container).upper_bound_targets))
        results = PSI.get_decision_problem_results(PSI.SimulationResults(sim), "RebuildEnergy")
        solved = read_solved_interval(results, sys)
        cheap = filter(:DUID => ==(TOY_CHEAP), solved.dispatch)
        @test only(filter(:SETTLEMENTDATE => ==(TOY_START), cheap).TOTALCLEARED) ≈ 40.0 atol = 1.0e-6
        @test only(filter(:SETTLEMENTDATE => ==(TOY_START + TOY_RESOLUTION), cheap).TOTALCLEARED) ≈ 80.0 atol = 1.0e-6
    end
end

@testset "scheduled-load and both storage energy directions have elastic offer totals" begin
    for (kind, target) in ((:load, 60.0), (:storage_gen, 60.0), (:storage_load, -60.0))
        name = kind == :load ? "LD1" : TOY_BATTERY
        sys = nem_toy_system(
            [TOY_CHEAP => toy_unit(200.0, [(200.0, 20.0)]; initial = 80.0, ramp_up = 100.0)],
            80.0; horizon = TOY_RESOLUTION,
            loads = kind == :load ? [name => toy_load(40.0, 1.0; initial = 0.0, ramp_up = 100.0, availability = 100.0)] : Pair{String, Any}[],
            batteries = kind == :load ? Pair{String, Any}[] : [name => toy_battery(40.0, 50.0, 40.0, 1.0; initial = 0.0, ramp_up = 100.0, gen_avail = 100.0, load_avail = 100.0)],
            mutate! = function (sys, stamps)
                device = PSY.get_component(kind == :load ? InterruptiblePowerLoad : EnergyReservoirStorage, sys, name)
                gc = GenericConstraint(; name = "NC_OFFER", sense = ConstraintSense.EQ, rhs = target, terms = ConstraintTerm[UnitTerm(name, BidType.ENERGY, 1.0)])
                gc.constraint_weight = 1160.0
                PSY.add_service!(sys, gc, [device])
                add_toy_constraint_series!(sys, gc, stamps, fill(target, length(stamps)), fill(1.0, length(stamps)))
                return
            end,
        )
        out = solve_toy(sys; generic_slacks = true)
        actual = kind == :load ? out.load_mw[name] : out.dispatch_mw[name]
        @test actual ≈ target atol = 1.0e-6
        rows = filter(:family => ==("energy_offer"), read_constraint_violations(out.results, sys))
        @test only(rows.MW) ≈ 20.0 atol = 1.0e-6
        @test only(rows.name) == name
    end
end

@testset "every slack variant's key meta reads back as its violation family" begin
    kinds = Dict(AEMS._VIOLATION_FAMILIES)
    family(S, meta) = AEMS._violation_kind(kinds, S, meta)
    cases = [
        (AEMS.NEMUnitSlack, "energy_offer|surplus") => ("energy_offer", "up"),
        (AEMS.NEMUnitSlack, "energy_offer|deficit") => ("energy_offer", "down"),
        (AEMS.NEMUnitSlack, "energy_offer|decremental_surplus") => ("energy_offer", "up"),
        (AEMS.NEMUnitSlack, "energy_offer|decremental_deficit") => ("energy_offer", "down"),
        (AEMS.NEMUnitSlack, "energy_limit|max_avail") => ("energy_max_avail", "up"),
        (AEMS.NEMUnitSlack, "energy_limit|uigf") => ("energy_uigf", "up"),
        (AEMS.NEMUnitSlack, "energy_limit|max_avail_out") => ("energy_max_avail", "up"),
        (AEMS.NEMUnitSlack, "energy_limit|max_avail_in") => ("energy_max_avail", "down"),
        (AEMS.NEMUnitSlack, "fixed_load|surplus") => ("fixed_load", "up"),
        (AEMS.NEMUnitSlack, "fixed_load|deficit") => ("fixed_load", "down"),
        (AEMS.NEMUnitSlack, "unit_ramp|up") => ("unit_ramp", "up"),
        (AEMS.NEMUnitSlack, "unit_ramp|down") => ("unit_ramp", "down"),
        (AEMS.NEMUnitSlack, "fast_start|lower") => ("fast_start_profile", "down"),
        (AEMS.NEMUnitSlack, "fast_start|upper") => ("fast_start_profile", "up"),
        (AEMS.MNSPSlack, "max_avail|forward") => ("mnsp_max_avail", "up"),
        (AEMS.MNSPSlack, "offer|reverse") => ("mnsp_offer", "up"),
        (AEMS.MNSPSlack, "ramp|up") => ("mnsp_ramp", "up"),
        (AEMS.MNSPSlack, "ramp|down") => ("mnsp_ramp", "down"),
        (AEMS.MNSPSlack, "fixed_load|surplus|forward") => ("mnsp_fixed_load", "up"),
        (AEMS.MNSPSlack, "fixed_load|deficit|reverse") => ("mnsp_fixed_load", "down"),
        (AEMS.MNSPSlack, "losses|surplus") => ("mnsp_losses", "up"),
        (AEMS.MNSPSlack, "losses|deficit") => ("mnsp_losses", "down"),
        (AEMS.FCASSlack, "joint_capacity|NSW1_RAISEREG") => ("fcas_enablement", "up"),
        (AEMS.FCASSlack, "joint_ramping|NSW1_RAISEREG") => ("fcas_joint_ramping", "up"),
        (AEMS.FCASSlack, "max_avail|NSW1_RAISEREG") => ("fcas_max_avail", "up"),
        (AEMS.FCASSlack, "bdu_ramping|NSW1_RAISEREG") => ("fcas_bdu_ramping", "up"),
        (AEMS.InterconnectorFlowSlack, "surplus") => ("interconnector_flow", "up"),
        (AEMS.InterconnectorFlowSlack, "deficit") => ("interconnector_flow", "down"),
    ]
    @test [family(key...) for (key, _) in cases] == last.(cases)
end
