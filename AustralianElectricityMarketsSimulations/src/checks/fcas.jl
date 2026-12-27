"""
    _fcas_ramp_series_positive(device, bid_type) -> Bool

Whether `device` carries a `"fcas_agc_ramp_rate_<bid_type>"` `PSY.SingleTimeSeries` with any
positive value.

# Returns
`Bool`.
"""
function _fcas_ramp_series_positive(device::PSY.Device, bid_type::BidType)
    name = fcas_series_name("fcas_agc_ramp_rate", bid_type)
    PSY.has_time_series(device, PSY.SingleTimeSeries, name) || return false
    return any(>(0.0), PSY.get_time_series_values(PSY.SingleTimeSeries, device, name))
end


"""
    check_fcas_services(template, sys)

Verifies that every available [`FCASService`](@ref) modeled by `template` under
[`FCASMarket`](@ref) is buildable. Checks that each available contributing device has a
non-`PSI.FixedOutput` device model, a supported FCAS bid direction, at most one modeled service
per market, and an observed initial MW series whenever a regulation contributor has a positive
AGC ramp rate.

# Arguments
- `template`: `PSI.ProblemTemplate` to check.
- `sys`: `PSY.System` to read services and components from.

# Returns
`nothing`. Throws `ArgumentError` listing every offending device otherwise.
"""
function check_fcas_services(template::PSI.ProblemTemplate, sys::PSY.System; lookup = _ConstraintComponentLookup(sys))
    device_models = collect(values(PSI.get_device_models(template)))
    fcas_market_services = _modeled_fcas_services(template, sys)
    problems = String[]
    services_by_market = Dict{Tuple{String, BidType}, Vector{String}}()
    for svc in PSY.get_components(FCASService, sys)
        PSY.get_available(svc) || continue
        svc_name = PSY.get_name(svc)
        svc_name in fcas_market_services || continue
        bid_type = get_bid_type(svc)
        for device in _fcas_contributing_devices(lookup, svc)
            PSY.get_available(device) || continue
            dname = PSY.get_name(device)
            push!(get!(services_by_market, (dname, bid_type), String[]), svc_name)
            idx = findfirst(m -> device isa PSI.get_component_type(m), device_models)
            if isnothing(idx)
                push!(
                    problems,
                    "FCASService \"$svc_name\": device \"$dname\" ($(typeof(device))) has no " *
                        "device model in this template.",
                )
            elseif PSI.get_formulation(device_models[idx]) <: PSI.FixedOutput
                push!(
                    problems,
                    "FCASService \"$svc_name\": device \"$dname\" ($(typeof(device))) is modeled " *
                        "as $(PSI.get_formulation(device_models[idx])), which dispatches no energy " *
                        "for the FCAS joint capacity constraints.",
                )
            end
            direction = fcas_bid_direction(device, bid_type)
            problem = _fcas_direction_problem(device, bid_type, direction)
            isnothing(problem) || push!(problems, "FCASService \"$svc_name\": device \"$dname\" $problem.")
            if bid_type in FCAS_REGULATION_MARKETS && _fcas_ramp_series_positive(device, bid_type) &&
                    !(AustralianElectricityMarkets.get_observed_state(device).initial_mw isa IS.StaticTimeSeriesKey)
                push!(
                    problems,
                    "FCASService \"$svc_name\": device \"$dname\" ($(typeof(device))) carries a " *
                        "positive fcas_agc_ramp_rate_$(string(bid_type)) series but no observed " *
                        "initial MW series; AEMO §6.1's joint ramping constraint needs both.",
                )
            end
        end
    end
    for ((dname, bid_type), svc_names) in services_by_market
        length(svc_names) > 1 && push!(
            problems,
            "device \"$dname\" contributes to $(length(svc_names)) $(string(bid_type)) " *
                "FCASServices ($(join(sort(svc_names), ", "))); a device can offer each FCAS " *
                "market through only one.",
        )
    end
    isempty(problems) || throw(
        ArgumentError(
            "template cannot build $(length(problems)) FCASService contributing device(s):\n  " *
                join(problems, "\n  "),
        ),
    )
    return
end


"""
    check_fcas_requirement_factors(template, sys)

Verifies that every available [`GenericConstraint`](@ref) modeled by `template` gives the regional FCAS terms it
requires ([`get_fcas_requirements`](@ref)) a factor of 1. NEMDE requires FCAS terms in constraint equations to have
factors of 1, and [`read_solved_fcas_prices`](@ref) sums the duals of these constraints without weighting them.

# Arguments
- `template`: `PSI.ProblemTemplate` whose `GenericConstraint` service models are checked.
- `sys`: `PSY.System` to read the constraints from.

# Returns
`nothing`. Throws `ArgumentError` listing every offending term otherwise.
"""
function check_fcas_requirement_factors(template::PSI.ProblemTemplate, sys::PSY.System)
    named = Set{String}()
    has_type_level = false
    for ((name, _), model) in PSI.get_service_models(template)
        PSI.get_component_type(model) == GenericConstraint || continue
        if isempty(name)
            has_type_level = true
        else
            push!(named, name)
        end
    end
    scope = has_type_level ? _constraint_scope(template) : :all
    excluded = has_type_level ? _excluded_constraints(template) : Dict{String, Symbol}()
    problems = String[]
    for gc in PSY.get_components(GenericConstraint, sys)
        PSY.get_available(gc) || continue
        name = PSY.get_name(gc)
        modeled = name in named || (has_type_level && _in_constraint_scope(gc, scope) && !haskey(excluded, name))
        modeled || continue
        required = Set((get_region(r), get_service(r)) for r in get_fcas_requirements(gc))
        for term in get_terms(gc)
            term isa RegionTerm || continue
            (get_region(term), get_bid_type(term)) in required || continue
            get_factor(term) == 1.0 || push!(
                problems,
                "GenericConstraint \"$name\": the $(get_region(term)) $(get_bid_type(term)) term has factor $(get_factor(term)).",
            )
        end
    end
    isempty(problems) || throw(
        ArgumentError(
            "$(length(problems)) FCAS requirement term(s) have a factor other than 1, which NEMDE does not allow and " *
                "the FCAS price reader does not weight:\n  " * join(problems, "\n  "),
        ),
    )
    return
end
