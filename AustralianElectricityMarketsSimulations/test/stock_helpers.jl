# Runs of the toy systems over two dispatch intervals, shared by the simulation test groups.

# Zero MIP gaps: the loss and MNSP encodings are MILPs, and a default gap can stop short of the optimum.
const STOCK_OPTIMIZER = PSI.JuMP.optimizer_with_attributes(
    HiGHS.Optimizer, "output_flag" => false, "mip_rel_gap" => 0.0, "mip_abs_gap" => 1.0e-10,
)
const STOCK_STEPS = TOY_START:TOY_RESOLUTION:(TOY_START + TOY_RESOLUTION)

# The solved tables of `read_solved_interval` at interval `t`.
stock_at(tables, t) = map(df -> filter(:SETTLEMENTDATE => ==(t), df), tables)
# One standalone one-interval solve of `template` (default the NEMDE template) at `t`; `kwargs` go to the model.
function stock_standalone(sys, t; template = problem_template(sys), kwargs...)
    model = PSI.DecisionModel(
        AEMS.NEMDispatchProblem, template, sys; optimizer = STOCK_OPTIMIZER, initial_time = t, name = "standalone", kwargs...,
    )
    PSI.build!(model; output_dir = mktempdir())
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    results = PSI.OptimizationProblemResults(model)
    return (;
        # The MILP dual pass re-solves the model, so the objective is read from the optimizer stats.
        model, results, objective = only(PSI.read_optimizer_stats(results).objective_value),
        solved = stock_at(read_solved_interval(results, sys), t),
    )
end
# The simulation, its per-step objectives and solved tables.
function stock_simulate(sys; kwargs...)
    out = run_problem(sys, STOCK_STEPS; optimizer = STOCK_OPTIMIZER, kwargs...)
    tables = read_solved_interval(out.results, sys)
    return (;
        out...,
        objectives = PSI.read_optimizer_stats(out.results).objective_value,
        solved = [stock_at(tables, t) for t in STOCK_STEPS],
    )
end
stock_price(solved) = only(solved.prices.ROP)
stock_mw(solved, duid) = only(filter(:DUID => ==(duid), solved.dispatch).TOTALCLEARED)
stock_dispatch(solved) = Dict(r.DUID => r.TOTALCLEARED for r in eachrow(solved.dispatch))
# Whether two keyed tables of MW or prices hold the same keys and values to within `atol`.
stock_close(a, b; atol = TOY_TOLERANCE) = keys(a) == keys(b) && all(k -> isapprox(a[k], b[k]; atol), keys(a))
