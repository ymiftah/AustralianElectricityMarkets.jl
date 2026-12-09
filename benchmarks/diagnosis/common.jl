# Shared helpers for diagnostic scripts in `benchmarks/diagnosis/` and `benchmarks/dual_range_probe.jl`.
# Expects `AustralianElectricityMarkets`, `AustralianElectricityMarketsSimulations`, `DataFrames`, `Dates`,
# and `PSI` (`PowerSimulations`) in the caller's scope.

include(joinpath(@__DIR__, "..", "common_stdlib.jl"))

# Re-solves one interval as the batch runner does, cleaning up its temporary simulation folder.
function solve_interval(db, t)
    sys = nem_system(
        db, NEMDEConfiguration(); date_range = t:DISPATCH_INTERVAL:(t + 2DISPATCH_INTERVAL), intervention = 0,
        interval_flow_limits = false,
    )
    optimizer = nemde_optimizer(; output_flag = false, threads = 1)
    (; models, sequence, dispatch) = nem_dispatch_sequence(
        NEMDispatchProblem, template_nemde(), sys; optimizer, initial_time = t, name = "dispatch",
    )
    return mktempdir() do folder
        simulation = PSI.Simulation(; name = "diag", steps = 1, models, sequence, simulation_folder = folder, initial_time = t)
        PSI.build!(simulation; store_systems_in_results = false) == PSI.SimulationBuildStatus.BUILT || error("build failed")
        PSI.execute!(simulation; enable_progress_bar = false) == PSI.RunStatus.SUCCESSFULLY_FINALIZED || error("execute failed")
        container = PSI.get_optimization_container(dispatch)
        PSI.JuMP.optimize!(PSI.get_jump_model(container))
        return sys, container
    end
end

# Fixes every binary or integer variable at its rounded optimum and drops integrality, without re-solving.
function fix_integers!(jm)
    ints = [v for v in PSI.JuMP.all_variables(jm) if PSI.JuMP.is_binary(v) || PSI.JuMP.is_integer(v)]
    values = round.(PSI.JuMP.value.(ints))
    for (v, x) in zip(ints, values)
        PSI.JuMP.is_binary(v) ? PSI.JuMP.unset_binary(v) : PSI.JuMP.unset_integer(v)
        PSI.JuMP.fix(v, x; force = true)
    end
    return
end

function write_dataframe_csv(path, df; append = false)
    write_csv(path, names(df), eachrow(df); append)
    return path
end
