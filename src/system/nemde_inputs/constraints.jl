# The availability of the built GenericConstraints, decided from the dispatch intervals and the contributing devices.


# Whether `constraint` is invoked at some of `stamps`: its static flag, or a nonzero point of its invoked series.
function _invoked_at_any(constraint::GenericConstraint, stamps)
    key = constraint.invoked
    key isa Bool && return key
    values = IS.get_time_series_values(constraint, key; start_time = first(stamps), len = length(stamps))
    return any(!iszero, values)
end


# The contributing devices of every service of `sys`, by service UUID, from one pass over the devices.
function _contributing_device_index(sys::PSY.System)
    index = Dict{Base.UUID, Vector{PSY.Device}}()
    for device in PSY.get_components(PSY.Device, sys)
        PSY.supports_services(device) || continue
        for service in PSY.get_services(device)
            push!(get!(Vector{PSY.Device}, index, IS.get_uuid(service)), device)
        end
    end
    return index
end


# Why `constraint` cannot bind over `stamps`, or `nothing` when it can. A constraint with no contributing
# device is not unavailable for lack of one. `index` is the `_contributing_device_index` of the system.
function _constraint_unavailable_reason(index, constraint::GenericConstraint, stamps)
    _invoked_at_any(constraint, stamps) || return :never_invoked
    devices = get(index, IS.get_uuid(constraint), PSY.Device[])
    isempty(devices) || any(PSY.get_available, devices) || return :no_available_device
    return nothing
end


"""
    _set_constraint_availability!(sys::PSY.System) -> Nothing

Marks each `GenericConstraint` of `sys` unavailable when it is never invoked over the dispatch
intervals (`:never_invoked`) or has contributing devices of which none is available
(`:no_available_device`), and records the results in the build report
([`get_unavailable_constraints`](@ref)). Repeat calls re-evaluate every constraint and replace
the recorded rows without re-enabling previously unavailable constraints.

# Arguments
- `sys`: the `System` to update.

# Returns
`nothing`.
"""
function _set_constraint_availability!(sys::PSY.System)
    stamps = _dispatch_interval_stamps(sys)
    # A series of one point has no dispatch interval, so no constraint is decided.
    isempty(stamps) && return
    constraints = sort!(collect(PSY.get_components(GenericConstraint, sys)); by = PSY.get_name)
    isempty(constraints) && return
    rows = @NamedTuple{constraint::String, reason::String}[]
    index = _contributing_device_index(sys)
    for constraint in constraints
        reason = _constraint_unavailable_reason(index, constraint, stamps)
        isnothing(reason) && continue
        PSY.set_available!(constraint, false)
        push!(rows, (constraint = PSY.get_name(constraint), reason = String(reason)))
    end
    report = get_build_report(sys)
    set_build_report!(
        sys,
        NEMBuildReport(;
            skipped_constraints = report.skipped_constraints,
            missing_constraint_intervals = report.missing_constraint_intervals,
            defaulted_constraint_weights = report.defaulted_constraint_weights,
            dropped_terms = report.dropped_terms,
            unavailable_constraints = DataFrame(rows),
        ),
    )
    return
end
