# The MathOptFormat writer rejects an infinite row bound. The copy written here carries a one-sided `MOI.Interval`
# row as `LessThan` or `GreaterThan` under the same name and leaves a free row out.
function _write_model_json(jump_model::JuMP.Model, save_path::String)
    MOI = JuMP.MOI
    dest = MOI.FileFormats.Model(; format = MOI.FileFormats.FORMAT_MOF)
    MOI.copy_to(dest, JuMP.backend(jump_model))
    F = MOI.ScalarAffineFunction{Float64}
    present = MOI.get(dest, MOI.ListOfConstraintTypesPresent())
    for (S, is_free) in ((MOI.LessThan{Float64}, set -> isinf(set.upper)), (MOI.GreaterThan{Float64}, set -> isinf(set.lower)))
        (F, S) in present || continue
        for row in MOI.get(dest, MOI.ListOfConstraintIndices{F, S}())
            is_free(MOI.get(dest, MOI.ConstraintSet(), row)) && MOI.delete(dest, row)
        end
    end
    if (F, MOI.Interval{Float64}) in present
        for row in MOI.get(dest, MOI.ListOfConstraintIndices{F, MOI.Interval{Float64}}())
            set = MOI.get(dest, MOI.ConstraintSet(), row)
            isinf(set.lower) || isinf(set.upper) || continue
            func = MOI.get(dest, MOI.ConstraintFunction(), row)
            name = MOI.get(dest, MOI.ConstraintName(), row)
            MOI.delete(dest, row)
            isinf(set.lower) && isinf(set.upper) && continue
            bound = isinf(set.lower) ? MOI.LessThan(set.upper) : MOI.GreaterThan(set.lower)
            MOI.set(dest, MOI.ConstraintName(), MOI.add_constraint(dest, func, bound), name)
        end
    end
    MOI.write_to_file(dest, save_path)
    return
end

"""
    PSI.solve_impl!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})

Solves `model` for its current step, as `PowerSimulations` does for any operation model, with two
differences. A model exported or dumped as JSON has its rows with an infinite bound written one-sided
or left out. A solve whose pricing run leaves the integer variables relaxed is a failed solve.

# Arguments
- `model`: the built NEM dispatch `PSI.DecisionModel`.

# Returns
`nothing`. Throws an `ErrorException` when the solve fails and the model's settings do not allow
failures.
"""
function PSI.solve_impl!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    container = PSI.get_optimization_container(model)
    jump_model = PSI.get_jump_model(container)
    settings = PSI.get_settings(model)
    name = PSI.get_name(model)
    stamp = PSI.get_current_timestamp(model)
    output_dir = PSI.get_output_dir(model)

    format = PSI.get_export_optimization_model(settings)
    if format != PSI.OptimizationModelExportFormat.NONE
        export_dir = joinpath(output_dir, "optimization_model_exports")
        mkpath(export_dir)
        path = joinpath(export_dir, "exported_$(name)_$(replace("$stamp", ":" => "_"))")
        if format == PSI.OptimizationModelExportFormat.LP
            PSI.serialize_optimization_model(model, path * ".lp", format)
        else
            _write_model_json(jump_model, path * ".json")
        end
    end

    integer = PSI.is_milp(container)
    status = PSI.solve_impl!(container, PSI.get_system(model))
    # PSI's pricing run of an integer model returns early when its linear program fails, with the integer
    # variables still relaxed and fixed, and reports the solve as successful.
    if status == PSI.RunStatus.SUCCESSFULLY_FINALIZED && integer && !PSI.is_milp(container)
        @error "The pricing run of $name failed at $stamp and left the integer variables relaxed"
        status = PSI.RunStatus.FAILED
    end
    PSI.set_run_status!(model, status)
    status == PSI.RunStatus.SUCCESSFULLY_FINALIZED && return

    dump = joinpath(output_dir, "infeasible_$name.json")
    @error "Serializing the failed model of $name at $dump"
    _write_model_json(jump_model, dump)
    PSI.get_allow_fails(settings) || error("Solving model $name failed at $stamp")
    @error "Solving model $name failed at $stamp. Failure allowed"
    return
end


"""
    PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}[, save_path])

Writes the optimisation model of `model` as MathOptFormat JSON to `save_path`, by default
`jump_model.json` in the model's output directory. A row with one infinite bound is written
one-sided and a free row is left out.

# Arguments
- `model`: the built NEM dispatch `PSI.DecisionModel`.
- `save_path`: path of the JSON file.

# Returns
`nothing`.
"""
function PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, save_path::String)
    _write_model_json(PSI.get_jump_model(PSI.get_optimization_container(model)), save_path)
    return
end

function PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    PSI.serialize_optimization_model(model, joinpath(PSI.get_output_dir(model), PSI._JUMP_MODEL_FILENAME))
    return
end
