# `NEMInterconnectorLoss`, a `PSY.AreaInterchange` device formulation putting the loss curve from
# a `PSY.SupplementalAttribute`-attached `InterconnectorLossModel` (root package) into the
# from/to area power balance. Built against `augmented_pscb_system()`
# (`AustralianElectricityMarkets/test/integration/pscb_fixture.jl`), which `runtests.jl` loads.

using HiGHS
using DataFrames: subset, ByRow
using TimeSeries: TimeArray, timestamp
import PowerSimulations as PSI
import PowerSystems as PSY
const AEMS = AustralianElectricityMarketsSimulations

"""
    _loss_test_system(; loss_flow_coefficient, from_region_loss_share, breakpoints)

`augmented_pscb_system()` with area 2's own generation (`Solitude`, `SOLAR1`) disabled so its
demand is served only through `IC1`, its `PowerLoad`s' native (unknown-scale) forecast replaced
with a flat multiplier of `1.0` at every native timestamp - so area 2's total demand is exactly
`Σ get_max_active_power(load)`, hand-computable rather than dependent on
`5_bus_hydro_ed_sys`'s own demand profile - and `IC1` carrying a hand-built
[`InterconnectorLossModel`](@ref) (already per-unit of the system's base power - the same
convention `attach_interconnector_losses!` uses) instead of one read from a database, so the
expected loss is hand-computable too. Thermal floors are zeroed the same way
`template_helpers.jl`'s `_fix_thermal_floor!` does, so no minimum-load floor forces infeasible
dispatch.
"""
function _loss_test_system(;
        loss_flow_coefficient::Float64 = 0.0,
        from_region_loss_share::Float64 = 0.4,
        loss_constant::Float64 = 1.05,
        breakpoints::Vector{Float64} = [-100.0, 100.0],
        demand_coefficients::Dict{String, Float64} = Dict{String, Float64}(),
        pin_multiplier::Bool = true,
        priced_supply_only::Bool = false,
        loss_demand_scale::Union{Nothing, Float64} = nothing,
        negative_cost::Bool = false,
        mutate! = nothing,
        coefficients::Bool = true,
        second_breakpoints::Union{Nothing, Vector{Float64}} = nothing,
    )
    sys = augmented_pscb_system()
    for gen in PSY.get_components(PSY.ThermalStandard, sys)
        limits = PSY.get_active_power_limits(gen)
        PSY.set_active_power_limits!(gen, (min = 0.0, max = limits.max))
    end
    PSY.set_available!(PSY.get_component(PSY.ThermalStandard, sys, "Solitude"), false)
    PSY.set_available!(PSY.get_component(RenewableDispatch, sys, "SOLAR1"), false)
    # Zero-cost hydro makes every marginal price zero, so the LP is indifferent to how loss
    # segments fill; thermal units carry a positive cost.
    priced_supply_only && foreach(h -> PSY.set_available!(h, false), PSY.get_components(PSY.HydroDispatch, sys))

    if negative_cost
        # Surplus supply with negative cost drives the receiving region's price below zero.
        foreach(h -> PSY.set_available!(h, false), PSY.get_components(PSY.HydroDispatch, sys))
        for gen in PSY.get_components(PSY.ThermalStandard, sys)
            PSY.set_operation_cost!(
                gen,
                PSY.ThermalGenerationCost(;
                    variable = PSY.CostCurve(PSY.LinearCurve(-50.0)), fixed = 0.0,
                    start_up = 0.0, shut_down = 0.0,
                ),
            )
        end
    end

    for load in PSY.get_components(PSY.PowerLoad, sys)
        raw = PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power")
        stamps = timestamp(PSY.get_data(raw))
        data = TimeArray(stamps, ones(length(stamps)))
        # The DeterministicSingleTimeSeries view must go first: PSY refuses to remove a
        # SingleTimeSeries a DeterministicSingleTimeSeries view still depends on.
        PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries, load, "max_active_power")
        PSY.remove_time_series!(sys, PSY.SingleTimeSeries, load, "max_active_power")
        multiplier = pin_multiplier ? PSY.get_max_active_power : nothing
        PSY.add_time_series!(
            sys, load,
            PSY.SingleTimeSeries(; name = "max_active_power", data = data, scaling_factor_multiplier = multiplier),
        )
        PSY.add_time_series!(
            sys, load,
            PSY.SingleTimeSeries(;
                name = "loss_demand", data = TimeArray(stamps, fill(something(loss_demand_scale, 1.0), length(stamps))),
                scaling_factor_multiplier = multiplier,
            ),
        )
    end
    isnothing(mutate!) || mutate!(sys)

    base_power = PSY.get_base_power(sys)
    model = AEMS.InterconnectorLossModel(;
        interconnector = "IC1", from_region = "1", to_region = "2",
        from_region_loss_share = from_region_loss_share,
        loss_constant = loss_constant,
        loss_flow_coefficient = loss_flow_coefficient * base_power,
        demand_coefficients = Dict(k => v * base_power for (k, v) in demand_coefficients),
        breakpoints = breakpoints ./ base_power,
    )
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    PSY.add_supplemental_attribute!(sys, ic1, model)
    if !isnothing(second_breakpoints)
        # A second interconnector of the same pair, with a loss curve of another segment count.
        ic2 = PSY.AreaInterchange(;
            name = "IC2", available = true, active_power_flow = 0.0,
            from_area = PSY.get_from_area(ic1), to_area = PSY.get_to_area(ic1), flow_limits = (from_to = 100.0, to_from = 100.0),
        )
        PSY.add_component!(sys, ic2)
        PSY.add_supplemental_attribute!(
            sys, ic2,
            AEMS.InterconnectorLossModel(;
                interconnector = "IC2", from_region = "1", to_region = "2",
                from_region_loss_share = from_region_loss_share, loss_constant = loss_constant,
                loss_flow_coefficient = loss_flow_coefficient * base_power, demand_coefficients = Dict{String, Float64}(),
                breakpoints = second_breakpoints ./ base_power,
            ),
        )
    end
    coefficients && AustralianElectricityMarkets._set_loss_demand_coefficients!(sys)
    # Regenerate the DeterministicSingleTimeSeries views removed above, on the fixture's own hourly grid; PSI
    # finds no load parameter to add when no PowerLoad carries one.
    PSY.transform_single_time_series!(sys, Hour(2), Hour(1))
    return sys
end

"`_area_balance_template(sys)` (`template_helpers.jl`) with `IC1` under `NEMInterconnectorLoss`."
function _loss_template(sys)
    template = _area_balance_template(sys)
    PSI.set_device_model!(template, PSY.AreaInterchange, AEMS.NEMInterconnectorLoss)
    return template
end

# Builds and solves `sys` under `_loss_template(sys)` over two hours; returns the model and its results.
# Every solve must leave the solved loss on the loss curve at the solved flow.
function _solve_loss(sys)
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    res = PSI.OptimizationProblemResults(model)
    gaps = read_interconnector_loss_gaps(res, sys)
    @test !isempty(gaps) && all(abs(gap) < 1.0e-6 for gap in gaps.gap_mw)
    return model, res
end

# Adds `values` on `grid` as the `SingleTimeSeries` `name` of `ic`, replacing any earlier one, and returns its key.
function _add_key!(sys, ic, grid, name::AbstractString, values)
    # A transform leaves the series deterministic, which must go before its single-series origin.
    PSY.has_time_series(ic, PSY.DeterministicSingleTimeSeries, name) && PSY.remove_time_series!(sys, PSY.DeterministicSingleTimeSeries, ic, name)
    PSY.has_time_series(ic, PSY.SingleTimeSeries, name) && PSY.remove_time_series!(sys, PSY.SingleTimeSeries, ic, name)
    PSY.add_time_series!(sys, ic, PSY.SingleTimeSeries(; name, data = TimeArray(grid, values)))
    return only(k for k in PSY.IS.get_time_series_keys(ic) if k.name == name)
end

# Gives `ic` the per-interval flow limits `from_to` and `to_from` (MW) as its `NEMInterconnectorLimits`.
function _add_interconnector_limits!(sys, ic, grid, from_to, to_from)
    for old in PSY.get_supplemental_attributes(AustralianElectricityMarkets.NEMInterconnectorLimits, ic)
        PSY.remove_supplemental_attribute!(sys, ic, old)
    end
    limits = AustralianElectricityMarkets.NEMInterconnectorLimits(;
        from_to_limit = _add_key!(sys, ic, grid, AustralianElectricityMarkets.NEM_INTERCONNECTOR_SERIES.from_to_limit, fill(Float64(from_to), length(grid))),
        to_from_limit = _add_key!(sys, ic, grid, AustralianElectricityMarkets.NEM_INTERCONNECTOR_SERIES.to_from_limit, fill(Float64(to_from), length(grid))),
    )
    PSY.add_supplemental_attribute!(sys, ic, limits)
    return
end

@testset "missing/ambiguous InterconnectorLossModel throws" begin
    sys = augmented_pscb_system()
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    PSI.set_output_dir!(model, mktempdir())
    @test_throws r"IC1" PSI.build_impl!(model)
end

@testset "non-ascending segment slopes throw at construction" begin
    # A negative loss_flow_coefficient makes the quadratic concave: chord slopes descend.
    sys = _loss_test_system(; loss_flow_coefficient = -1.0e-3, breakpoints = [-100.0, 0.0, 100.0])
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    PSI.set_output_dir!(model, mktempdir())
    @test_throws r"concave" PSI.build_impl!(model)
end

@testset "hand-computed loss for a known flow and a linear (single-segment) loss model" begin
    # loss_flow_coefficient = 0.0 makes the quadratic degenerate to a straight line with slope
    # loss_constant - 1 everywhere, so the chord linearisation is exact off the breakpoints too -
    # the arithmetic below is closed-form, not just consistent with the LP's own segments.
    share = 0.4
    sys = _loss_test_system(; from_region_loss_share = share)
    model, res = _solve_loss(sys)
    flow_df = PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange")
    loss_df = PSI.read_variable(res, "InterconnectorLossVariable__AreaInterchange")
    t1 = minimum(flow_df.DateTime)
    flow = only(subset(flow_df, :DateTime => ByRow(==(t1)), :name => ByRow(==("IC1")))).value
    loss = only(subset(loss_df, :DateTime => ByRow(==(t1)), :name => ByRow(==("IC1")))).value

    # `flow` is the only nonzero source for area 2's demand (Solitude/SOLAR1 disabled), so at
    # optimum `flow == load2 + (1 - share) * loss` exactly (area 2's own balance equation), and
    # `loss == 0.05 * flow` exactly (linear loss factor, loss_constant = 1.05).
    @test loss ≈ 0.05 * flow atol = 1.0e-6
    # `_loss_test_system` pinned area 2's `"max_active_power"` multiplier to `1.0` at every
    # timestamp, so the dispatched demand is exactly the static rating - no time-series lookup
    # needed to reconstruct it. `PSI.build!` leaves `sys` in `UnitSystem.SYSTEM_BASE`, under
    # which `get_max_active_power` reads per-unit, not MW - read it back in `NATURAL_UNITS`.
    load2 = PSY.with_units_base(sys, "NATURAL_UNITS") do
        sum(
            PSY.get_max_active_power(l)
                for l in PSY.get_components(PSY.PowerLoad, sys)
                if PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "2"
        )
    end
    @test flow ≈ load2 + (1.0 - share) * loss atol = 1.0e-6

    container = PSI.get_optimization_container(model)
    @test !PSI.has_container_key(container, AEMS.InterconnectorLossSegmentFullVariable, PSY.AreaInterchange)
    @test all(
        all(abs.(PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, meta)).value) .< 1.0e-6)
            for meta in ("surplus", "deficit")
    )

    @testset "loss split balances the from-area: generation = load + flow + share * loss" begin
        # Every generator is on area 1 (Solitude/SOLAR1, area 2's own generation, are disabled),
        # so area 1's own balance equation pins its total generation directly - not a tautological
        # restatement of the split fractions, but a genuine physical balance check.
        thermal = PSI.read_variable(res, "ActivePowerVariable__ThermalStandard")
        hydro = PSI.read_variable(res, "ActivePowerVariable__HydroDispatch")
        gen1 = sum(subset(thermal, :DateTime => ByRow(==(t1))).value) +
            sum(subset(hydro, :DateTime => ByRow(==(t1))).value)
        load1 = PSY.with_units_base(sys, "NATURAL_UNITS") do
            sum(
                PSY.get_max_active_power(l)
                    for l in PSY.get_components(PSY.PowerLoad, sys)
                    if PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "1"
            )
        end
        @test gen1 ≈ load1 + flow + share * loss atol = 1.0e-6
    end
end

@testset "multi-segment quadratic curve fills segments cheapest-first" begin
    # A genuine quadratic (loss_flow_coefficient > 0) needs at least two segments to linearise,
    # and their chord slopes strictly ascend - cost minimisation (positive marginal generation
    # cost everywhere here) must fill the lower-slope segment fully before touching the next.
    sys = _loss_test_system(;
        loss_flow_coefficient = 2.0e-4, breakpoints = [-100.0, -25.0, 0.0, 25.0, 100.0],
        priced_supply_only = true,
    )
    model, res = _solve_loss(sys)
    flow_df = PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange")
    loss_df = PSI.read_variable(res, "InterconnectorLossVariable__AreaInterchange")
    comparison = innerjoin(
        select(flow_df, :DateTime, :name, :value => :flow),
        select(loss_df, :DateTime, :name, :value => :loss);
        on = [:DateTime, :name], validate = (true, true),
    )
    breakpoints = [-100.0, -25.0, 0.0, 25.0, 100.0]
    # Chord of 0.05 * flow + 0.0001 * flow^2 between the breakpoints around the flow, in natural MW.
    function chord(flow)
        segment = clamp(searchsortedlast(breakpoints, flow), 1, 4)
        lo, hi = breakpoints[segment:(segment + 1)]
        return 0.05 * flow + 0.0001 * ((lo + hi) * flow - lo * hi)
    end
    @test !isempty(comparison.loss) && isapprox(comparison.loss, chord.(comparison.flow); atol = 1.0e-6)
    seg_df = PSI.read_variable(res, "InterconnectorLossSegmentVariable__AreaInterchange")
    t1 = minimum(seg_df.DateTime)
    widths = [75.0, 25.0, 25.0, 75.0]  # breakpoints [-100,-25,0,25,100], segment widths in order
    rows = subset(seg_df, :DateTime => ByRow(==(t1)), :name => ByRow(==("IC1")))
    values_by_segment = Dict(parse(Int, r.name2) => r.value for r in eachrow(rows))
    segment_values = [values_by_segment[s] for s in 1:4]
    # Cheapest-first (contiguous fill from segment 1): every fully-used segment precedes any
    # partially- or un-used one - no segment is used while a strictly cheaper one sits idle.
    first_not_full = findfirst(i -> !isapprox(segment_values[i], widths[i]; atol = 1.0e-6), 1:4)
    @test !isnothing(first_not_full) && all(isapprox(segment_values[i], 0.0; atol = 1.0e-6) for i in (first_not_full + 1):4)
end

@testset "segment_order rows exist per interconnector boundary, so interconnectors of unequal segment counts leave no empty cells" begin
    # IC1 has four segments (three boundaries), IC2 two (one boundary).
    sys = _loss_test_system(;
        loss_flow_coefficient = 2.0e-4, breakpoints = [-100.0, -25.0, 0.0, 25.0, 100.0],
        second_breakpoints = [-100.0, 0.0, 100.0], priced_supply_only = true,
    )
    model, _ = _solve_loss(sys)
    container = PSI.get_optimization_container(model)
    for bound in ("ub", "lb")
        rows = PSI.get_constraint(container, AEMS.InterconnectorLossConstraint(), PSY.AreaInterchange, "segment_order|$bound")
        @test sort(collect(axes(rows, 1))) == sort(["IC1|1", "IC1|2", "IC1|3", "IC2|1"])
        # Every cell of the dense container is assigned, so a dense traversal (duals, readers) cannot hit an undefined reference.
        @test all(idx -> isassigned(rows.data, idx), eachindex(rows.data))
        @test all(c -> c isa PSI.JuMP.ConstraintRef, rows.data)
    end
    # PSI reads the duals of a constraint type over its whole container; this raised UndefRefError on a ragged one.
    template = _loss_template(sys)
    PSI.set_device_model!(
        template, PSI.DeviceModel(PSY.AreaInterchange, AEMS.NEMInterconnectorLoss; duals = [AEMS.InterconnectorLossConstraint]),
    )
    dual_model = _decision_model(template, sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(dual_model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(dual_model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    @test !isempty(PSI.read_duals(PSI.get_optimization_container(dual_model)))
end

@testset "negative weighted price cannot burn energy on out-of-order segments" begin
    # Negative-cost supply makes extra loss profitable, so only the segment encoding keeps
    # the solved loss on the curve at the solved flow.
    sys = _loss_test_system(;
        loss_flow_coefficient = 2.0e-4, breakpoints = [-100.0, -25.0, 0.0, 25.0, 100.0],
        negative_cost = true,
    )
    model, res = _solve_loss(sys)
    prices = PSI.read_dual(res, PSI.CopperPlateBalanceConstraint, PSY.Area)
    price = Dict((r.name, r.DateTime) => r.value for r in eachrow(prices))
    share = 0.4
    @test all(share * price[("1", stamp)] + (1 - share) * price[("2", stamp)] < 0.0 for stamp in unique(prices.DateTime))
    @test PSI.is_milp(PSI.get_optimization_container(model))
end

@testset "per-interval flow-limit series bound the flow as a fraction of the static limit" begin
    # `negative` makes area 1 the deficient side (its loads tripled, area 2's supply restored), so
    # the flow runs to-from-negative and the from_to series is the one that binds.
    function solved_flow(; negative::Bool, from_to_static, to_from_static, from_to_ratio, to_from_ratio)
        sys = _loss_test_system()
        if negative
            PSY.set_available!(PSY.get_component(PSY.ThermalStandard, sys, "Solitude"), true)
            PSY.set_available!(PSY.get_component(RenewableDispatch, sys, "SOLAR1"), true)
            for load in PSY.get_components(l -> PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "1", PSY.PowerLoad, sys)
                PSY.set_max_active_power!(load, 3 * PSY.get_max_active_power(load))
            end
        end
        ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
        PSY.with_units_base(sys, "NATURAL_UNITS") do
            PSY.set_flow_limits!(ic1, (from_to = from_to_static, to_from = to_from_static))
        end
        load = first(PSY.get_components(PSY.PowerLoad, sys))
        grid = collect(timestamp(PSY.get_data(PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power"))))
        _add_interconnector_limits!(sys, ic1, grid, from_to_ratio * from_to_static, to_from_ratio * to_from_static)
        PSY.transform_single_time_series!(sys, Hour(2), Hour(1))
        model, res = _solve_loss(sys)
        flow_df = PSI.read_variable(PSI.OptimizationProblemResults(model), "FlowActivePowerVariable__AreaInterchange")
        return flow_df.value[argmax(abs.(flow_df.value))]
    end
    wide = 1.0e4
    positive = solved_flow(; negative = false, from_to_static = wide, to_from_static = wide, from_to_ratio = 1.0, to_from_ratio = 1.0)
    @test positive > 0
    # Asymmetric statics (to_from 10x from_to): halving the to_from limit caps the positive flow.
    capped = solved_flow(;
        negative = false, from_to_static = wide / 10, to_from_static = wide,
        from_to_ratio = 1.0, to_from_ratio = 0.5 * positive / wide,
    )
    @test capped ≈ 0.5 * positive atol = 1.0e-4

    negative = solved_flow(; negative = true, from_to_static = wide, to_from_static = wide, from_to_ratio = 1.0, to_from_ratio = 1.0)
    @test negative < 0
    # Asymmetric statics (from_to 10x to_from): the from_to series caps the negative flow, and a
    # swapped from_to/to_from convention would leave it free.
    capped_negative = solved_flow(;
        negative = true, from_to_static = wide, to_from_static = wide / 10,
        from_to_ratio = 0.5 * abs(negative) / wide, to_from_ratio = 1.0,
    )
    @test capped_negative ≈ 0.5 * negative atol = 1.0e-4
end

@testset "conflicting flow limits are violated at 1150 x the Market Price Cap" begin
    # Flow >= 10 MW (from-to limit of -10) against flow <= 5 MW: infeasible as hard rows. Both
    # rows are elastic, so the 5 MW gap is split between the two slacks at the item 5 penalty.
    sys = _loss_test_system()
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    PSY.set_flow_limits!(ic1, (from_to = -10.0, to_from = 5.0))
    model, res = _solve_loss(sys)
    surplus = PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, "surplus"))
    deficit = PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, "deficit"))
    @test all(isapprox.(surplus.value .+ deficit.value, 5.0; atol = 1.0e-6))

    container = PSI.get_optimization_container(model)
    slack = PSI.get_variable(container, AEMS.InterconnectorFlowSlack(), PSY.AreaInterchange, "surplus")["IC1", 1]
    mpc = AEMS._container_market_price_cap(container, PSI.get_initial_time(container))
    expected = PSY.get_base_power(sys) *
        AEMS.interval_cost_coefficient(AustralianElectricityMarkets.INTERCONNECTOR_FLOW_CVP_FACTOR * mpc, PSI.get_resolution(container))
    @test PSI.JuMP.objective_function(PSI.get_jump_model(container)).terms[slack] ≈ expected
end

@testset "the area balance (150) breaks before a binding flow limit (1150)" begin
    # Area 2 is served only through IC1, capped at 5 MW: the rest of its demand is left unserved
    # at 150 x MPC instead of violating the flow limit at 1150 x MPC.
    sys = _loss_test_system()
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    PSY.set_flow_limits!(ic1, (from_to = 100.0, to_from = 5.0))
    model, res = _solve_loss(sys)
    @test all(abs.(PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, "surplus")).value) .< 1.0e-6)
    @test all(isapprox.(PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange").value, 5.0; atol = 1.0e-6))
    unserved = PSI.read_variable(res, PSI.VariableKey(AEMS.AreaBalanceSlack, PSY.Area, AEMS.AREA_BALANCE_DEFICIT))
    @test sum(unserved.value) > 0

    # The balance slack is priced at 150 x MPC and the flow slack at 1150 x MPC, so the balance slack is cheaper.
    container = PSI.get_optimization_container(model)
    mpc = AEMS._container_market_price_cap(container, PSI.get_initial_time(container))
    terms = PSI.JuMP.objective_function(PSI.get_jump_model(container)).terms
    balance = PSI.get_variable(container, AEMS.AreaBalanceSlack(), PSY.Area, AEMS.AREA_BALANCE_DEFICIT)["2", 1]
    flow = PSI.get_variable(container, AEMS.InterconnectorFlowSlack(), PSY.AreaInterchange, "surplus")["IC1", 1]
    @test terms[balance] ≈
        PSY.get_base_power(sys) * AEMS.interval_cost_coefficient(AustralianElectricityMarkets.AREA_BALANCE_CVP_FACTOR, PSI.get_resolution(container)) * mpc
    @test terms[balance] < terms[flow]
end

@testset "conflicting per-interval flow-limit series are violated on the parameter rows" begin
    # Static limits of 100 MW both ways, scaled by series: a to-from ratio of 0.05 caps the flow
    # at 5 MW and a from-to ratio of -0.1 floors it at 10 MW. The parameter rows relax by 5 MW.
    sys = _loss_test_system()
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    PSY.with_units_base(sys, "NATURAL_UNITS") do
        PSY.set_flow_limits!(ic1, (from_to = 100.0, to_from = 100.0))
    end
    load = first(PSY.get_components(PSY.PowerLoad, sys))
    grid = collect(timestamp(PSY.get_data(PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power"))))
    _add_interconnector_limits!(sys, ic1, grid, -10.0, 5.0)
    PSY.transform_single_time_series!(sys, Hour(2), Hour(1))
    model, res = _solve_loss(sys)
    surplus = PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, "surplus"))
    deficit = PSI.read_variable(res, PSI.VariableKey(AEMS.InterconnectorFlowSlack, PSY.AreaInterchange, "deficit"))
    @test all(isapprox.(surplus.value .+ deficit.value, 5.0; atol = 1.0e-4))
end

@testset "scaling_factor_multiplier demand and nonzero demand_coefficients: LP loss matches the curve" begin
    # Regression for the double-scaling bug: area loads carry a real scaling_factor_multiplier
    # (PSY.get_max_active_power), and the loss model's demand_coefficients are nonzero, so
    # get_time_series_values's own scaling must not be re-applied inside _area_demand.
    sys = _loss_test_system(;
        demand_coefficients = Dict("1" => 1.0e-4, "2" => -2.0e-4), pin_multiplier = true,
    )
    _solve_loss(sys)  # the loss-curve property of `_solve_loss` is the check
end

@testset "a build without the loss demand coefficient series fails, naming nem_system" begin
    sys = _loss_test_system(; demand_coefficients = Dict("2" => 1.0e-4), coefficients = false)
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    folder = mktempdir()
    @test PSI.build!(model; output_dir = folder) == PSI.ModelBuildStatus.FAILED
    @test any(f -> occursin("nem_system", read(f, String)), readdir(folder; join = true))
end

@testset "the demand term is the flow's coefficient and follows the available loads" begin
    # A linear loss curve makes this a closed-form check independent of interpolation.
    area2_loads(sys) = collect(
        PSY.get_components(l -> PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "2", PSY.PowerLoad, sys),
    )
    for disable_load in (false, true)
        function mutate!(sys)
            disable_load && PSY.set_available!(first(area2_loads(sys)), false)
            return
        end
        sys = _loss_test_system(; demand_coefficients = Dict("2" => 1.0e-4), mutate! = mutate!)
        expected_demand = sum(
            PSY.get_max_active_power(l) for l in area2_loads(sys) if PSY.get_available(l); init = 0.0,
        )
        k = 1.0e-4 * expected_demand
        ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
        @test all(isapprox.(PSY.get_time_series_values(PSY.SingleTimeSeries, ic1, "loss_demand_coefficient"), k))
        model, res = _solve_loss(sys)
        container = PSI.get_optimization_container(model)
        flow_df = PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange")
        loss_df = PSI.read_variable(res, "InterconnectorLossVariable__AreaInterchange")
        slope = 0.05 + k
        definitions = PSI.get_constraint(container, AEMS.InterconnectorLossConstraint(), PSY.AreaInterchange, "loss_definition")
        segments = PSI.get_variable(container, AEMS.InterconnectorLossSegmentVariable(), PSY.AreaInterchange)
        flows = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
        stamps = sort(unique(flow_df.DateTime))
        # Segment slopes are those at zero demand; the demand term multiplies the flow.
        @test [PSI.JuMP.normalized_coefficient(definitions["IC1", t], segments["IC1", "1", t]) for t in eachindex(stamps)] ≈ fill(-0.05, length(stamps))
        @test [PSI.JuMP.normalized_coefficient(definitions["IC1", t], flows["IC1", t]) for t in eachindex(stamps)] ≈ fill(-k, length(stamps))
        at(df) = [only(subset(df, :DateTime => ByRow(==(stamp)), :name => ByRow(==("IC1")))).value for stamp in stamps]
        flow, loss = at(flow_df), at(loss_df)
        @test flow ≈ fill(expected_demand / (1.0 - 0.6 * slope), length(stamps)) atol = 1.0e-6
        @test loss ≈ slope .* flow atol = 1.0e-6
    end
end

@testset "loss equations use the loss_demand series when a load carries one" begin
    # `loss_demand` is 1.5x the dispatch `max_active_power` series: the demand term must follow it.
    sys = _loss_test_system(;
        demand_coefficients = Dict("2" => 1.0e-4), loss_demand_scale = 1.5,
    )
    area2_loads = [
        l for l in PSY.get_components(PSY.PowerLoad, sys)
            if PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "2"
    ]
    rating = PSY.with_units_base(() -> sum(PSY.get_max_active_power.(area2_loads)), sys, "NATURAL_UNITS")
    k = 1.0e-4 * 1.5 * rating
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    @test all(isapprox.(PSY.get_time_series_values(PSY.SingleTimeSeries, ic1, "loss_demand_coefficient"), k))
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    container = PSI.get_optimization_container(model)
    definitions = PSI.get_constraint(container, AEMS.InterconnectorLossConstraint(), PSY.AreaInterchange, "loss_definition")
    flows = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
    @test [PSI.JuMP.normalized_coefficient(definitions["IC1", t], flows["IC1", t]) for t in 1:2] ≈ [-k, -k]
end

@testset "NEMInterconnectorLoss rejects network models other than AreaBalancePowerModel" begin
    sys = _loss_test_system()
    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.AreaPTDFPowerModel; use_slacks = false))
    PSI.set_device_model!(template, PSY.AreaInterchange, AEMS.NEMInterconnectorLoss)
    model = _decision_model(template, sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.FAILED
end

@testset "a model built with rebuild_model = true refuses the coefficient parameters with an ArgumentError" begin
    sys = _loss_test_system()
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2), rebuild_model = true)
    PSI.set_output_dir!(model, mktempdir())
    err = _caught(() -> PSI.build_impl!(model))
    @test err isa ArgumentError
    @test occursin("LossDemandCoefficientParameter", err.msg) && occursin("rebuild_model = true", err.msg)
end

@testset "no available AreaInterchange builds without loss variables" begin
    sys = _loss_test_system()
    foreach(d -> PSY.set_available!(d, false), PSY.get_components(PSY.AreaInterchange, sys))
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    container = PSI.get_optimization_container(model)
    @test !PSI.has_container_key(container, AEMS.InterconnectorLossVariable, PSY.AreaInterchange)
end

# Operating-input helper for MNSP regressions; values use the setter's natural MW/MW-min units. Replaces the
# operating keys of the link bids and the observed flow of an interchange that already has offers.
function _mnsp_operating_series!(sys; initial = 0.0, up = 1000.0, down = 1000.0, fixed_forward = nothing, fixed_reverse = nothing)
    ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    load = first(PSY.get_components(PSY.PowerLoad, sys))
    stamps = collect(timestamp(PSY.get_data(PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power"))))
    names = AustralianElectricityMarkets.NEM_MNSP_SERIES
    for old in PSY.get_supplemental_attributes(AustralianElectricityMarkets.NEMMNSPObservedState, ic)
        PSY.remove_supplemental_attribute!(sys, ic, old)
    end
    PSY.add_supplemental_attribute!(
        sys, ic,
        AustralianElectricityMarkets.NEMMNSPObservedState(;
            initial_flow = _add_key!(sys, ic, stamps, names.initial_flow, fill(Float64(initial), length(stamps))),
        ),
    )
    for (dir, direction, ramp, fixed) in (
            ("forward", AustralianElectricityMarkets.MNSPDirection.FORWARD, up, fixed_forward),
            ("reverse", AustralianElectricityMarkets.MNSPDirection.REVERSE, down, fixed_reverse),
        )
        bid = only(b for b in PSY.get_supplemental_attributes(AustralianElectricityMarkets.NEMMNSPBid, ic) if b.direction == direction)
        PSY.remove_supplemental_attribute!(sys, ic, bid)
        PSY.add_supplemental_attribute!(
            sys, ic,
            AustralianElectricityMarkets.NEMMNSPBid(;
                direction,
                offer_curves = bid.offer_curves,
                band_prices = bid.band_prices,
                max_avail = bid.max_avail,
                ramp_up = _add_key!(sys, ic, stamps, getproperty(names, Symbol(dir, "_ramp_rate")), fill(Float64(ramp), length(stamps))),
                fixed_load = _add_key!(
                    sys, ic, stamps, getproperty(names, Symbol(dir, "_fixed_load")),
                    fill(isnothing(fixed) ? NaN : Float64(fixed), length(stamps)),
                ),
            ),
        )
    end
    return ic
end

"""
    _attach_mnsp_offers!(sys; forward, reverse, forward_tlfs = (1.0, 1.0), reverse_tlfs = (1.0, 1.0), operating = (;))

Gives `IC1` (area `"1"` to `"2"`) an MNSP offer per link and re-transforms the system's series.
`forward` and `reverse` are `(max_avail_mw, [(band_mw, price), ...])`, constant over the loads' series.
`operating` holds the keywords of `_mnsp_operating_series!`, applied before the derived fixed loading is written.
"""
function _attach_mnsp_offers!(
        sys; forward, reverse, forward_tlfs = (1.0, 1.0), reverse_tlfs = (1.0, 1.0), operating = (;),
    )
    ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    load = first(PSY.get_components(PSY.PowerLoad, sys))
    grid = collect(timestamp(PSY.get_data(PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power"))))
    offer_curve(bands) = PSY.PiecewiseStepData([0.0; cumsum(Float64[b[1] for b in bands])], Float64[b[2] for b in bands])
    for (dir, (max_avail, bands), tlfs) in (
            ("forward", forward, forward_tlfs), ("reverse", reverse, reverse_tlfs),
        )
        curve = offer_curve(bands)
        offers = fill(curve, length(grid))
        direction = dir == "forward" ? AustralianElectricityMarkets.MNSPDirection.FORWARD : AustralianElectricityMarkets.MNSPDirection.REVERSE
        names = AustralianElectricityMarkets.NEM_MNSP_SERIES
        for old in PSY.get_supplemental_attributes(AustralianElectricityMarkets.NEMMNSPBid, ic)
            old.direction == direction && PSY.remove_supplemental_attribute!(sys, ic, old)
        end
        for old in PSY.get_supplemental_attributes(AustralianElectricityMarkets.NEMMNSPLink, ic)
            old.direction == direction && PSY.remove_supplemental_attribute!(sys, ic, old)
        end
        PSY.add_supplemental_attribute!(
            sys, ic,
            AustralianElectricityMarkets.NEMMNSPLink(;
                direction, link_id = "TEST_$dir", from_region_tlf = tlfs[1], to_region_tlf = tlfs[2],
                lhs_factor = 1.0, max_capacity = 1000.0,
            ),
        )
        PSY.add_supplemental_attribute!(
            sys, ic,
            AustralianElectricityMarkets.NEMMNSPBid(;
                direction,
                offer_curves = _add_key!(sys, ic, grid, getproperty(names, Symbol(dir, "_offer")), offers),
                band_prices = AustralianElectricityMarkets._day_band_prices(offers, "IC1 $dir"),
                max_avail = _add_key!(sys, ic, grid, getproperty(names, Symbol(dir, "_max_avail")), fill(Float64(max_avail), length(grid))),
                ramp_up = _add_key!(sys, ic, grid, getproperty(names, Symbol(dir, "_ramp_rate")), fill(1000.0, length(grid))),
                fixed_load = _add_key!(sys, ic, grid, getproperty(names, Symbol(dir, "_fixed_load")), fill(NaN, length(grid))),
            ),
        )
    end
    _mnsp_operating_series!(sys; operating...)
    AustralianElectricityMarkets._set_mnsp_fixed_loads!(sys)
    PSY.transform_single_time_series!(sys, Hour(2), Hour(1))
    return ic
end

"Solves `sys` under the loss template and returns `(flow, forward, reverse, slack)` at the first timestep, in MW."
function _solve_mnsp(sys; zero_flow::Bool = false)
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    if zero_flow  # a zero-flow generic constraint on the interconnector's net flow
        container = PSI.get_optimization_container(model)
        flow_var = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
        for t in PSI.get_time_steps(container)
            PSI.JuMP.@constraint(PSI.get_jump_model(container), flow_var["IC1", t] == 0.0)
        end
    end
    PSI.solve!(model)
    @test PSI.get_run_status(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    res = PSI.OptimizationProblemResults(model)
    first_value(df) = begin
        t1 = minimum(df.DateTime)
        sum(subset(df, :DateTime => ByRow(==(t1))).value)
    end
    flow = first_value(PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange"))
    duals = PSI.read_dual(res, PSI.CopperPlateBalanceConstraint, PSY.Area)
    t_first = minimum(duals.DateTime)
    dual(area) = only(subset(duals, :DateTime => ByRow(==(t_first)), :name => ByRow(==(area)))).value
    PSI.has_container_key(PSI.get_optimization_container(model), MNSPLinkFlowVariable, PSY.AreaInterchange) ||
        return (flow = flow, forward = missing, reverse = missing, dual1 = dual("1"), dual2 = dual("2"))
    links = PSI.read_variable(res, "MNSPLinkFlowVariable__AreaInterchange")
    t1 = minimum(links.DateTime)
    link(dir) = only(subset(links, :DateTime => ByRow(==(t1)), :name2 => ByRow(==(dir)))).value
    # The two links never circulate: at most one carries flow.
    @test min(link("forward"), link("reverse")) ≈ 0.0 atol = 1.0e-6
    return (flow = flow, forward = link("forward"), reverse = link("reverse"), dual1 = dual("1"), dual2 = dual("2"))
end

@testset "_check_mnsp_offers requires complete inputs for an MNSP or a partial offer set" begin
    sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
    ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    @test !AEMS._has_mnsp_offers(ic)  # no offers and not an MNSP: the free-flow model
    @test isnothing(AEMS._check_mnsp_offers(ic))

    registration = AustralianElectricityMarkets.NEMInterconnectorRegistration(; kind = AustralianElectricityMarkets.InterconnectorKind.MNSP)
    PSY.add_supplemental_attribute!(sys, ic, registration)
    @test !AEMS._has_mnsp_offers(ic)
    @test_throws r"is an MNSP with incomplete directional offer inputs" AEMS._check_mnsp_offers(ic)
    PSY.remove_supplemental_attribute!(sys, ic, registration)

    partial = _loss_test_system(;
        breakpoints = [-1000.0, 1000.0], mutate! = sys -> begin
            ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
            load = first(PSY.get_components(PSY.PowerLoad, sys))
            grid = collect(timestamp(PSY.get_data(PSY.get_time_series(PSY.SingleTimeSeries, load, "max_active_power"))))
            PSY.add_supplemental_attribute!(
                sys, ic,
                AustralianElectricityMarkets.NEMMNSPBid(;
                    direction = AustralianElectricityMarkets.MNSPDirection.FORWARD,
                    offer_curves = PSY.PiecewiseStepData([0.0, 10.0], [1.0]),
                    max_avail = _add_key!(sys, ic, grid, AustralianElectricityMarkets.NEM_MNSP_SERIES.forward_max_avail, fill(10.0, length(grid))),
                    ramp_up = 1.0,
                ),
            )
        end
    )
    @test_throws r"incomplete directional offer inputs" AEMS._check_mnsp_offers(PSY.get_component(PSY.AreaInterchange, partial, "IC1"))
end

@testset "MNSP band prices are typed day-constants in the invariant objective expression" begin
    sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
    _attach_mnsp_offers!(
        sys; forward = (500.0, [(200.0, 10.0), (300.0, 25.0)]), reverse = (500.0, [(500.0, 10.0)]),
    )
    ic = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    @test AEMS.mnsp_bid(ic, "forward").band_prices == (10.0, 25.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    model = _decision_model(_loss_template(sys), sys; optimizer = HiGHS.Optimizer, horizon = Hour(2))
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    container = PSI.get_optimization_container(model)
    @test !PSI.get_objective_expression(container).has_variant_contributors
    scale = PSI.get_base_power(container) * AEMS.interval_hours(PSI.get_resolution(container))
    invariant = PSI.get_invariant_terms(PSI.get_objective_expression(container))
    for (dir, expected) in (("forward", [10.0, 25.0]), ("reverse", [10.0, 0.0]))
        bands = PSI.get_variable(container, AEMS.MNSPLinkBandVariable(), PSY.AreaInterchange, dir)
        labels = axes(bands)[2]
        prices = [b <= length(expected) ? expected[b] : 0.0 for b in eachindex(labels)]
        @test [PSI.JuMP.coefficient(invariant, bands["IC1", label, t]) for label in labels, t in 1:2] == scale .* [prices prices]
    end
    # Each link band's width bound is a registered row, so PSI duals and conflict reports see it.
    rows = PSI.get_constraint(container, AEMS.OfferBandWidthConstraint(), PSY.AreaInterchange, "mnsp")
    bands = PSI.get_variable(container, AEMS.MNSPLinkBandVariable(), PSY.AreaInterchange, "forward")
    @test axes(rows) == (["IC1"], ["forward", "reverse"], axes(bands, 2), 1:2)
    @test all(c -> c isa PSI.JuMP.ConstraintRef, rows.data)
    @test bands["IC1", "1", 1] in keys(PSI.JuMP.constraint_object(rows["IC1", "forward", "1", 1]).func.terms)
end

@testset "MNSP link offers bound and price the interconnector flow" begin
    free_sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
    free = _solve_mnsp(free_sys)
    load2 = PSY.with_units_base(free_sys, "NATURAL_UNITS") do
        sum(
            PSY.get_max_active_power(l) for l in PSY.get_components(PSY.PowerLoad, free_sys)
                if PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "2"
        )
    end
    @test ismissing(free.forward)  # no offers: no link variables, the free-flow model
    @test free.flow > 40.0  # free-flow baseline: area 2's demand is served through IC1

    @testset "flow is limited by the link's MAXAVAIL" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        _attach_mnsp_offers!(sys; forward = (30.0, [(100.0, 10.0)]), reverse = (30.0, [(100.0, 10.0)]))
        out = _solve_mnsp(sys)
        @test out.flow ≈ 30.0 atol = 1.0e-6
        @test out.forward ≈ 30.0 atol = 1.0e-6
    end

    @testset "flow follows the offered bands when availability exceeds demand" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        _attach_mnsp_offers!(sys; forward = (500.0, [(500.0, 10.0)]), reverse = (500.0, [(500.0, 10.0)]))
        out = _solve_mnsp(sys)
        @test out.flow ≈ load2 atol = 1.0e-6
        @test out.forward ≈ out.flow atol = 1.0e-6
    end

    @testset "a dear offer loses to area 2's own unit" begin
        # Solitude is available again; the link only covers what it cannot.
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        PSY.set_available!(PSY.get_component(PSY.ThermalStandard, sys, "Solitude"), true)
        _attach_mnsp_offers!(sys; forward = (500.0, [(500.0, 5000.0)]), reverse = (500.0, [(500.0, 5000.0)]))
        out = _solve_mnsp(sys)
        @test out.flow < 0.5 * free.flow
    end

    @testset "a reverse-only offer cannot export into area 2" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        _attach_mnsp_offers!(sys; forward = (0.0, [(100.0, 10.0)]), reverse = (500.0, [(500.0, 10.0)]))
        out = _solve_mnsp(sys)
        @test out.flow ≈ 0.0 atol = 1.0e-6
        @test out.forward ≈ 0.0 atol = 1.0e-6
    end

    @testset "negative offers on both links do not circulate" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        _attach_mnsp_offers!(sys; forward = (500.0, [(500.0, -50.0)]), reverse = (500.0, [(500.0, -50.0)]))
        out = _solve_mnsp(sys)
        @test out.flow ≈ load2 atol = 1.0e-6
        @test isfinite(out.dual1) && isfinite(out.dual2)
    end
    @testset "link loss factors scale the delivered MW and the dispatch condition holds" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        _attach_mnsp_offers!(
            sys; forward = (500.0, [(500.0, 10.0)]), reverse = (500.0, [(500.0, 10.0)]),
            forward_tlfs = (1.0, 0.9907), reverse_tlfs = (0.9907, 1.0),
        )
        out = _solve_mnsp(sys)
        @test out.forward * 0.9907 ≈ load2 atol = 1.0e-6
        # Receiving-end flow delivers q * to_tlf; the sender supplies q plus DC losses.
        marginal = 0.9907 * out.dual2 - 1.05 * out.dual1
        @test marginal ≈ PSY.get_base_power(sys) * 10.0 rtol = 1.0e-6
    end

    @testset "DC losses follow the sending end in either direction" begin
        for reverse in (false, true)
            sys = _loss_test_system(;
                loss_constant = 1.0, loss_flow_coefficient = 0.0001,
                breakpoints = [-1000.0, 0.0, 1000.0], priced_supply_only = true,
            )
            ic = _attach_mnsp_offers!(
                sys; forward = (500.0, [(500.0, 10.0)]), reverse = (500.0, [(500.0, 10.0)]),
                forward_tlfs = (1.1, 0.9), reverse_tlfs = (1.1, 0.9),
            )
            if reverse
                from, to = PSY.get_from_area(ic), PSY.get_to_area(ic)
                PSY.set_from_area!(ic, to)
                PSY.set_to_area!(ic, from)
            end
            out = _solve_mnsp(sys)
            @test out.flow ≈ (reverse ? -1 : 1) * load2 / 0.9 atol = 1.0e-6
            # On either side of zero, the chord loss is 0.05 times the magnitude of flow.
            marginal = 0.9 * out.dual2 - 1.1 * 1.05 * out.dual1
            @test marginal ≈ PSY.get_base_power(sys) * 10.0 rtol = 1.0e-6
        end
    end

    @testset "a zero net flow zeroes both links even when circulation would create energy" begin
        sys = _loss_test_system(; breakpoints = [-1000.0, 1000.0])
        # Reverse link with to_tlf > from_tlf: circulating both links delivers free energy at both ends.
        _attach_mnsp_offers!(
            sys; forward = (500.0, [(500.0, 0.01)]), reverse = (500.0, [(500.0, 0.01)]),
            forward_tlfs = (1.0, 1.0), reverse_tlfs = (0.9, 1.1),
        )
        out = _solve_mnsp(sys; zero_flow = true)
        @test out.forward ≈ 0.0 atol = 1.0e-6
        @test out.reverse ≈ 0.0 atol = 1.0e-6
    end
end

@testset "zero-referenced quadratic losses solve without a gap" begin
    # This range crosses zero without placing a breakpoint there. The analytical offset is
    # hand-computed from the chord endpoints; demand affects its linear term only.
    breakpoints = [-1000.0, 1000.0]
    b = 0.00017965
    sys = _loss_test_system(;
        loss_constant = 1.0, loss_flow_coefficient = b,
        demand_coefficients = Dict("2" => 0.0003), breakpoints = breakpoints,
        priced_supply_only = true,
    )
    model, res = _solve_loss(sys)
    flow_df = PSI.read_variable(res, "FlowActivePowerVariable__AreaInterchange")
    loss_df = PSI.read_variable(res, "InterconnectorLossVariable__AreaInterchange")
    flow = flow_df.value[findfirst(==("IC1"), flow_df.name)]
    loss = loss_df.value[findfirst(==("IC1"), loss_df.name)]
    @test flow > 0
    demand2 = PSY.with_units_base(sys, "NATURAL_UNITS") do
        sum(
            PSY.get_max_active_power(l) for l in PSY.get_components(PSY.PowerLoad, sys)
                if PSY.get_name(PSY.get_area(PSY.get_bus(l))) == "2"
        )
    end
    # Symmetric endpoints cancel the quadratic chord slope after zero normalization.
    expected = 0.0003 * demand2 * flow
    @test loss ≈ expected atol = 1.0e-5
end

@testset "a skipped interval reads the loss coefficient of its own stamp" begin
    # Area 2's loss demand ramps with the stamp, so each interval has its own demand coefficient.
    function ramp!(sys)
        for load in PSY.get_components(PSY.PowerLoad, sys)
            stamps = PSY.get_time_series_timestamps(PSY.SingleTimeSeries, load, "loss_demand")
            values = [1.0 + i / 10 for i in eachindex(stamps)]
            PSY.remove_time_series!(sys, PSY.SingleTimeSeries, load, "loss_demand")
            PSY.add_time_series!(
                sys, load,
                PSY.SingleTimeSeries(;
                    name = "loss_demand", data = TimeArray(stamps, values),
                    scaling_factor_multiplier = PSY.get_max_active_power,
                ),
            )
        end
        return
    end
    sys = _loss_test_system(;
        loss_flow_coefficient = 2.0e-4, breakpoints = [-100.0, -25.0, 0.0, 25.0, 100.0],
        demand_coefficients = Dict("2" => 1.0e-4), mutate! = ramp!,
    )
    ic1 = PSY.get_component(PSY.AreaInterchange, sys, "IC1")
    all_stamps = collect(PSY.get_time_series_timestamps(PSY.SingleTimeSeries, ic1, "loss_demand_coefficient"))
    @test length(all_stamps) >= 4
    frame(stamps, value) = DataFrame(
        name = fill("IC1", length(stamps)), DateTime = collect(stamps), value = fill(value, length(stamps)),
    )
    full, _ = AEMS._interconnector_loss_rows(sys, frame(all_stamps, 50.0), frame(all_stamps, 1.0))
    kept = all_stamps[[1, 2, 4]]
    gapped, _ = AEMS._interconnector_loss_rows(sys, frame(kept, 50.0), frame(kept, 1.0))
    curve(rows, stamp) = only(rows.curve_loss_mw[rows.DateTime .== stamp])
    # The coefficients differ between the skipped and the kept stamps, so the check can tell them apart.
    @test curve(full, all_stamps[3]) != curve(full, all_stamps[4])
    @test gapped.DateTime == kept
    @test curve.(Ref(gapped), kept) ≈ curve.(Ref(full), kept)
end

include("mnsp_limits.jl")
