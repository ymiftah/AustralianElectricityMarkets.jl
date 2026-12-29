# `RRP` of a solved run: the solved `ROP` capped, floored, administered and scaled between regions.

const SP_MPC = AustralianElectricityMarkets.financial_year_mpc(TOY_START)
# Area 1's 300 MW unit exports to area 2, whose load is above what it can receive in step 1 only. The losses are
# small enough to keep the average loss factor below its limit.
const SP_SYSTEM = nem_toy_system(
    [TOY_CHEAP => toy_unit(300.0, [(300.0, 20.0)]; initial = 100.0, ramp_up = 200.0)], 50.0; horizon = TOY_RESOLUTION,
    interchange = toy_interchange(;
        load_mw = [400.0, 100.0], demand_coefficient = 1.0e-4, share = 0.25, loss_constant = 1.02, loss_flow_coefficient = 1.0e-4,
    ),
)
const SP_RESULTS = run_problem(SP_SYSTEM, STOCK_STEPS; optimizer = STOCK_OPTIMIZER).results
sp_prices(; kwargs...) = Dict((r.SETTLEMENTDATE, r.REGIONID) => r for r in eachrow(read_solved_prices(SP_RESULTS, SP_SYSTEM; kwargs...)))

@testset "RRP is capped at the Market Price Cap and scaled in the exporting region" begin
    prices = sp_prices()
    t1, t2 = STOCK_STEPS
    solved = stock_at(read_solved_interval(SP_RESULTS, SP_SYSTEM), t1)
    flow, losses = only(solved.interconnectors.MWFLOW), only(solved.interconnectors.MWLOSSES)
    @test flow > 0 && losses > 0
    @test prices[(t1, "1")].ROP > SP_MPC && prices[(t1, "2")].ROP > SP_MPC
    @test prices[(t1, "2")].RRP == SP_MPC
    @test prices[(t1, "1")].RRP ≈ SP_MPC * (flow - 0.75 * losses) / (flow + 0.25 * losses) rtol = 1.0e-9
    # Step 2 solves inside the limits, so its prices are left alone.
    @test all(prices[(t2, area)].RRP == prices[(t2, area)].ROP for area in ("1", "2"))
    @test sp_prices(; market_price_cap = 1.0e4)[(t1, "2")].RRP == 1.0e4
end

@testset "an administered period caps the energy price of its region and interval" begin
    t1, t2 = STOCK_STEPS
    administered = DataFrame(SETTLEMENTDATE = [t1, t1], REGIONID = ["2", "1"], energy = [true, false], fcas = [true, true])
    prices = sp_prices(; administered)
    @test prices[(t1, "2")].RRP == administered_price_cap(t1) == 600.0
    @test 500.0 < prices[(t1, "1")].RRP < 600.0
    @test prices[(t2, "2")].RRP == prices[(t2, "2")].ROP
    empty_admin = DataFrame(SETTLEMENTDATE = DateTime[], REGIONID = String[], energy = Bool[], fcas = Bool[])
    @test AEMS._administered_pairs(empty_admin, :energy) isa Set{Tuple{DateTime, String}}
end

@testset "FCAS RRP is capped by the Market Price Cap and by an administered period" begin
    sys = fcas_toy_system(; r6_req = [80.0, 80.0])
    results = run_problem(sys, STOCK_STEPS; optimizer = STOCK_OPTIMIZER, ocd_rerun = false).results
    t1, t2 = STOCK_STEPS
    administered = DataFrame(SETTLEMENTDATE = [t2], REGIONID = ["1"], energy = [false], fcas = [true])
    r6 = Dict(
        r.SETTLEMENTDATE => (r.ROP, r.RRP) for r in eachrow(read_solved_fcas_prices(results, sys; administered, market_price_cap = 1.0e4))
            if r.BIDTYPE == BidType.RAISE6SEC
    )
    # The requirement is 15 MW short, at a violation price of one Market Price Cap.
    @test r6[t1] == (SP_MPC, 1.0e4)
    @test r6[t2] == (SP_MPC, 600.0)
    @test_throws NEMDispatchError AEMS._check_prices_finite(
        DataFrame(SETTLEMENTDATE = [t1], REGIONID = ["1"], BIDTYPE = [BidType.RAISE6SEC], ROP = [NaN]);
        label = "FCAS price",
    )
    # Non-finite duals stored in results must fail read_solved_fcas_prices with NEMDispatchError.
    standalone = stock_standalone(sys, t1; ocd_rerun = false)
    key = only(k for k in PSI.list_dual_keys(standalone.results) if PSY.IS.Optimization.get_entry_type(k) == AEMS.NEMConstraintLimit)
    bad_results = deepcopy(standalone.results)
    df_dual = bad_results.dual_values[key]
    for col in names(df_dual)
        eltype(df_dual[!, col]) <: AbstractFloat && (df_dual[!, col] .= NaN)
    end
    @test_throws NEMDispatchError read_solved_fcas_prices(bad_results, sys; resolution = TOY_RESOLUTION)
end

@testset "RRP is missing where no Market Price Cap is known" begin
    sys = nem_toy_system(
        [TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 50.0, ramp_up = 100.0)], 40.0;
        horizon = TOY_RESOLUTION, start = DateTime(2020, 1, 1),
    )
    @test isnothing(AustralianElectricityMarkets.published_market_price_cap(DateTime(2020, 1, 1)))
    out = stock_standalone(sys, DateTime(2020, 1, 1); market_price_cap = 1.0e4)
    @test all(ismissing, read_solved_prices(out.results, sys).RRP)
    given = read_solved_prices(out.results, sys; market_price_cap = 1.0e4)
    @test given.RRP == given.ROP && eltype(given.RRP) == Float64
end
