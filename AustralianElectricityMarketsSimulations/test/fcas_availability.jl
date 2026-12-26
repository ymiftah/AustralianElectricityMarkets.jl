# `read_solved_fcas_dispatch` against the model's own rows: a unit's actual availability in a market is the most its
# enablement there can be raised to with its energy and its other services held at their solved MW.

# The variables of `container` keyed `(type, component type, meta)` that hold unit `duid`'s enablement in `service`.
function fa_enablement(container, service, duid)
    refs = PSI.JuMP.VariableRef[]
    for (key, variable) in PSI.get_variables(container)
        entry = PSI.IS.Optimization.get_entry_type(key)
        (entry == FCASCapacityVariable && key.meta == service) ||
            (entry == FCASSideCapacityVariable && key.meta in ("$(service)_gen", "$(service)_load")) || continue
        duid in axes(variable, 1) && push!(refs, variable[duid, 1])
    end
    return refs
end

# The variables of a unit that share its FCAS rows.
const FA_VARIABLES = (
    FCASCapacityVariable, FCASSideCapacityVariable, PSI.ActivePowerVariable, PSI.ActivePowerOutVariable, PSI.ActivePowerInVariable,
)
fa_keys(container) = [key for key in keys(PSI.get_variables(container)) if PSI.IS.Optimization.get_entry_type(key) in FA_VARIABLES]

# The solved per-unit value at `t` of every variable of `FA_VARIABLES` in `container`, read from `results`.
function fa_solution(container, results, t)
    solution = Dict{PSI.JuMP.VariableRef, Float64}()
    variables, base = PSI.get_variables(container), PSI.get_base_power(container)
    for (key, frame) in AEMS._read_variable_frames(results, fa_keys(container)), row in eachrow(filter(:DateTime => ==(t), frame))
        solution[variables[key][row.name, 1]] = row.value / base
    end
    return solution
end

# The most enablement in MW of `duid` in `service` that the rows of `container` allow without a violation, every other
# variable of the unit held at its value in `solution`.
function fa_maximum(container, solution, service, duid)
    model, variables = PSI.get_jump_model(container), PSI.get_variables(container)
    free = fa_enablement(container, service, duid)
    held = [variables[key][duid, 1] for key in fa_keys(container) if duid in axes(variables[key], 1)]
    rows = [PSI.JuMP.@constraint(model, ref == solution[ref]) for ref in setdiff(held, free)]
    for (key, slacks) in variables
        PSI.IS.Optimization.get_entry_type(key) == FCASSlack || continue
        append!(rows, [PSI.JuMP.@constraint(model, ref == 0.0) for ref in vec(slacks.data)])
    end
    PSI.JuMP.@objective(model, Max, sum(free))
    PSI.JuMP.optimize!(model)
    @test PSI.JuMP.termination_status(model) == PSI.MOI.OPTIMAL
    maximum = PSI.JuMP.objective_value(model) * PSI.get_base_power(container)
    PSI.JuMP.delete(model, rows)
    return maximum
end

# Compares the rows of `dispatch` at `t` with the rows of `container`, the model of that interval.
function fa_check(container, results, dispatch, t)
    solution = fa_solution(container, results, t)
    base = PSI.get_base_power(container)
    rows = filter(:SETTLEMENTDATE => ==(t), dispatch)
    for r in eachrow(rows)
        service = "1_$(string(r.BIDTYPE))"
        @test r.TARGET ≈ sum(solution[ref] for ref in fa_enablement(container, service, r.DUID)) * base atol = TOY_TOLERANCE
        @test r.ACTUALAVAILABILITY ≈ fa_maximum(container, solution, service, r.DUID) atol = 1.0e-4
        @test r.ACTUALAVAILABILITY >= r.TARGET - 1.0e-4
    end
    return rows
end

const FA_UNITS = Set(
    [
        (TOY_CHEAP, BidType.RAISEREG), (TOY_CHEAP, BidType.LOWERREG), (TOY_CHEAP, BidType.RAISE6SEC), (TOY_EXPENSIVE, BidType.RAISE6SEC),
        (TOY_BATTERY, BidType.RAISEREG), (TOY_BATTERY, BidType.RAISE6SEC), ("pump", BidType.LOWER6SEC),
    ],
)

@testset "a solved model's FCAS targets and actual availability" begin
    sys = fcas_toy_system(; alta_ramp = [60.0, 60.0])
    out = stock_standalone(sys, TOY_START)
    dispatch = read_solved_fcas_dispatch(out.results, sys)
    rows = fa_check(PSI.get_optimization_container(out.model), out.results, dispatch, TOY_START)
    @test nrow(rows) == nrow(dispatch) == length(FA_UNITS)
    @test Set(zip(rows.DUID, rows.BIDTYPE)) == FA_UNITS
    @test names(dispatch) == ["SETTLEMENTDATE", "DUID", "BIDTYPE", "TARGET", "ACTUALAVAILABILITY"]
end

@testset "a simulation's FCAS actual availability, open and closed loop" for (problem, closed_loop) in
    ((NEMDispatchProblem, false), (NEMClosedLoopDispatchProblem, true))
    sys = fcas_toy_system(; alta_ramp = [60.0, 60.0], batt_ramp = [36.0, 36.0])
    out = stock_simulate(sys; problem)
    dispatch = read_solved_fcas_dispatch(out.results, sys; closed_loop)
    @test nrow(dispatch) == 2 * length(FA_UNITS)
    @test issorted(dispatch.SETTLEMENTDATE)
    # The container holds the second interval.
    fa_check(PSI.get_optimization_container(out.model), out.results, dispatch, last(STOCK_STEPS))
end

@testset "a closed-loop run's availability follows the carried fast-start mode" begin
    # Alta starts the second interval in mode 4, where its joint ramping limit applies; its observed mode is 0.
    profile = AustralianElectricityMarkets.FastStartProfile((1.0, 1.0, 1.0, 10.0))
    sys = fcas_toy_system(; alta_fast_start = profile, alta_mode = 0, alta_ramp = [60.0, 60.0])
    out = stock_simulate(sys; problem = NEMClosedLoopDispatchProblem)
    dispatch = read_solved_fcas_dispatch(out.results, sys; closed_loop = true)
    fa_check(PSI.get_optimization_container(out.model), out.results, dispatch, last(STOCK_STEPS))
end

@testset "results without FCAS markets give an empty table" begin
    sys = nem_toy_system([TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 50.0, ramp_up = 100.0)], 40.0; horizon = TOY_RESOLUTION)
    dispatch = read_solved_fcas_dispatch(stock_standalone(sys, TOY_START).results, sys)
    @test isempty(dispatch) && "ACTUALAVAILABILITY" in names(dispatch)
end
