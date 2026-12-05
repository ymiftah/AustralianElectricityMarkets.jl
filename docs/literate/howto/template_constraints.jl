begin
    using AustralianElectricityMarkets
    using AustralianElectricityMarketsData: populate
    using AustralianElectricityMarketsSimulations
    using Chain
    using DataFrames
    using Dates
    import PowerSimulations as PSI
end;

# # [Generic constraints](@id template-constraints)
#
# Runs the intervals and cache setup from [Running NEMDE dispatch](@ref run-nemde) with
# `template_constraints()` and `fast_start = false`.
#
# `template_constraints()` adds all generic constraints to the interconnector-loss preset
# without the FCAS market or tie-break. Constraints containing FCAS terms are skipped and
# reported as `:unmodeled_fcas_service`.
#
# ## Setup and run

db = aem_connect();
steps = DateTime(2025, 1, 2, 8, 5):DISPATCH_INTERVAL:DateTime(2025, 1, 2, 8, 15)
horizon = first(steps):DISPATCH_INTERVAL:(last(steps) + 2DISPATCH_INTERVAL)
sys = nem_system(db, NEMDEConfiguration(); date_range = horizon);

template = template_constraints();
(; models, sequence) = nem_dispatch_sequence(
    NEMDispatchProblem, template, sys;
    fast_start = false, optimizer = nemde_optimizer(; output_flag = false), initial_time = first(steps),
);

# The constraints the run leaves out, and why, are reported without changing `sys`:

skipped = template_skipped_constraints(sys, template);
@chain skipped begin
    groupby(:reason)
    combine(nrow => :n_constraints)
end

# `:no_available_device` marks a constraint whose contributing devices are all unavailable.
# `n_missing` counts the terms of the constraint that the run cannot model.

# The first few:

first(skipped, 5)

# A constraint can also be left out on purpose. `exclude_constraints` maps the name of each
# constraint to the reason it is recorded with. The `System` is not changed:
#
# ```julia
# template_constraints(; exclude_constraints = Dict("<NAME>" => :my_reason))
# ```

# ## Simulate

simulation = PSI.Simulation(;
    name = "constraints", steps = length(steps), models, sequence,
    simulation_folder = mktempdir(), initial_time = first(steps),
);
build_status = PSI.build!(simulation; store_systems_in_results = false)

#-

execute_status = PSI.execute!(simulation)

# ## Compare with NEMDE

results = PSI.get_decision_problem_results(PSI.SimulationResults(simulation), "dispatch");
solved = read_solved_interval(results, sys);
comparison = compare_intervals(read_published_interval(db, steps), solved);

select(comparison.prices, :SETTLEMENTDATE, :REGIONID, :ROP_published, :ROP_solved)

#-

comparison_summary(comparison)

# ## Constraint violations
#
# `read_constraint_violations` lists every slack above tolerance, with its family, the constraint
# or unit and the MW violated.

read_constraint_violations(results, sys)

# Next: [Running NEMDE dispatch](@ref run-nemde) runs the full model, with tie-break and FCAS.

@assert build_status == PSI.SimulationBuildStatus.BUILT #hide
@assert execute_status == PSI.RunStatus.SUCCESSFULLY_FINALIZED #hide
