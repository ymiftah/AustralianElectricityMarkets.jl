# AEMO's over-constrained dispatch (OCD) re-run: prices of a relaxed solve, dispatch of the original one.

const OCD_MPC = AustralianElectricityMarkets.financial_year_mpc(TOY_START)
ocd_violation_mw(out, name, t) = sum(
    r.MW for r in eachrow(read_constraint_violations(out.results, out.sys)) if r.name == name && r.DateTime == t; init = 0.0,
)

# Alta ($20) and Park City ($80) must serve 150 MW in step 1 with 120 MW allowed to both, and 90 MW in step 2.
function ocd_system(; rhs = [120.0, 500.0])
    units = [
        TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 60.0, ramp_up = 100.0),
        TOY_EXPENSIVE => toy_unit(100.0, [(100.0, 80.0)]; initial = 60.0, ramp_up = 100.0),
    ]
    return nem_toy_system(
        units, [150.0, 90.0]; horizon = TOY_RESOLUTION,
        mutate! = (sys, stamps) -> add_toy_generic_constraint!(sys, stamps, [TOY_CHEAP, TOY_EXPENSIVE], rhs),
    )
end

@testset "a violated network constraint keeps its dispatch and takes the prices of the relaxed re-run" begin
    plain_sys, sys = ocd_system(), ocd_system()
    plain = (; stock_simulate(plain_sys; ocd_rerun = false)..., sys = plain_sys)
    ocd = (; stock_simulate(sys)..., sys)
    weight = get_constraint_weight(PSY.get_component(GenericConstraint, sys, "N_TOY_LIMIT"))
    @test stock_price(plain.solved[1]) ≈ 80.0 + weight * OCD_MPC rtol = 1.0e-9
    @test stock_price(ocd.solved[1]) ≈ 80.0 atol = TOY_TOLERANCE
    # Dispatch, violation and objective are the original run's, and step 2 is a fresh solve.
    @test all(stock_close(stock_dispatch(a), stock_dispatch(b)) for (a, b) in zip(ocd.solved, plain.solved))
    @test [ocd_violation_mw(ocd, "N_TOY_LIMIT", t) for t in STOCK_STEPS] ≈ [30.0, 0.0] atol = TOY_TOLERANCE
    @test ocd.objectives ≈ plain.objectives rtol = 1.0e-9
    @test stock_price(ocd.solved[2]) ≈ 20.0 atol = TOY_TOLERANCE
end

@testset "an interval without a violated constraint is not re-run" begin
    sys = ocd_system(; rhs = 500.0)
    model = stock_standalone(sys, TOY_START).model
    container = PSI.get_optimization_container(model)
    @test isempty(AEMS._ocd_violations(container))
    @test !AEMS._ocd_priced(container, sys)
    @test isempty(container.primal_values_cache)
end

@testset "rows are relaxed by the violation on their violated side only" begin
    jm = PSI.JuMP.Model()
    PSI.JuMP.@variables(
        jm, begin
            x
            y
        end
    )
    MOI = PSI.JuMP.MOI
    relaxed(con, upper) = AEMS._relaxed_set(AEMS._OCDViolation("c", con, upper, 1.0), 1.5)
    @test relaxed(PSI.JuMP.@constraint(jm, x + y in MOI.Interval(2.0, 2.0)), true) == MOI.Interval(2.0, 3.5)
    @test relaxed(PSI.JuMP.@constraint(jm, x + y in MOI.Interval(2.0, 2.0)), false) == MOI.Interval(0.5, 2.0)
    @test relaxed(PSI.JuMP.@constraint(jm, x + y <= 2.0), true) == MOI.LessThan(3.5)
    @test relaxed(PSI.JuMP.@constraint(jm, x + y >= 2.0), false) == MOI.GreaterThan(0.5)
end

@testset "an integer model is re-run and its next solve is integer again" begin
    # One 300 MW unit in area 1 serves both areas over an interconnector whose loss curve needs binaries.
    function loss_system(rhs)
        units = [TOY_CHEAP => toy_unit(300.0, [(300.0, 20.0)]; initial = 100.0, ramp_up = 200.0)]
        interchange = toy_interchange(; load_mw = [100.0, 100.0], share = 0.5, loss_constant = 1.05, loss_flow_coefficient = 1.0e-4)
        return nem_toy_system(
            units, 50.0; horizon = TOY_RESOLUTION, interchange,
            mutate! = (sys, stamps) -> add_toy_generic_constraint!(sys, stamps, TOY_CHEAP, rhs),
        )
    end
    free = stock_simulate(loss_system(1000.0))
    ocd = stock_simulate(loss_system([100.0, 1000.0]))
    price(solved) = Dict(r.REGIONID => r.ROP for r in eachrow(solved.prices))
    flow(solved) = Dict(r.INTERCONNECTORID => r.MWFLOW for r in eachrow(solved.interconnectors))
    for k in 1:2
        @test stock_close(price(ocd.solved[k]), price(free.solved[k]); atol = 1.0e-5)
        @test stock_close(stock_dispatch(ocd.solved[k]), stock_dispatch(free.solved[k]); atol = 1.0e-5)
        @test stock_close(flow(ocd.solved[k]), flow(free.solved[k]); atol = 1.0e-5)
    end
end

@testset "a short FCAS requirement at the cap is re-run for energy and FCAS prices" begin
    # 60 MW of RAISE6SEC offered against 80 MW required in both steps.
    function solved(; kwargs...)
        sys = fcas_toy_system(; r6_req = [80.0, 80.0])
        return read_solved_interval(run_problem(sys, STOCK_STEPS; optimizer = STOCK_OPTIMIZER, kwargs...).results, sys)
    end
    plain, ocd = solved(; ocd_rerun = false), solved()
    r6(tables) = filter(:BIDTYPE => ==(BidType.RAISE6SEC), tables.fcas_prices).ROP
    @test all(>=(OCD_MPC), r6(plain))
    @test all(p -> 0.0 <= p < OCD_MPC, r6(ocd))
    @test ocd.dispatch.TOTALCLEARED ≈ plain.dispatch.TOTALCLEARED atol = TOY_TOLERANCE
end

@testset "a closed-loop interval keeps the fast-start mode of its dispatch through a re-run" begin
    # The mode and minutes each unit ends the interval in are auxiliary variables, which a re-run calculates again.
    function solved(; kwargs...)
        profile = AustralianElectricityMarkets.FastStartProfile((1.0, 1.0, 1.0, 10.0))
        sys = fcas_toy_system(; r6_req = [80.0, 80.0], alta_fast_start = profile, alta_mode = 0)
        out = run_problem(sys, STOCK_STEPS; problem = NEMClosedLoopDispatchProblem, optimizer = STOCK_OPTIMIZER, kwargs...)
        modes = map(("FastStartEndMode", "FastStartEndTime")) do variable
            frame = PSI.read_realized_aux_variable(out.results, "$(variable)__ThermalStandard")
            return sort(filter(:name => ==(TOY_CHEAP), frame), :DateTime).value
        end
        return (; modes, tables = read_solved_interval(out.results, sys))
    end
    plain, ocd = solved(; ocd_rerun = false), solved()
    r6(out) = filter(:BIDTYPE => ==(BidType.RAISE6SEC), out.tables.fcas_prices).ROP
    @test all(>=(OCD_MPC), r6(plain)) && all(<(OCD_MPC), r6(ocd))
    @test ocd.modes == plain.modes && first(ocd.modes) == [4.0, 4.0]
    @test ocd.tables.dispatch.TOTALCLEARED ≈ plain.tables.dispatch.TOTALCLEARED atol = TOY_TOLERANCE
end

@testset "a re-run that does not resolve the interval gives back the prices of the first solve" begin
    container = PSI.get_optimization_container(stock_standalone(ocd_system(), TOY_START; ocd_rerun = false).model)
    outcome = AEMS._DispatchOutcome(container)
    duals = PSI.get_duals(container)
    clear!() = foreach(values -> fill!(values.data, 0.0), Base.values(duals))
    clear!()
    AEMS._restore_dispatch!(container, outcome; prices = false)
    @test all(iszero(values.data) for values in Base.values(duals))
    AEMS._restore_dispatch!(container, outcome; prices = true)
    @test all(duals[key].data == values.data for (key, values) in outcome.duals)
    @test any(!iszero, duals[PSI.ConstraintKey(PSI.CopperPlateBalanceConstraint, PSY.Area)].data)
end

@testset "an energy price at the market floor price is a re-run condition" begin
    sys = ocd_system()
    model = stock_standalone(sys, TOY_START).model
    container = PSI.get_optimization_container(model)
    key = PSI.ConstraintKey(PSI.CopperPlateBalanceConstraint, PSY.Area)
    scale = PSY.get_base_power(sys) * interval_hours(TOY_RESOLUTION)
    PSI.get_duals(container)[key] .= AustralianElectricityMarkets.MARKET_PRICE_FLOOR * scale
    @test AEMS._ocd_priced(container, sys)
    PSI.get_duals(container)[key] .= (AustralianElectricityMarkets.MARKET_PRICE_FLOOR + 1.0) * scale
    @test !AEMS._ocd_priced(container, sys)
end
