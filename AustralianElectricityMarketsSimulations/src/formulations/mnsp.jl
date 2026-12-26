# The values of the time series behind `key` on `device`, in order.
function _series_values(device, key::IS.TimeSeriesKey)
    ts::PSY.SingleTimeSeries = IS.get_time_series(device, key)
    return collect(values(PSY.get_time_series_array(device, ts)))
end


# Throws an `ArgumentError` naming `device` unless its derived fixed-loading series are attached and its bids'
# fixed-loading keys are named as the writer names them.
function _require_mnsp_fixed_loads(device::PSY.AreaInterchange)
    for dir in MNSP_DIRECTIONS
        bid = mnsp_bid(device, dir)
        (isnothing(bid) || isnothing(bid.fixed_load)) && continue
        bid.fixed_load isa IS.StaticTimeSeriesKey &&
            _require_key_name(device, bid.fixed_load, getproperty(NEM_MNSP_SERIES, Symbol(dir, "_fixed_load")))
    end
    for dir in MNSP_DIRECTIONS, kind in (:value, :invoked)
        name = getproperty(NEM_MNSP_FIXED_LOAD_SERIES, Symbol(dir, "_", kind))
        PSY.has_time_series(device, PSY.SingleTimeSeries, name) || throw(
            ArgumentError(
                "AreaInterchange \"$(PSY.get_name(device))\" has no derived MNSP fixed loading \"$name\"; " *
                    "its NEMDE inputs are written by nem_system, so build the system with it before the formulation",
            ),
        )
    end
    return
end


# The `NEMMNSPLink` of `device` for `direction`, or `nothing` when it has none.
function _mnsp_link(device::PSY.AreaInterchange, direction::AbstractString)
    dir = direction == "forward" ? MNSPDirection.FORWARD : MNSPDirection.REVERSE
    links = [l for l in (PSY.get_supplemental_attributes(NEMMNSPLink, device)::Vector{NEMMNSPLink}) if l.direction == dir]
    isempty(links) && return nothing
    length(links) == 1 || throw(
        ArgumentError("AreaInterchange \"$(PSY.get_name(device))\" carries $(length(links)) NEMMNSPLink for its $direction link; it requires one."),
    )
    return only(links)
end


# Whether `device`'s `direction` bid holds `field` as a key, which must be named `expected`.
function _mnsp_key_present(device::PSY.AreaInterchange, direction::AbstractString, field::Symbol, expected::AbstractString)
    bid = mnsp_bid(device, direction)
    isnothing(bid) && return false
    key = getproperty(bid, field)
    key isa IS.StaticTimeSeriesKey || return false
    _require_key_name(device, key, expected)
    return true
end


# The `(field, suffix)` of each `NEMMNSPBid` key an MNSP link carries; the suffix names its series in `NEM_MNSP_SERIES`.
const _MNSP_BID_KEYS = ((:offer_curves, "offer"), (:max_avail, "max_avail"), (:ramp_up, "ramp_rate"))


# Whether each of `device`'s MNSP keys is attached, in `MNSP_DIRECTIONS` order per `_MNSP_BID_KEYS`, then the initial flow.
function _mnsp_offer_series_present(device::PSY.AreaInterchange)
    bids = [
        _mnsp_key_present(device, dir, field, getproperty(NEM_MNSP_SERIES, Symbol(dir, "_", suffix)))
            for dir in MNSP_DIRECTIONS, (field, suffix) in _MNSP_BID_KEYS
    ]
    observed = PSY.get_supplemental_attributes(NEMMNSPObservedState, device)::Vector{NEMMNSPObservedState}
    initial = !isempty(observed) && only(observed).initial_flow isa IS.StaticTimeSeriesKey
    initial && _require_key_name(device, only(observed).initial_flow, NEM_MNSP_SERIES.initial_flow)
    return vec(bids), initial
end


"""
    _has_mnsp_offers(device) -> Bool

Returns `true` when `device` carries both links' offer, availability, and ramp-rate series keys and
an observed `initial_flow` key, `false` otherwise.
"""
function _has_mnsp_offers(device::PSY.AreaInterchange)
    bids, initial = _mnsp_offer_series_present(device)
    return all(bids) && initial
end


"""
    _has_flow_limit_series(device) -> Bool

Whether `device` carries a time-series flow limit in either direction, from its [`NEMInterconnectorLimits`](@ref).
"""
function _has_flow_limit_series(device::PSY.AreaInterchange)
    limits = _interconnector_limits(device)
    isnothing(limits) && return false
    return limits.from_to_limit isa IS.StaticTimeSeriesKey || limits.to_from_limit isa IS.StaticTimeSeriesKey
end


"""
    _mnsp_link_tlfs(device, direction) -> NamedTuple

The `from` and `to` loss factors of `device`'s `direction` link, as recorded by `attach_mnsp_offers!` in its
[`NEMMNSPLink`](@ref). Throws `ArgumentError` when either is not positive.
"""
function _mnsp_link_tlfs(device::PSY.AreaInterchange, direction::AbstractString)
    link = _mnsp_link(device, direction)
    tlfs = isnothing(link) ? (nothing, nothing) : (link.from_region_tlf, link.to_region_tlf)
    all(t -> t isa Real && t > 0, tlfs) || throw(
        ArgumentError(
            "AreaInterchange \"$(PSY.get_name(device))\" has MNSP offers but no positive " *
                "from_region_tlf and to_region_tlf for its $direction link in its NEMMNSPLink",
        ),
    )
    return (from = Float64(tlfs[1]), to = Float64(tlfs[2]))
end


# The offer and availability series each link direction's parameters read; the direction is the key meta.
_mnsp_offer_series(dir::AbstractString) = getproperty(NEM_MNSP_SERIES, Symbol(dir, "_offer"))
_mnsp_max_avail_series(dir::AbstractString) = getproperty(NEM_MNSP_SERIES, Symbol(dir, "_max_avail"))


function PSI.get_multiplier_value(
        ::MNSPBandWidthParameter, ::PSY.AreaInterchange, ::NEMInterconnectorLoss,
    )
    return 1.0
end


function PSI.get_multiplier_value(::MNSPLossAreaParameter, ::PSY.AreaInterchange, ::NEMInterconnectorLoss)
    return 1.0
end


function PSI.get_multiplier_value(::MNSPMaxAvailParameter, ::PSY.AreaInterchange, ::NEMInterconnectorLoss)
    return 1.0
end


# A band-width parameter's band axis: `_mnsp_band_labels` of the links carrying the series.
function PSI.calc_additional_axes(
        container::PSI.OptimizationContainer, ::MNSPBandWidthParameter,
        devices::Union{Vector{PSY.AreaInterchange}, IS.FlattenIteratorWrapper{PSY.AreaInterchange}},
        ::PSI.DeviceModel{PSY.AreaInterchange, NEMInterconnectorLoss},
    )
    scratch = _build_stage_state(container)
    isnothing(scratch.mnsp_band_labels) && (scratch.mnsp_band_labels = _mnsp_band_labels(devices))
    return (scratch.mnsp_band_labels,)
end


"""
    _mnsp_band_labels(devices) -> Vector{String}

Band labels `"1"` to `"n"`, `n` the most bands any link of an MNSP in `devices` offers over the
whole of its offer curves.
"""
function _mnsp_band_labels(devices)
    n = 1
    for d in devices, dir in MNSP_DIRECTIONS
        _has_mnsp_offers(d) || continue
        curves = _series_values(d, mnsp_bid(d, dir).offer_curves)
        n = max(n, maximum(c -> length(PSY.get_y_coords(c)), curves))
    end
    return string.(1:n)
end


"""
    _mnsp_link_bound(model::InterconnectorLossModel, direction) -> Float64

Returns the non-negative flow extent of `model`'s loss-model breakpoint domain in `direction`, in
system-base per-unit.
"""
function _mnsp_link_bound(model::InterconnectorLossModel, direction::AbstractString)
    extent = direction == "forward" ? last(model.breakpoints) : -first(model.breakpoints)
    return max(0.0, extent)
end
_mnsp_link_bound(device::PSY.AreaInterchange, direction::AbstractString) = _mnsp_link_bound(_loss_model(device), direction)


"""
    _add_mnsp_link_variables!(container, devices, device_model, loss_models)

Adds MNSP offer, availability, and operating parameters (with [`NEMInitialFlow`](@ref) initial
conditions in closed-loop runs), [`MNSPSlack`](@ref) variables, directional flow, band, loss, and
direction-indicator variables, and regional `ActivePowerBalance` terms for each device in `devices`
carrying MNSP offers.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `devices`: the `PSY.AreaInterchange` devices of the formulation.
- `device_model`: the `PSI.DeviceModel` for `devices`.
- `loss_models`: prebuilt loss models keyed by interconnector name.

# Returns
`nothing`.
"""
function _add_mnsp_link_variables!(container::PSI.OptimizationContainer, devices, device_model, loss_models)
    mnsp = filter(_has_mnsp_offers, collect(devices))
    scratch = _build_stage_state(container)
    scratch.mnsp_names = Set(PSY.get_name.(mnsp))
    isempty(mnsp) && return
    foreach(_require_mnsp_fixed_loads, mnsp)
    time_steps = PSI.get_time_steps(container)
    names = PSY.get_name.(mnsp)
    jm = PSI.get_jump_model(container)
    labels = _mnsp_band_labels(mnsp)
    scratch.mnsp_band_labels = labels
    directions = collect(MNSP_DIRECTIONS)

    for dir in MNSP_DIRECTIONS
        _add_time_series_parameters!(
            container, MNSPBandWidthParameter, devices, device_model;
            meta = dir, time_series_name = _mnsp_offer_series(dir),
        )
        _add_time_series_parameters!(
            container, MNSPMaxAvailParameter, devices, device_model;
            meta = dir, time_series_name = _mnsp_max_avail_series(dir),
        )
    end
    closed_loop = _closed_loop(container)
    for (meta, series) in _MNSP_OPERATING_SERIES
        # A closed-loop run carries the starting flow as an initial condition.
        closed_loop && meta == "initial_flow" && continue
        _add_time_series_parameters!(container, MNSPOperatingParameter, mnsp, device_model; meta, time_series_name = series)
    end
    closed_loop && _add_initial_flow!(container, mnsp)
    _add_time_series_parameters!(
        container, MNSPLossAreaParameter, mnsp, device_model; time_series_name = NEM_MNSP_SERIES.initial_flow,
    )
    _add_mnsp_limit_variables!(container, mnsp)
    link_var = PSI.add_variable_container!(
        container, MNSPLinkFlowVariable(), PSY.AreaInterchange, names, directions, time_steps,
    )
    direction_var = PSI.add_variable_container!(
        container, MNSPLinkDirectionVariable(), PSY.AreaInterchange, names, time_steps,
    )
    link_loss = PSI.add_variable_container!(
        container, MNSPLinkLossVariable(), PSY.AreaInterchange, names, directions, time_steps,
    )
    to_loss = PSI.add_variable_container!(
        container, MNSPToAreaLossVariable(), PSY.AreaInterchange, names, directions, time_steps,
    )
    band_var = Dict(
        dir => PSI.add_variable_container!(
            container, MNSPLinkBandVariable(), PSY.AreaInterchange, names, labels, time_steps; meta = dir,
        ) for dir in MNSP_DIRECTIONS
    )
    expr = PSI.get_expression(container, PSI.ActivePowerBalance(), PSY.Area)

    for d in mnsp
        name = PSY.get_name(d)
        lower_loss, upper_loss = _loss_range(d, loss_models[name])
        tlf = Dict(dir => _mnsp_link_tlfs(d, dir) for dir in MNSP_DIRECTIONS)
        bound = Dict(dir => _mnsp_link_bound(loss_models[name], dir) for dir in MNSP_DIRECTIONS)
        area = (forward = PSY.get_name(PSY.get_from_area(d)), reverse = PSY.get_name(PSY.get_to_area(d)))
        other = (forward = area.reverse, reverse = area.forward)
        for t in time_steps
            direction_var[name, t] = JuMP.@variable(jm; binary = true, base_name = "MNSPLinkDirectionVariable_{$name,$t}")
            for dir in MNSP_DIRECTIONS
                for label in labels
                    band_var[dir][name, label, t] = JuMP.@variable(
                        jm, lower_bound = 0.0, base_name = "MNSPLinkBandVariable_{$name,$dir,$label,$t}",
                    )
                end
                q = link_var[name, dir, t] = JuMP.@variable(
                    jm, lower_bound = 0.0, upper_bound = bound[dir],
                    base_name = "MNSPLinkFlowVariable_{$name,$dir,$t}",
                )
                loss = link_loss[name, dir, t] = JuMP.@variable(
                    jm, lower_bound = lower_loss, upper_bound = upper_loss,
                    base_name = "MNSPLinkLossVariable_{$name,$dir,$t}",
                )
                to_part = to_loss[name, dir, t] = JuMP.@variable(jm, base_name = "MNSPToAreaLossVariable_{$name,$dir,$t}")
                sender, receiver = getproperty(area, Symbol(dir)), getproperty(other, Symbol(dir))
                JuMP.add_to_expression!(expr[sender, t], -(tlf[dir].from - 1.0), q)
                JuMP.add_to_expression!(expr[receiver, t], tlf[dir].to - 1.0, q)
                # The area supplying the losses follows the starting flow, not the direction dispatched.
                from_tlf, to_tlf = dir == "forward" ? (tlf[dir].from, tlf[dir].to) : (tlf[dir].to, tlf[dir].from)
                JuMP.add_to_expression!(expr[area.forward, t], -from_tlf, loss)
                JuMP.add_to_expression!(expr[area.forward, t], from_tlf, to_part)
                JuMP.add_to_expression!(expr[area.reverse, t], -to_tlf, to_part)
            end
        end
    end
    return
end


# The devices of `devices` whose offers `_add_mnsp_link_variables!` of this build modelled.
function _modeled_mnsp(container::PSI.OptimizationContainer, devices)
    names = _build_stage_state(container).mnsp_names
    return [d for d in devices if PSY.get_name(d) in names]
end


# The MW a link delivers, which its offer, availability and fixed loading refer to: its flow, less its losses where
# the receiving area supplies them. The flow already leaves out losses the sending area supplies.
function _mnsp_delivered_flow(container::PSI.OptimizationContainer, name, dir::AbstractString, t)
    flow = PSI.get_variable(container, MNSPLinkFlowVariable(), PSY.AreaInterchange)[name, dir, t]
    to_part = PSI.get_variable(container, MNSPToAreaLossVariable(), PSY.AreaInterchange)[name, dir, t]
    dir == "forward" && return flow - to_part
    return flow - (PSI.get_variable(container, MNSPLinkLossVariable(), PSY.AreaInterchange)[name, dir, t] - to_part)
end


"""
    _add_mnsp_link_constraints!(container, devices, loss_models)

Sets MNSP [`MNSPLinkBandVariable`](@ref) upper bounds from [`MNSPBandWidthParameter`](@ref) and adds
[`MNSPLinkConstraint`](@ref) rows (`"band"`, `"max_avail"`, `"direction"`, `"loss|lb"`, `"loss|ub"`,
`"loss_area|..."`, `"flow"`, and `"loss_split"`) for each modelled MNSP in `devices`.

# Returns
`nothing`.
"""
function _add_mnsp_link_constraints!(container::PSI.OptimizationContainer, devices, loss_models)
    mnsp = _modeled_mnsp(container, devices)
    isempty(mnsp) && return
    time_steps = PSI.get_time_steps(container)
    names = PSY.get_name.(mnsp)
    base_power = PSI.get_base_power(container)
    inv_base = 1.0 / base_power
    jm = PSI.get_jump_model(container)
    labels = collect(axes(PSI.get_variable(container, MNSPLinkBandVariable(), PSY.AreaInterchange, "forward"), 2))
    directions = collect(MNSP_DIRECTIONS)

    link_var = PSI.get_variable(container, MNSPLinkFlowVariable(), PSY.AreaInterchange)
    direction_var = PSI.get_variable(container, MNSPLinkDirectionVariable(), PSY.AreaInterchange)
    link_loss = PSI.get_variable(container, MNSPLinkLossVariable(), PSY.AreaInterchange)
    to_loss = PSI.get_variable(container, MNSPToAreaLossVariable(), PSY.AreaInterchange)
    flow_var = PSI.get_variable(container, PSI.FlowActivePowerVariable(), PSY.AreaInterchange)
    loss_var = PSI.get_variable(container, InterconnectorLossVariable(), PSY.AreaInterchange)
    band_var = Dict(dir => PSI.get_variable(container, MNSPLinkBandVariable(), PSY.AreaInterchange, dir) for dir in MNSP_DIRECTIONS)
    width_keys = Dict(dir => PSI.ParameterKey(MNSPBandWidthParameter, PSY.AreaInterchange, dir) for dir in MNSP_DIRECTIONS)
    max_avail = Dict(
        dir => PSI.get_parameter(container, MNSPMaxAvailParameter(), PSY.AreaInterchange, dir)
            for dir in MNSP_DIRECTIONS
    )
    container_for(meta) = PSI.add_constraints_container!(
        container, MNSPLinkConstraint(), PSY.AreaInterchange, names, directions, time_steps; meta,
    )
    band_con = container_for("band")
    avail_con = container_for("max_avail")
    direction_con = container_for("direction")
    loss_lb_con = container_for("loss|lb")
    loss_ub_con = container_for("loss|ub")
    link_con = PSI.add_constraints_container!(
        container, MNSPLinkConstraint(), PSY.AreaInterchange, names, time_steps; meta = "flow",
    )
    area_con = Dict(meta => container_for("loss_area|$meta") for meta in ("from_lb", "from_ub", "to_lb", "to_ub"))
    from_area_supplies, _ = _ts_parameter_accessor(container, MNSPLossAreaParameter, PSY.AreaInterchange)
    split_con = PSI.add_constraints_container!(
        container, MNSPLinkConstraint(), PSY.AreaInterchange, names, time_steps; meta = "loss_split",
    )

    loss_surplus = PSI.get_variable(container, MNSPSlack(), PSY.AreaInterchange, "losses|surplus")
    loss_deficit = PSI.get_variable(container, MNSPSlack(), PSY.AreaInterchange, "losses|deficit")

    width_ctxs = Dict(dir => _upper_bound_target_context(container, width_keys[dir]) for dir in MNSP_DIRECTIONS)
    width_label_indices = Dict(dir => Int[width_ctxs[dir].label_lookup[label] for label in labels] for dir in MNSP_DIRECTIONS)

    for d in mnsp
        name = PSY.get_name(d)
        loss_model = loss_models[name]
        lower_loss, upper_loss = _loss_range(d, loss_model)
        bound = Dict(dir => _mnsp_link_bound(loss_model, dir) for dir in MNSP_DIRECTIONS)
        avails = Dict(dir => PSI.get_parameter_column_refs(max_avail[dir], name) for dir in MNSP_DIRECTIONS)
        avail_mult = Dict(dir => PSI.get_multiplier_array(max_avail[dir]) for dir in MNSP_DIRECTIONS)
        width_rows = Dict(
            dir => (
                width_ctxs[dir].param_lookup[_psi_get_ts_uuid(width_ctxs[dir].attributes, name)],
                width_ctxs[dir].mult_lookup[name],
            ) for dir in MNSP_DIRECTIONS
        )
        for t in time_steps
            forward_on = direction_var[name, t]
            for dir in MNSP_DIRECTIONS
                q = link_var[name, dir, t]
                delivered = _mnsp_delivered_flow(container, name, dir, t)
                bands = band_var[dir]
                wctx = width_ctxs[dir]
                param_row, mult_row = width_rows[dir]
                for (label, additional_index) in zip(labels, width_label_indices[dir])
                    _register_upper_bound_target!(wctx, param_row, mult_row, additional_index, t, bands[name, label, t], inv_base)
                end
                offer_slack = PSI.get_variable(container, MNSPSlack(), PSY.AreaInterchange, "offer|$dir")[name, t]
                avail_slack = PSI.get_variable(container, MNSPSlack(), PSY.AreaInterchange, "max_avail|$dir")[name, t]
                band_con[name, dir, t] = JuMP.@constraint(jm, sum(bands[name, label, t] for label in labels) + offer_slack == delivered)
                avail_con[name, dir, t] = JuMP.@constraint(jm, delivered - avail_slack <= avail_mult[dir][name, t] * avails[dir][t] / base_power)
                on = dir == "forward" ? forward_on : 1 - forward_on
                direction_con[name, dir, t] = JuMP.@constraint(jm, q <= bound[dir] * on)
                loss = link_loss[name, dir, t]
                loss_lb_con[name, dir, t] = JuMP.@constraint(jm, loss >= lower_loss * on)
                loss_ub_con[name, dir, t] = JuMP.@constraint(jm, loss <= upper_loss * on)
                to_part, from_on = to_loss[name, dir, t], from_area_supplies(name, t)
                area_con["from_lb"][name, dir, t] = JuMP.@constraint(jm, loss - to_part >= lower_loss * from_on)
                area_con["from_ub"][name, dir, t] = JuMP.@constraint(jm, loss - to_part <= upper_loss * from_on)
                area_con["to_lb"][name, dir, t] = JuMP.@constraint(jm, to_part >= lower_loss * (1.0 - from_on))
                area_con["to_ub"][name, dir, t] = JuMP.@constraint(jm, to_part <= upper_loss * (1.0 - from_on))
            end
            link_con[name, t] = JuMP.@constraint(
                jm, flow_var[name, t] == link_var[name, "forward", t] - link_var[name, "reverse", t]
            )
            split_con[name, t] = JuMP.@constraint(
                jm,
                link_loss[name, "forward", t] + link_loss[name, "reverse", t] -
                    loss_surplus[name, t] + loss_deficit[name, t] == loss_var[name, t]
            )
        end
    end
    return
end


"""
    _add_mnsp_band_costs!(container, devices)

Prices [`MNSPLinkBandVariable`](@ref) quantities at each link's `band_prices` and adds
[`MNSPSlack`](@ref) violation penalties to the invariant objective for each modelled MNSP in
`devices`.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `devices`: the `PSY.AreaInterchange` devices of the formulation.

# Returns
`nothing`.
"""
function _add_mnsp_band_costs!(container::PSI.OptimizationContainer, devices)
    mnsp = _modeled_mnsp(container, devices)
    isempty(mnsp) && return
    labels = axes(PSI.get_variable(container, MNSPLinkBandVariable(), PSY.AreaInterchange, "forward"), 2)
    base_power = PSI.get_base_power(container)
    resolution = PSI.get_resolution(container)
    scale = base_power * interval_hours(resolution)
    time_steps = PSI.get_time_steps(container)
    invariant = _invariant_objective(container)
    for dir in MNSP_DIRECTIONS
        bands = PSI.get_variable(container, MNSPLinkBandVariable(), PSY.AreaInterchange, dir)
        for device in mnsp
            name = PSY.get_name(device)
            prices = mnsp_bid(device, dir).band_prices
            isnothing(prices) && throw(ArgumentError("$name has no MNSP $dir band prices; run the NEMDE input stage."))
            for t in time_steps, (b, label) in enumerate(labels)
                JuMP.add_to_expression!(invariant, scale * prices[b], bands[name, label, t])
            end
        end
    end
    _add_mnsp_limit_costs!(container, mnsp)
    return
end
