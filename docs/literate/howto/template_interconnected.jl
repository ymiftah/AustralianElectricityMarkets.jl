begin
    using AustralianElectricityMarkets
    using AustralianElectricityMarketsData: populate
    using AustralianElectricityMarketsSimulations
    using DataFrames
    using Dates
    import PowerSimulations as PSI
end;

# # [Lossless interconnectors](@id template-interconnected)
#
# Runs the intervals and cache setup from [Running NEMDE dispatch](@ref run-nemde) with
# `template_interconnected()` and `fast_start = false`.
#
# `template_interconnected()` adds lossless regulated interchanges to the energy-only preset.
# Flows respect `IMPORTLIMIT` and `EXPORTLIMIT` (penalised under CVP item 5), MNSP links such
# as Basslink are treated as regulated flows without MNSP offers, and loss columns are
# `missing`. Without marginal losses or generic constraints, regional prices separate only
# where a flow limit binds.
#
# ## Setup and run

db = aem_connect();
steps = DateTime(2025, 1, 2, 8, 5):DISPATCH_INTERVAL:DateTime(2025, 1, 2, 8, 15)
horizon = first(steps):DISPATCH_INTERVAL:(last(steps) + 2DISPATCH_INTERVAL)
sys = nem_system(db, NEMDEConfiguration(); date_range = horizon);

template = template_interconnected();
(; models, sequence) = nem_dispatch_sequence(
    NEMDispatchProblem, template, sys;
    fast_start = false, optimizer = nemde_optimizer(; output_flag = false), initial_time = first(steps),
);

simulation = PSI.Simulation(;
    name = "interconnected", steps = length(steps), models, sequence,
    simulation_folder = mktempdir(), initial_time = first(steps),
);
build_status = PSI.build!(simulation; store_systems_in_results = false)

#-

execute_status = PSI.execute!(simulation)

# ## Compare with NEMDE
#
# Interchange flows are compared with the published flows. The losses are `missing` on the solved
# side, because the lossless model has no loss variable.

results = PSI.get_decision_problem_results(PSI.SimulationResults(simulation), "dispatch");
solved = read_solved_interval(results, sys);
comparison = compare_intervals(read_published_interval(db, steps), solved);

select(comparison.prices, :SETTLEMENTDATE, :REGIONID, :ROP_published, :ROP_solved)

#-

select(
    comparison.interconnectors, :SETTLEMENTDATE, :INTERCONNECTORID,
    :MWFLOW_published, :MWFLOW_solved, :MWLOSSES_published, :MWLOSSES_solved,
)

#-

comparison_summary(comparison)

# Next: [Interconnector losses](@ref template-losses), which takes the loss model.

@assert build_status == PSI.SimulationBuildStatus.BUILT #hide
@assert execute_status == PSI.RunStatus.SUCCESSFULLY_FINALIZED #hide
