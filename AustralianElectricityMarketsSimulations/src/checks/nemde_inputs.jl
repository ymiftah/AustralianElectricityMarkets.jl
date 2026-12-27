"""
    _check_nemde_system_inputs(sys, template; has_limits = _has_nem_dispatch_limits)

Verifies that `sys` contains the inputs required by `template`: complete constraint build records
when `GenericConstraint` is modeled, dispatch-limit series and aligned five-minute
[`NEMObservedState`](@ref AustralianElectricityMarkets.NEMObservedState) series on every NEM
dispatch device, and complete MNSP offers on every available MNSP when
[`NEMInterconnectorLoss`](@ref) is modeled.

# Arguments
- `sys`: the `PSY.System` to check.
- `template`: the `PSI.ProblemTemplate` to check against.
- `has_limits`: predicate checking a device's dispatch-limit series.

# Returns
`nothing`. Throws `ArgumentError` naming the first missing or invalid input.
"""
function _check_nemde_system_inputs(sys::PSY.System, template::PSI.ProblemTemplate; has_limits = _has_nem_dispatch_limits)
    _has_service_model(template, GenericConstraint) && _check_nemde_constraint_inputs(sys; scope = _constraint_scope(template))
    devices = nem_dispatch_devices(sys)
    uncovered = [PSY.get_name(device) for device in devices if !has_limits(device)]
    isempty(uncovered) || throw(
        ArgumentError(
            "check_template_against_sys: incomplete dispatch inputs for $(join(sort!(uncovered), ", ")); " *
                "build sys with nem_system(db, NEMDEConfiguration(); date_range) over the dispatch range",
        ),
    )
    foreach(_check_state_series_alignment, devices)
    _has_interconnector_loss_model(template) &&
        foreach(_check_mnsp_offers, PSY.get_components(PSY.get_available, PSY.AreaInterchange, sys))
    return
end


"""
    _check_state_series_alignment(device)

Verifies that the time series keyed by `device`'s
[`NEMObservedState`](@ref AustralianElectricityMarkets.NEMObservedState) are five-minute
`SingleTimeSeries` aligned to five-minute boundaries.

# Arguments
- `device`: the NEM dispatch device to check.

# Returns
`nothing`. Throws `ArgumentError` naming the device and offending series otherwise.
"""
function _check_state_series_alignment(device)
    observed = AustralianElectricityMarkets.get_observed_state(device)
    step_ms = Dates.value(convert(Millisecond, DISPATCH_INTERVAL))
    for key in (observed.initial_mw, observed.dispatch_mode)
        key isa IS.StaticTimeSeriesKey || continue
        name = PSY.get_name(key)
        series = PSY.get_time_series(PSY.SingleTimeSeries, device, name)
        resolution = Dates.canonicalize(Dates.CompoundPeriod(IS.get_resolution(series)))
        resolution == DISPATCH_INTERVAL || throw(
            ArgumentError(
                "\"$(PSY.get_name(device))\": its state series \"$name\" has resolution $resolution, " *
                    "expected $DISPATCH_INTERVAL",
            ),
        )
        stamps = PSY.get_time_series_timestamps(PSY.SingleTimeSeries, device, name)
        misaligned = findfirst(t -> Dates.value(t) % step_ms != 0, stamps)
        isnothing(misaligned) || throw(
            ArgumentError(
                "\"$(PSY.get_name(device))\": its state series \"$name\" has the stamp $(stamps[misaligned]), " *
                    "which is not aligned to the $DISPATCH_INTERVAL dispatch interval",
            ),
        )
    end
    return
end


"""
    _check_nemde_constraint_inputs(sys; scope = :all)

Verifies that `sys` has no missing dispatch constraint intervals, non-vacuous skipped
constraints, defaulted constraint weights in `scope`, or dropped registered-unit terms in
`scope`. Records not matching a `GenericConstraint` in `sys` are always checked.

# Arguments
- `sys`: the `PSY.System` to check.
- `scope`: constraint scope (`:all` or `:fcas_requirements`).

# Returns
`nothing`. Throws `ArgumentError` naming the first incomplete input.
"""
function _check_nemde_constraint_inputs(sys::PSY.System; scope::Symbol = :all)
    check_nemde_constraint_report(
        sys; caller = "check_template_against_sys", in_scope = n -> _record_in_scope(sys, n, scope),
    )
    return
end


# Whether the constraint record `name` is judged under `scope`. A name with no `GenericConstraint` of `sys` is always judged.
function _record_in_scope(sys::PSY.System, name::AbstractString, scope::Symbol)
    gc = PSY.get_component(GenericConstraint, sys, name)
    isnothing(gc) && return true
    return _in_constraint_scope(gc, scope)
end


# Whether AEMO registers `device` as a market network service, not a regulated interconnector.
function _is_registered_mnsp(device::PSY.AreaInterchange)
    registrations = PSY.get_supplemental_attributes(NEMInterconnectorRegistration, device)::Vector{NEMInterconnectorRegistration}
    return !isempty(registrations) && only(registrations).kind == InterconnectorKind.MNSP
end


"""
    _check_mnsp_offers(device)

Verifies that `device` carries either all or none of the MNSP offer inputs, and all of them when
its [`NEMInterconnectorRegistration`](@ref) has kind `InterconnectorKind.MNSP`.

# Arguments
- `device`: the `PSY.AreaInterchange` to check.

# Returns
`nothing`. Throws `ArgumentError` naming `device` otherwise.
"""
function _check_mnsp_offers(device::PSY.AreaInterchange)
    bids, initial = _mnsp_offer_series_present(device)
    present = [bids; initial]
    required = _is_registered_mnsp(device)
    (required || any(present)) && !all(present) && throw(
        ArgumentError(
            "AreaInterchange $(PSY.get_name(device)) is an MNSP with incomplete directional offer inputs; " *
                "call attach_mnsp_offers! with complete data before dispatch",
        ),
    )
    return
end
