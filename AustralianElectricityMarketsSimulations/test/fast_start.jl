# NEMDE's two-run fast-start dispatch on the toy system (100 MW base). Alta is the fast-start unit, with
# `T1 = 7`, `T2 = 3`, `T3 = 10`, `T4 = 10` minutes and a 230 MW minimum loading; Park City is a $50 unit
# with room to cover the 250 MW load alone.

const FS_OPTIMIZER = PSI.JuMP.optimizer_with_attributes(
    HiGHS.Optimizer, "output_flag" => false, "mip_rel_gap" => 0.0, "mip_abs_gap" => 1.0e-10,
)
const FS_PROFILE = AustralianElectricityMarkets.FastStartProfile((7.0, 3.0, 10.0, 10.0))
const FS_MINIMUM_LOAD = 230.0

# Alta at `alta_price` from `alta_initial` MW in starting `mode` with `mode_time` minutes in it, ramping
# `ramp_up` MW/min, beside Park City; `profile = nothing` gives Alta no fast-start profile.
function fast_start_system(;
        alta_price = 10.0, alta_initial = 0.0, mode = 0, mode_time = 0.0, ramp_up = 100.0, load_mw = 250.0,
        profile = FS_PROFILE, park_ramp_up = 100.0,
    )
    units = [
        TOY_CHEAP => toy_unit(400.0, [(400.0, alta_price)]; initial = alta_initial, ramp_up, ramp_down = 100.0),
        TOY_EXPENSIVE => toy_unit(500.0, [(500.0, 50.0)]; initial = 200.0, ramp_up = park_ramp_up, ramp_down = 100.0),
    ]
    mutate! = (sys, stamps) -> begin
        isnothing(profile) && return
        alta = PSY.get_component(ThermalStandard, sys, TOY_CHEAP)
        _toy_energy_bid!(
            sys, alta, AustralianElectricityMarkets.BidDirection.GEN, stamps,
            _toy_offers([(400.0, alta_price)], 2), _toy_values(400.0, 2);
            fast_start_profile = profile, minimum_load = FS_MINIMUM_LOAD,
        )
        set_toy_unit_field!(sys, alta, stamps, :dispatch_mode, _toy_values(mode, 2))
        set_toy_unit_field!(sys, alta, stamps, :dispatch_mode_time, _toy_values(mode_time, 2))
        return
    end
    return nem_toy_system(units, load_mw; horizon = TOY_RESOLUTION, mutate!)
end

# The realized table `key` of `results` as `name => value` at the first interval, or at `at`.
function fs_values(results, key, at = TOY_START)
    frame = PSI.read_realized_variable(results, key)
    return Dict(r.name => r.value for r in eachrow(frame) if r.DateTime == at)
end

# The area price of `results` at the first interval, from the balance dual, in $/MWh.
function fs_price(results)
    frame = PSI.read_realized_dual(results, "CopperPlateBalanceConstraint__Area")
    return only(frame[frame.DateTime .== TOY_START, :value]) / (100.0 * interval_hours(DISPATCH_INTERVAL))
end

# Runs `steps` of the run sequence of `sys`; returns the sequence and the results of both runs.
function fs_problem(sys; steps = 1, problem = NEMDispatchProblem, fast_start = true)
    built = nem_dispatch_sequence(problem, problem_template(sys), sys; optimizer = FS_OPTIMIZER, initial_time = TOY_START, fast_start)
    simulation = PSI.Simulation(;
        name = "fast_start", steps, models = built.models, sequence = built.sequence,
        simulation_folder = mktempdir(), initial_time = TOY_START,
    )
    @test PSI.build!(simulation; store_systems_in_results = false) == PSI.SimulationBuildStatus.BUILT
    @test PSI.execute!(simulation) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    results = PSI.SimulationResults(simulation)
    dispatch = PSI.get_decision_problem_results(results, "dispatch")
    commitment = isnothing(built.commitment) ? nothing : PSI.get_decision_problem_results(results, FAST_START_COMMITMENT_NAME)
    return (; built..., dispatch_results = dispatch, commitment_results = commitment)
end

const FS_POWER = "ActivePowerVariable__ThermalStandard"

@testset "a mode-0 unit dispatched in the commitment run is held at 0 MW in the dispatch run" begin
    # The commitment run dispatches Alta at $10 without ramp rows; it enters mode 1 with T1 = 7 > 5 minutes left.
    out = fs_problem(fast_start_system())
    run1 = fs_values(out.commitment_results, FS_POWER)
    @test run1[TOY_CHEAP] ≈ 250.0 atol = TOY_TOLERANCE
    run2 = fs_values(out.dispatch_results, FS_POWER)
    @test run2[TOY_CHEAP] ≈ 0.0 atol = TOY_TOLERANCE
    @test run2[TOY_EXPENSIVE] ≈ 250.0 atol = TOY_TOLERANCE
    @test fs_price(out.dispatch_results) ≈ 50.0 atol = TOY_TOLERANCE
    @test isempty(subset(read_constraint_violations(out.dispatch_results, PSI.get_system(out.dispatch)), :family => ByRow(==("fast_start_profile"))))
end

@testset "fast_start = false runs one model without inflexibility profiles" begin
    out = fs_problem(fast_start_system(); fast_start = false)
    @test isnothing(out.commitment)
    @test fs_values(out.dispatch_results, FS_POWER)[TOY_CHEAP] ≈ 250.0 atol = TOY_TOLERANCE
    @test fs_price(out.dispatch_results) ≈ 10.0 atol = TOY_TOLERANCE
end

# `(case, system keywords, Alta's dispatch-run MW, its commitment-run MW)`; Park City at $50 covers the rest.
const FS_PROFILE_CASES = [
    # From mode 1 with 4 of 7 minutes: 3 minutes to mode 2, then 2 of its 3 minutes, so 230 x 2 / 3 MW.
    ("a unit ending in mode 2 is fixed at M t / T2", (; alta_price = 100.0, mode = 1, mode_time = 4.0), FS_MINIMUM_LOAD * 2 / 3, 0.0),
    # From mode 2 with 1 of 3 minutes: 2 minutes to mode 3, where it spends the other 3.
    (
        "a unit ending in mode 3 holds at least its minimum loading",
        (; alta_price = 100.0, alta_initial = FS_MINIMUM_LOAD / 3, mode = 2, mode_time = 1.0), FS_MINIMUM_LOAD, nothing,
    ),
    # The standard row would hold Alta to 76.7 + 5 x 10 MW; the profile row ramps it from 230 MW for 3 minutes.
    # Starting in mode 2, the commitment run has no ramp rows for Alta: it takes the whole load at $10.
    (
        "a unit leaving mode 2 ramps up from its minimum loading",
        (; alta_initial = FS_MINIMUM_LOAD / 3, mode = 2, mode_time = 1.0, ramp_up = 10.0, load_mw = 400.0), FS_MINIMUM_LOAD + 10.0 * 3, 400.0,
    ),
    # From mode 4 with 2 of 10 minutes: 7 minutes at the end, so at least 230 x (1 - 7 / 10) = 69 MW.
    ("a unit ending in mode 4 has a lower bound on its declining profile", (; alta_price = 100.0, alta_initial = 120.0, mode = 4, mode_time = 2.0), 69.0, nothing),
    # The mode-4 bound is a floor only: a cheap unit ramps above it from its initial output.
    ("a cheap unit ending in mode 4 ramps above the floor", (; alta_initial = 120.0, mode = 4, mode_time = 2.0, ramp_up = 10.0), 170.0, nothing),
]

@testset "$name" for (name, kwargs, alta_mw, commitment_mw) in FS_PROFILE_CASES
    out = fs_problem(fast_start_system(; kwargs...))
    run2 = fs_values(out.dispatch_results, FS_POWER)
    @test run2[TOY_CHEAP] ≈ alta_mw atol = 1.0e-6
    @test run2[TOY_CHEAP] + run2[TOY_EXPENSIVE] ≈ get(kwargs, :load_mw, 250.0) atol = 1.0e-6
    @test fs_price(out.dispatch_results) ≈ 50.0 atol = TOY_TOLERANCE
    isnothing(commitment_mw) || @test fs_values(out.commitment_results, FS_POWER)[TOY_CHEAP] ≈ commitment_mw atol = 1.0e-6
end

@testset "a standalone dispatch run builds, exports and solves from zero commitment targets" begin
    # Without the feedforward Alta's commitment target is 0 MW, so it stays in mode 0 and is held at 0 MW.
    sys = fast_start_system()
    model = PSI.DecisionModel(
        NEMDispatchProblem, problem_template(sys), sys; optimizer = FS_OPTIMIZER, initial_time = TOY_START,
        fast_start_run = :dispatch,
    )
    PSI.build!(model; output_dir = mktempdir())
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    power = PSI.read_variable(PSI.OptimizationProblemResults(model), FS_POWER)
    @test only(power[power.name .== TOY_CHEAP, :value]) ≈ 0.0 atol = TOY_TOLERANCE
end

@testset "a system without fast-start units runs one model, as a single DecisionModel does" begin
    sys = fast_start_system(; profile = nothing)
    out = fs_problem(sys)
    @test isnothing(out.commitment)
    single = PSI.DecisionModel(NEMDispatchProblem, problem_template(sys), sys; optimizer = FS_OPTIMIZER, initial_time = TOY_START, name = "single")
    PSI.build!(single; output_dir = mktempdir())
    @test PSI.solve!(single) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    reference = PSI.OptimizationProblemResults(single)
    @test only(PSI.read_optimizer_stats(out.dispatch_results).objective_value) ≈
        only(PSI.read_optimizer_stats(reference).objective_value) atol = TOY_TOLERANCE
end

# The `(mode, time in mode)` Alta ends each of the two toy intervals of a closed-loop run's `results` in.
function fs_end_modes(results)
    values(type) = PSI.read_realized_aux_variable(results, "$(type)__ThermalStandard")
    mode, time = values("FastStartEndMode"), values("FastStartEndTime")
    at(frame, t) = only(frame[(frame.name .== TOY_CHEAP) .& (frame.DateTime .== t), :value])
    return [(at(mode, t), at(time, t)) for t in (TOY_START, TOY_START + TOY_RESOLUTION)]
end

@testset "a closed-loop fast-start run carries the first interval's dispatch and mode into the second" begin
    # Alta leaves mode 2 and ramps from its minimum loading to 230 + 10 x 3 MW, ending 3 minutes into mode 3. From
    # there both runs of the second interval ramp it to 260 + 10 x 5 MW. Park City ramps from the 220 MW it reached.
    sys = fast_start_system(; alta_initial = FS_MINIMUM_LOAD / 3, mode = 2, mode_time = 1.0, ramp_up = 10.0, load_mw = 490.0, park_ramp_up = 4.0)
    out = fs_problem(sys; steps = 2, problem = NEMClosedLoopDispatchProblem)
    for (t, alta, park, commitment) in ((TOY_START, 260.0, 220.0, 400.0), (TOY_START + TOY_RESOLUTION, 310.0, 180.0, 310.0))
        run2 = fs_values(out.dispatch_results, FS_POWER, t)
        @test run2[TOY_CHEAP] ≈ alta atol = 1.0e-6
        @test run2[TOY_EXPENSIVE] ≈ park atol = 1.0e-6
        @test fs_values(out.commitment_results, FS_POWER, t)[TOY_CHEAP] ≈ commitment atol = 1.0e-6
    end
    @test fs_end_modes(out.dispatch_results) == [(3.0, 3.0), (3.0, 8.0)]
end

@testset "a closed-loop run starts a unit over two intervals" begin
    # Committed in the first interval, Alta spends 5 of its 7 minutes in mode 1, then 2 more and the 3 of mode 2,
    # where it reaches its minimum loading. The observed mode is 0 in both intervals.
    out = fs_problem(fast_start_system(); steps = 2, problem = NEMClosedLoopDispatchProblem)
    alta = [fs_values(out.dispatch_results, FS_POWER, t)[TOY_CHEAP] for t in (TOY_START, TOY_START + TOY_RESOLUTION)]
    @test alta ≈ [0.0, FS_MINIMUM_LOAD] atol = 1.0e-6
    @test fs_end_modes(out.dispatch_results) == [(1.0, 5.0), (2.0, 3.0)]
end

@testset "a closed-loop run takes a unit past T4 without a target back to mode 0" begin
    sys = fast_start_system(; alta_price = 100.0, alta_initial = 20.0, mode = 4, mode_time = 8.0)
    out = fs_problem(sys; steps = 2, problem = NEMClosedLoopDispatchProblem)
    @test fs_end_modes(out.dispatch_results) == [(0.0, 0.0), (0.0, 0.0)]
end

@testset "a single closed-loop run carries the mode of its own target" begin
    out = fs_problem(fast_start_system(); steps = 2, problem = NEMClosedLoopDispatchProblem, fast_start = false)
    @test isnothing(out.commitment)
    @test fs_end_modes(out.dispatch_results) == [(1.0, 5.0), (2.0, 3.0)]
end

@testset "the sequence rejects a fast_start_run and a shared name" begin
    sys = fast_start_system()
    @test_throws ArgumentError nem_dispatch_sequence(NEMDispatchProblem, problem_template(sys), sys; fast_start_run = :dispatch)
    @test_throws ArgumentError nem_dispatch_sequence(NEMDispatchProblem, problem_template(sys), sys; name = "x", commitment_name = "x")
    @test_throws ArgumentError PSI.DecisionModel(NEMDispatchProblem, problem_template(sys), sys; fast_start_run = :other)
end

# The FCAS offer limits (`max_avail`, `enablement_min`, `enablement_max`) of `name` in the first interval of `out`'s dispatch run.
function fs_fcas_limits(out, name)
    key = PSI.ParameterKey(AEMS.FCASOfferLimitParameter, ThermalStandard, AEMS._fcas_offer_meta(BidType.RAISEREG, false))
    param = PSI.get_parameter(PSI.get_optimization_container(out.dispatch), key)
    uuid = PSI.get_attributes(param).component_name_to_ts_uuid[name]
    array = PSI.get_parameter_array(param)
    return [PSI.JuMP.fix_value(array[uuid, field, 1]) for field in AEMS._FCAS_LIMIT_FIELDS]
end

@testset "closed-loop fast-start dispatch: the first interval's FCAS offers are the observed ones" begin
    # Alta is in fast-start mode 0 with 15 MW of raise regulation observed at the start of the interval.
    sys = fcas_toy_system(; alta_fast_start = FS_PROFILE, alta_mode = 0)
    observed = fs_fcas_limits(fs_problem(sys), TOY_CHEAP)
    closed = fs_fcas_limits(fs_problem(sys; problem = NEMClosedLoopDispatchProblem), TOY_CHEAP)
    @test closed ≈ observed atol = 1.0e-9
    @test closed[1] ≈ 0.15 atol = 1.0e-9
end

@testset "closed-loop fast-start dispatch: the second interval's joint ramping follows the carried mode" begin
    # From its observed mode 0 Alta passes modes 1 to 3 in the first interval. Starting the second in mode 4 it has a
    # joint ramping limit, which a unit in its observed mode 0 has not.
    sys = fcas_toy_system(; alta_fast_start = AustralianElectricityMarkets.FastStartProfile((1.0, 1.0, 1.0, 10.0)), alta_mode = 0)
    out = fs_problem(sys; steps = 2, problem = NEMClosedLoopDispatchProblem)
    mode, time = first(fs_end_modes(out.dispatch_results))
    @test (mode, time) == (4.0, 2.0)
    container = PSI.get_optimization_container(out.dispatch)
    param = PSI.get_parameter(container, PSI.ParameterKey(AEMS.FCASRampingLimitParameter, ThermalStandard, string(BidType.RAISEREG)))
    uuid = PSI.get_attributes(param).component_name_to_ts_uuid[TOY_CHEAP]
    limit = PSI.JuMP.fix_value(PSI.get_parameter_array(param)[uuid, "joint_ramping", 1])
    mw = fs_values(out.dispatch_results, FS_POWER)[TOY_CHEAP]
    # 240 MW/h of AGC ramping over 5 minutes from the first interval's dispatch, on a 100 MW base.
    @test limit * 100.0 ≈ mw + 240.0 / 12 atol = 1.0e-6
end

@testset "a sequence's dispatch run without the commitment-target feedforward does not build" begin
    # Without the feedforward the dispatch run has no commitment target for Alta.
    sys = fast_start_system()
    bare = PSI.DecisionModel(
        NEMDispatchProblem, problem_template(sys), sys; optimizer = FS_OPTIMIZER, initial_time = TOY_START, fast_start_run = :dispatch,
    )
    PSI.get_ext(PSI.get_settings(bare))["fast_start_feedforward"] = true
    PSI.set_output_dir!(bare, mktempdir())
    @test_throws r"no commitment target for ThermalStandard" PSI.build_impl!(bare)
end
