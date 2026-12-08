# The typed records every NEM dispatch device must carry, with the name each is reported by.
const _NEM_DEVICE_RECORDS = (
    (:registration, "registration"), (:telemetry, "telemetry"), (:observed_state, "observed state"),
)


"""
    _check_nemde_inputs(sys::PSY.System) -> Nothing

Verifies that `sys` holds every input a NEMDE dispatch run reads: the typed records of every NEM
dispatch device, a constraint build report with nothing missing, defaulted or skipped and no dropped term
of a unit registered over the range, and
two directional links with a bid and observed state on every MNSP.

# Arguments
- `sys`: the `System` to check.

# Returns
`Nothing`. Throws an `ArgumentError` naming the offenders in the first failing part and how to supply
them.
"""
function _check_nemde_inputs(sys::PSY.System)
    _check_nemde_device_records(sys)
    check_nemde_constraint_report(sys)
    _check_nemde_mnsp_structure(sys)
    return
end


# Every NEM dispatch device carries its registration, telemetry and observed state.
function _check_nemde_device_records(sys)
    missing_inputs = String[]
    _foreach_nem_dispatch_device(sys) do device
        unit = nem_unit_data(device)
        for (field, what) in _NEM_DEVICE_RECORDS
            isnothing(getproperty(unit, field)) && push!(missing_inputs, "$(get_name(device)) has no $what")
        end
        return
    end
    isempty(missing_inputs) || throw(
        ArgumentError(
            "nem_system: $(length(missing_inputs)) dispatch device input(s) are unset: $(join(missing_inputs, ", ")); " *
                "build sys with nem_system(db, NEMDEConfiguration(); date_range) over the dispatch range",
        ),
    )
    return
end


"""
    check_nemde_constraint_report(sys::PSY.System; caller = "nem_system", in_scope = _ -> true) -> Nothing

Verifies that `sys`'s constraint build report has no missing `DISPATCHCONSTRAINT` intervals,
non-vacuous skipped constraints, defaulted constraint weights matching `in_scope`, or dropped
registered-unit terms matching `in_scope`.

# Arguments
- `sys`: the `PowerSystems.System` to check.
- `caller`: prefix included in thrown `ArgumentError` messages.
- `in_scope`: predicate on constraint names selecting which defaulted-weight and dropped-term
  records are checked.

# Returns
`nothing`. Throws `ArgumentError` on the first failing check.
"""
function check_nemde_constraint_report(sys::PSY.System; caller::AbstractString = "nem_system", in_scope = _ -> true)
    report = get_build_report(sys)
    missing_stamps = report.missing_constraint_intervals
    if !isempty(missing_stamps)
        # A long gap lists its first five stamps and counts the rest.
        shown = first(missing_stamps, min(length(missing_stamps), 5))
        detail = join(shown, ", ") *
            (length(missing_stamps) > length(shown) ? " and $(length(missing_stamps) - length(shown)) more" : "")
        throw(
            ArgumentError(
                "$caller: $(length(missing_stamps)) dispatch interval(s) have no DISPATCHCONSTRAINT rows, " *
                    "at $detail; repopulate DISPATCHCONSTRAINT with populate(...; force_new = true)",
            ),
        )
    end
    defaulted = filter(in_scope, report.defaulted_constraint_weights)
    isempty(defaulted) || throw(
        ArgumentError(
            "$caller: $(length(defaulted)) invoked constraint(s) were built with the default 1.0 because of a " *
                "NULL GENERICCONSTRAINTWEIGHT: $(join(defaulted, ", ")); " *
                "repopulate GENCONDATA with populate(...; force_new = true)",
        ),
    )
    # A vacuous constraint (zero left-hand side, satisfiable) cannot bind; every other skip is an error.
    skipped = subset(report.skipped_constraints, :reason => ByRow(!=("vacuous_unknown_duid")))
    isempty(skipped.constraint) || throw(
        ArgumentError(
            "$caller: incomplete constraint inputs: $(nrow(skipped)) invoked GENCONID version(s) could not be built: " *
                join(("$(row.constraint) ($(row.reason))" for row in eachrow(skipped)), ", ") *
                "; repopulate GENCONDATA and the SPD*CONSTRAINT tables with populate(...; force_new = true), " *
                "or build with every unit, region and interconnector the constraints name",
        ),
    )
    # A dropped term of a unit not registered over the range (retired or not yet registered) contributes zero.
    dropped = subset(report.dropped_terms, [:registered, :constraint] => ByRow((registered, constraint) -> registered && in_scope(constraint)))
    isempty(dropped.constraint) || throw(
        ArgumentError(
            "$caller: incomplete constraint terms: " *
                join(("$(row.constraint): $(row.key)" for row in eachrow(dropped)), ", ") *
                "; $(nrow(dropped)) term(s) of registered units were dropped from built constraints; " *
                "build with every registered unit the constraints name",
        ),
    )
    return
end


# Every MNSP carries two distinct directional links, each with its bid and observed state.
function _check_nemde_mnsp_structure(sys)
    incomplete = String[]
    for device in get_components(AreaInterchange, sys)
        get_available(device) || continue
        registrations = get_supplemental_attributes(NEMInterconnectorRegistration, device)::Vector{NEMInterconnectorRegistration}
        (isempty(registrations) || only(registrations).kind != InterconnectorKind.MNSP) && continue
        name = get_name(device)
        links = get_supplemental_attributes(NEMMNSPLink, device)::Vector{NEMMNSPLink}
        link_ids = unique(link.link_id for link in links)
        length(links) == 2 && length(link_ids) == 2 || push!(
            incomplete,
            "$name has $(length(links)) directional link(s) with $(length(link_ids)) distinct LINKID(s), expected two",
        )
        isempty((get_supplemental_attributes(NEMMNSPBid, device)::Vector{NEMMNSPBid})) && push!(incomplete, "$name has no MNSP bid")
        isempty((get_supplemental_attributes(NEMMNSPObservedState, device)::Vector{NEMMNSPObservedState})) &&
            push!(incomplete, "$name has no MNSP observed state")
    end
    isempty(incomplete) || throw(
        ArgumentError(
            "nem_system: MNSP input(s) are incomplete: $(join(incomplete, "; ")); " *
                "repopulate INTERCONNECTORCONSTRAINT, MNSP_INTERCONNECTOR, MNSP_DAYOFFER, MNSP_BIDOFFERPERIOD and " *
                "DISPATCH_MNSPBIDTRK with populate(...; force_new = true)",
        ),
    )
    return
end
