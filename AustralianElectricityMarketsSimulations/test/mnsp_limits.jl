function _mnsp_limit_case(;
        forward = (10.0, [(5.0, 10.0)]), reverse = (100.0, [(100.0, 10.0)]), curve = (; breakpoints = [-1000.0, 1000.0]), operating...,
    )
    sys = _loss_test_system(; loss_constant = 1.0, priced_supply_only = true, curve...)
    PSY.set_available!(PSY.get_component(PSY.ThermalStandard, sys, "Solitude"), true)
    _attach_mnsp_offers!(sys; forward, reverse, operating)
    return sys
end

function _solve_mnsp_limit_case(sys; target = nothing, losses = nothing)
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    container = PSI.get_optimization_container(model)
    if !isnothing(target)
        flow = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
        for t in PSI.get_time_steps(container)
            PSI.JuMP.@constraint(PSI.get_jump_model(container), flow["IC1", t] == target / PSY.get_base_power(sys))
        end
    end
    if !isnothing(losses)
        link, mw = losses
        loss = PSI.get_variable(container, AEMS.MNSPLinkLossVariable(), PSY.AreaInterchange)
        for t in PSI.get_time_steps(container)
            PSI.JuMP.@constraint(PSI.get_jump_model(container), loss["IC1", link, t] == mw / PSY.get_base_power(sys))
        end
    end
    status = PSI.solve!(model)
    @test status == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    results = PSI.OptimizationProblemResults(model)
    violations = filter(row -> startswith(row.family, "mnsp_"), read_constraint_violations(results, sys))
    return (; model, results, violations)
end

function _mnsp_limit_value(out, meta)
    frame = PSI.read_variable(out.results, PSI.VariableKey(AEMS.MNSPSlack, PSY.AreaInterchange, meta))
    return first(frame.value)
end

@testset "MNSP commercial limits can be violated independently of direction bounds" begin
    for (avail, width) in ((10.0, 5.0), (0.0, 0.0))
        out = _solve_mnsp_limit_case(_mnsp_limit_case(; forward = (avail, [(width, 10.0)])); target = 20.0)
        @test _mnsp_limit_value(out, "max_avail|forward") ≈ 20.0 - avail atol = 1.0e-6
        @test _mnsp_limit_value(out, "offer|forward") ≈ 20.0 - width atol = 1.0e-6
        @test Set(out.violations.family) == Set(["mnsp_max_avail", "mnsp_offer"])
        @test all(==("forward"), out.violations.direction)
    end
end

@testset "MNSP reverse commercial-limit violations retain their link direction" begin
    sys = _mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), reverse = (0.0, [(0.0, 10.0)]))
    out = _solve_mnsp_limit_case(sys; target = -20.0)
    @test _mnsp_limit_value(out, "max_avail|reverse") ≈ 20.0 atol = 1.0e-6
    @test all(==("reverse"), out.violations.direction)
end

@testset "MNSP ramp rows measure signed net flow from metered flow" begin
    for target in (20.0, -20.0)
        sys = _mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), initial = 0.0, up = 1.0, down = 2.0)
        out = _solve_mnsp_limit_case(sys; target)
        # This fixture's resolution is one hour: 1 and 2 MW/min permit 60 and 120 MW.
        @test isempty(out.violations)
    end
    out = _solve_mnsp_limit_case(_mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), initial = -50.0, up = 1.0); target = 20.0)
    @test _mnsp_limit_value(out, "ramp|up") ≈ 10.0 atol = 1.0e-6
    @test only(unique(out.violations.family)) == "mnsp_ramp"
end

@testset "MNSP fixed loading is an elastic directional instruction" begin
    out = _solve_mnsp_limit_case(_mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), fixed_forward = 30.0); target = 20.0)
    @test _mnsp_limit_value(out, "fixed_load|deficit|forward") ≈ 10.0 atol = 1.0e-6
    @test only(unique(out.violations.family)) == "mnsp_fixed_load"
end

@testset "MNSP down-ramp and reverse fixed-loading violations" begin
    out = _solve_mnsp_limit_case(_mnsp_limit_case(; initial = 50.0, down = 1.0); target = -20.0)
    @test _mnsp_limit_value(out, "ramp|down") ≈ 10.0 atol = 1.0e-6
    @test only(unique(out.violations.direction)) == "down"
    out = _solve_mnsp_limit_case(_mnsp_limit_case(; fixed_reverse = 10.0); target = -20.0)
    @test _mnsp_limit_value(out, "fixed_load|surplus|reverse") ≈ 10.0 atol = 1.0e-6
    @test only(unique(out.violations.direction)) == "reverse_up"
end

@testset "Zero fixed loading differs from an absent instruction" begin
    for (fixed, expected) in ((nothing, 0.0), (0.0, 20.0))
        out = _solve_mnsp_limit_case(_mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), fixed_forward = fixed); target = 20.0)
        @test _mnsp_limit_value(out, "fixed_load|surplus|forward") ≈ expected atol = 1.0e-6
    end
    # With an uninvoked instruction and negative link loss (loss_constant = 0.9, initial < 0),
    # delivered flow (110 MW) exceeds the breakpoint extent (100 MW) without triggering fixed_load|surplus.
    sys = _mnsp_limit_case(;
        forward = (150.0, [(150.0, 10.0)]), initial = -10.0,
        curve = (; breakpoints = [-100.0, 100.0], loss_constant = 0.9),
    )
    out = _solve_mnsp_limit_case(sys; target = 100.0)
    @test _mnsp_limit_value(out, "fixed_load|surplus|forward") ≈ 0.0 atol = 1.0e-6
end

@testset "Fixed loading overrides commercial availability by CVP priority" begin
    out = _solve_mnsp_limit_case(_mnsp_limit_case(; forward = (0.0, [(100.0, 10.0)]), fixed_forward = 30.0))
    @test _mnsp_limit_value(out, "max_avail|forward") ≈ 30.0 atol = 1.0e-6
    @test _mnsp_limit_value(out, "fixed_load|deficit|forward") ≈ 0.0 atol = 1.0e-6
end

@testset "MNSP losses are elastic about the loss curve at the solved flow" begin
    # The curve loses 0.2 MW per MW in either direction, so 4 MW at 20 MW.
    curve = (; breakpoints = [-1000.0, 0.0, 1000.0], loss_flow_coefficient = 4.0e-4)
    open_case() = _mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), curve)
    curve_mw(out) = first(PSI.read_variable(out.results, PSI.VariableKey(AEMS.InterconnectorLossVariable, PSY.AreaInterchange)).value)
    link_mw(out, link) = first(filter(:name2 => ==(link), PSI.read_variable(out.results, PSI.VariableKey(AEMS.MNSPLinkLossVariable, PSY.AreaInterchange))).value)
    for (target, link) in ((20.0, "forward"), (-20.0, "reverse"))
        free = _solve_mnsp_limit_case(open_case(); target)
        @test isempty(free.violations)
        solved = curve_mw(free)
        @test solved ≈ 4.0 atol = 1.0e-6
        @test link_mw(free, link) ≈ solved atol = 1.0e-6
        # Losses held 1 MW above and below the curve, which does not move with them.
        for (step, meta, other, direction) in ((1.0, "losses|surplus", "losses|deficit", "up"), (-1.0, "losses|deficit", "losses|surplus", "down"))
            out = _solve_mnsp_limit_case(open_case(); target, losses = (link, solved + step))
            @test curve_mw(out) ≈ solved atol = 1.0e-6
            @test _mnsp_limit_value(out, meta) ≈ 1.0 atol = 1.0e-6
            @test _mnsp_limit_value(out, other) ≈ 0.0 atol = 1.0e-6
            @test Set(out.violations.family) == Set(["mnsp_losses"])
            @test all(==(direction), out.violations.direction)
        end
    end
end

@testset "a missing derived MNSP fixed loading is named before the parameters are added" begin
    sys = _mnsp_limit_case(; forward = (100.0, [(100.0, 10.0)]), fixed_forward = 30.0)
    ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    name = AustralianElectricityMarkets.NEM_MNSP_FIXED_LOAD_SERIES.forward_value
    # A transformed system holds the derived series both as a single series and as its deterministic copy.
    PSY.has_time_series(ic, PSY.DeterministicSingleTimeSeries, name) &&
        PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries, ic, name)
    PSY.remove_time_series!(sys, PSY.SingleTimeSeries, ic, name)
    status, log = _toy_build_log(_decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2)))
    @test status == PSI.ModelBuildStatus.FAILED
    @test occursin("has no derived MNSP fixed loading", log)
    @test occursin(name, log)
end
