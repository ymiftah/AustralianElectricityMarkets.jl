using PrecompileTools: @compile_workload

# Builds and executes a simulation of `problem` over `steps` of `sys` in `folder`, returning it.
function _precompile_simulation(problem, template::PSI.ProblemTemplate, sys::PSY.System, steps, folder::AbstractString)
    model = PSI.DecisionModel(problem, template, sys; optimizer = nemde_optimizer(), initial_time = first(steps), name = "dispatch")
    models = PSI.SimulationModels(; decision_models = [model])
    sequence = PSI.SimulationSequence(; models = models, ini_cond_chronology = PSI.InterProblemChronology())
    simulation = PSI.Simulation(;
        name = "NEMDE", steps = length(steps), models = models,
        sequence = sequence, simulation_folder = folder, initial_time = first(steps),
    )
    PSI.build!(simulation; store_systems_in_results = false) == PSI.SimulationBuildStatus.BUILT ||
        throw(NEMDispatchError("precompile NEMDE failed to build"))
    PSI.execute!(simulation) == PSI.RunStatus.SUCCESSFULLY_FINALIZED ||
        throw(NEMDispatchError("precompile NEMDE failed to execute"))
    return simulation
end

# Builds, executes and reads back a two-interval run through the public API, with the inputs and
# steps of the run workflow (`nem_system` followed by a PSI simulation).
function _precompile_workload()
    hive = AustralianElectricityMarkets.PRECOMPILE_HIVE
    isdir(hive) || return
    mktempdir() do workdir
        start = DateTime(2025, 1, 1, 0, 5)
        steps = start:DISPATCH_INTERVAL:(start + DISPATCH_INTERVAL)
        db = AustralianElectricityMarkets.aem_connect(AustralianElectricityMarkets.HiveConfiguration(hive_location = hive))
        sys = try
            AustralianElectricityMarkets.nem_system(
                db, AustralianElectricityMarkets.NEMDEConfiguration();
                date_range = first(steps):DISPATCH_INTERVAL:(last(steps) + DISPATCH_INTERVAL),
            )
        finally
            close(db)
        end
        template = template_nemde()
        sim_dir = mkpath(joinpath(workdir, "sim_open"))
        simulation = _precompile_simulation(NEMDispatchProblem, template, sys, steps, sim_dir)
        results = PSI.get_decision_problem_results(PSI.SimulationResults(simulation), "dispatch")
        # Realized reads of the dispatch variable and the area balance dual, as the run results do.
        variable_names = [
            PSI.IS.Optimization.encode_key_as_string(k) for k in PSI.list_variable_keys(results)
                if PSI.IS.Optimization.get_entry_type(k) == PSI.ActivePowerVariable
        ]
        PSI.read_realized_variables(results, variable_names)
        PSI.read_realized_duals(results, [PSI.ConstraintKey(PSI.CopperPlateBalanceConstraint, PSY.Area)])
        # The closed-loop path (state update, per-step inputs) compiles on its own two-step run.
        closed_dir = mkpath(joinpath(workdir, "sim_closed"))
        _precompile_simulation(NEMClosedLoopDispatchProblem, template, sys, steps, closed_dir)
    end
    return
end

# Build, step and read back a two-interval run while creating the package cache.
@compile_workload begin
    Base.CoreLogging.with_logger(_precompile_workload, Base.CoreLogging.NullLogger())
end
