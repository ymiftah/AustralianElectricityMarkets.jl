"""
    AbstractNEMFloatTimeSeriesParameter

Abstract supertype of the time-series parameters whose values are stored as `Float64` in every build mode
and written into constraint coefficients, row bounds, and variable upper bounds.
"""
abstract type AbstractNEMFloatTimeSeriesParameter <: PSI.TimeSeriesParameter end

"""
    AbstractNEMConstraintCoefficientParameter

Time-series parameter whose value sets the coefficient of a variable in a constraint row.
"""
abstract type AbstractNEMConstraintCoefficientParameter <: AbstractNEMFloatTimeSeriesParameter end

"""
    AbstractNEMConstraintBoundParameter

Time-series parameter that frees (when zero) or bounds (when nonzero) a constraint row.
"""
abstract type AbstractNEMConstraintBoundParameter <: AbstractNEMFloatTimeSeriesParameter end

"""
    AbstractNEMVariableUpperBoundParameter

Time-series parameter whose values set the upper bounds of offer-band variables in place.
"""
abstract type AbstractNEMVariableUpperBoundParameter <: AbstractNEMFloatTimeSeriesParameter end

const _AffFunc = JuMP.MOI.ScalarAffineFunction{Float64}
const _CoeffCRef = Union{
    JuMP.ConstraintRef{JuMP.Model, JuMP.MOI.ConstraintIndex{_AffFunc, JuMP.MOI.LessThan{Float64}}, JuMP.ScalarShape},
    JuMP.ConstraintRef{JuMP.Model, JuMP.MOI.ConstraintIndex{_AffFunc, JuMP.MOI.GreaterThan{Float64}}, JuMP.ScalarShape},
    JuMP.ConstraintRef{JuMP.Model, JuMP.MOI.ConstraintIndex{_AffFunc, JuMP.MOI.EqualTo{Float64}}, JuMP.ScalarShape},
}
const _IntervalCRef = JuMP.ConstraintRef{
    JuMP.Model, JuMP.MOI.ConstraintIndex{_AffFunc, JuMP.MOI.Interval{Float64}}, JuMP.ScalarShape,
}

# Coefficient of `variable` in `constraint`, `scale * value * multiplier` at `(param_row, time_step)` / `(multiplier_row, time_step)`.
mutable struct _CoefficientTarget
    const constraint::_CoeffCRef
    const variable::JuMP.VariableRef
    const scale::Float64
    const param_row::Int
    const multiplier_row::Int
    const time_step::Int
    last_value::Float64
end

# Interval bounds `(active_lo, active_hi)` of `constraint`, free where `value * multiplier` is 0.
mutable struct _BoundTarget
    const constraint::_IntervalCRef
    const active_lo::Float64
    const active_hi::Float64
    const param_row::Int
    const multiplier_row::Int
    const time_step::Int
    last_active::Int8
end

# Upper bound of `variable`, `scale * value * multiplier` at `(param_row, additional_index, time_step)`.
mutable struct _UpperBoundTarget
    const variable::JuMP.VariableRef
    const scale::Float64
    const param_row::Int
    const multiplier_row::Int
    const additional_index::Int
    const time_step::Int
    last_bound::Float64
end
