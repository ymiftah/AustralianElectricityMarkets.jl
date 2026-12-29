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

# Integrality, bounds and fixed value of each integer variable of `jump_model`, as `_restore_integers!` needs them.
function _integer_variables(jump_model::JuMP.Model)
    MOI = JuMP.MOI
    return [
        (;
            variable, binary = S <: MOI.ZeroOne,
            lower = JuMP.has_lower_bound(variable) ? JuMP.lower_bound(variable) : nothing,
            upper = JuMP.has_upper_bound(variable) ? JuMP.upper_bound(variable) : nothing,
            fixed = JuMP.is_fixed(variable) ? JuMP.fix_value(variable) : nothing,
        )
            for S in (MOI.ZeroOne, MOI.Integer)
            for variable in (JuMP.constraint_object(c).func for c in JuMP.all_constraints(jump_model, JuMP.VariableRef, S))
    ]
end

# Puts back the integrality, bounds and fixed value of each variable of `integers` that is no longer integer.
# Returns whether any variable was restored.
function _restore_integers!(integers)
    restored = false
    for (; variable, binary, lower, upper, fixed) in integers
        (binary ? JuMP.is_binary(variable) : JuMP.is_integer(variable)) && continue
        JuMP.is_fixed(variable) && JuMP.unfix(variable)
        isnothing(lower) || JuMP.set_lower_bound(variable, lower)
        isnothing(upper) || JuMP.set_upper_bound(variable, upper)
        binary ? JuMP.set_binary(variable) : JuMP.set_integer(variable)
        isnothing(fixed) || JuMP.fix(variable, fixed)
        restored = true
    end
    return restored
end

# The output directory of `model`. Throws `ArgumentError` when `model` has none, as before it is built.
function _output_dir(model::PSI.DecisionModel)
    output_dir = PSI.get_output_dir(model)
    isnothing(output_dir) && throw(
        ArgumentError("$(PSI.get_name(model)) has no output directory; build the model with an `output_dir` first."),
    )
    return output_dir
end


"""
    PSI.solve_impl!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})

Solves `model` for its current step, as `PowerSimulations` does for any operation model, with three
differences. A model exported or dumped as JSON has its rows with an infinite bound written one-sided
or left out. A solve whose pricing run fails is a failed solve, and its integer variables are made integer
again, so a later solve of the model is not a solve of the relaxed one. An interval that violates a network,
FCAS or interconnector constraint with a price at the Market Price Cap or the market floor price takes its
prices from AEMO's over-constrained dispatch re-run, unless the model was built with `ocd_rerun = false`.

# Arguments
- `model`: the built NEM dispatch `PSI.DecisionModel`.

# Returns
`nothing`. Throws [`NEMDispatchError`](@ref) when the solve fails and the model's settings do not allow
failures.
"""
function PSI.solve_impl!(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    container = PSI.get_optimization_container(model)
    jump_model = PSI.get_jump_model(container)
    settings = PSI.get_settings(model)
    name = PSI.get_name(model)
    stamp = PSI.get_current_timestamp(model)

    format = PSI.get_export_optimization_model(settings)
    if format != PSI.OptimizationModelExportFormat.NONE
        export_dir = joinpath(_output_dir(model), "optimization_model_exports")
        mkpath(export_dir)
        path = joinpath(export_dir, "exported_$(name)_$(replace("$stamp", ":" => "_"))")
        extension = format == PSI.OptimizationModelExportFormat.LP ? ".lp" : ".json"
        PSI.serialize_optimization_model(model, path * extension, format)
    end

    integers = _integer_variables(jump_model)
    # An over-constrained dispatch re-run of an earlier step may have left its dispatch here.
    _clear_primal_cache!(container)
    status = PSI.solve_impl!(container, PSI.get_system(model))
    # PSI's pricing run of an integer model returns early when its linear program fails, with the integer
    # variables still relaxed and fixed, and reports the solve as successful.
    if _restore_integers!(integers) && status == PSI.RunStatus.SUCCESSFULLY_FINALIZED
        @error "The pricing run of $name failed at $stamp, the step has no prices"
        status = PSI.RunStatus.FAILED
    end
    PSI.set_run_status!(model, status)
    if status == PSI.RunStatus.SUCCESSFULLY_FINALIZED
        _run_ocd!(model, integers)
        return
    end

    dump = joinpath(_output_dir(model), "infeasible_$name.json")
    @error "Serializing the failed model of $name at $dump"
    _write_model_json(jump_model, dump)
    PSI.get_allow_fails(settings) || throw(NEMDispatchError("Solving model $name failed at $stamp"))
    @error "Solving model $name failed at $stamp. Failure allowed"
    return
end


"""
    PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}[, save_path[, format]])

Writes the optimisation model of `model` to `save_path`, by default `jump_model.json` in the model's
output directory. In MathOptFormat JSON, the default, a row with one infinite bound is written
one-sided and a free row is left out. Any other `format` is written as `PowerSimulations` writes it.

# Arguments
- `model`: the built NEM dispatch `PSI.DecisionModel`.
- `save_path`: path of the file.
- `format`: a `PSI.OptimizationModelExportFormat`.

# Returns
`nothing`.
"""
function PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, save_path::String)
    _write_model_json(PSI.get_jump_model(PSI.get_optimization_container(model)), save_path)
    return
end

function PSI.serialize_optimization_model(
        model::PSI.DecisionModel{<:AbstractNEMDispatchProblem}, save_path::String, format::PSI.OptimizationModelExportFormat,
    )
    if format == PSI.OptimizationModelExportFormat.MOF
        PSI.serialize_optimization_model(model, save_path)
    else
        invoke(
            PSI.serialize_optimization_model, Tuple{PSI.OperationModel, String, PSI.OptimizationModelExportFormat},
            model, save_path, format,
        )
    end
    return
end

function PSI.serialize_optimization_model(model::PSI.DecisionModel{<:AbstractNEMDispatchProblem})
    PSI.serialize_optimization_model(model, joinpath(_output_dir(model), _psi_jump_model_filename()))
    return
end
