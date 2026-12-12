"""
    attach_mnsp_offers!(sys, db, date_range; intervention = 0) -> Vector{String}

Attaches [`NEMMNSPLink`](@ref), [`NEMMNSPBid`](@ref) (both directions), and
[`NEMMNSPObservedState`](@ref) (forward metered flow) supplemental attributes and time series to
each available MNSP `PSY.AreaInterchange` in `sys`. Throws an `ArgumentError` without modifying
`sys` if any MNSP input is missing, invalid, or changes `ICTYPE` across `date_range`; a repeat call
replaces existing MNSP attributes and series.

# Arguments
- `sys`: the `PowerSystems.System`.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of five-minute interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
A `Vector{String}` of MNSP interconnector names that received offers.
"""
function attach_mnsp_offers!(sys, db, date_range; intervention::Integer = 0)
    step(date_range) == DISPATCH_INTERVAL ||
        _mnsp_fail("MNSP offers require five-minute data, got $(step(date_range))")
    intervals = _dispatch_grid(date_range)
    isempty(intervals) && _mnsp_fail("the range contains no dispatch intervals")
    start_date = first(date_range)

    interchanges = _mnsp_interchanges(sys, db, start_date, last(intervals))
    required = subset(interchanges, :ICTYPE => ByRow(==("MNSP")))
    isempty(required) && return String[]
    _check_mnsp_tables_cached(db)
    links = _mnsp_links(db, required, start_date)
    offers = _mnsp_offers(db, date_range, links, intervals)
    flows = _mnsp_flows(db, date_range, required, intervals, intervention)

    # Every throw is above: `sys` is mutated only below.
    offer_groups = groupby(offers, :LINKID)
    flow_groups = groupby(flows, :INTERCONNECTORID)
    for link in eachrow(links)
        _write_mnsp_link!(sys, link, offer_groups[(link.LINKID,)], flow_groups, intervals)
    end
    return required.INTERCONNECTORID
end


# Whether `v` is a finite real number.
_is_finite_real(v) = v isa Real && isfinite(v)


# Throws an `ArgumentError` for an invalid MNSP input.
function _mnsp_fail(message)
    throw(ArgumentError("attach_mnsp_offers!: " * message))
end


# The available interconnectors of `sys` with their `ICTYPE` at `start_date` and `END_ICTYPE` at `end_stamp`,
# sorted by `INTERCONNECTORID`. Throws on an invalid or changing `ICTYPE`.
function _mnsp_interchanges(sys, db, start_date, end_stamp)
    interchanges = @chain DataFrame(
        [
            (INTERCONNECTORID = get_name(d), device = d, from_area = get_name(get_from_area(d)), to_area = get_name(get_to_area(d)))
                for d in get_components(get_available, AreaInterchange, sys)
        ]; copycols = false
    ) begin
        leftjoin(select(read_interconnector_loss_parameters(db; as_of = start_date), :INTERCONNECTORID, :ICTYPE); on = :INTERCONNECTORID)
        leftjoin(
            select(read_interconnector_loss_parameters(db; as_of = end_stamp), :INTERCONNECTORID, :ICTYPE => :END_ICTYPE);
            on = :INTERCONNECTORID,
        )
        sort(:INTERCONNECTORID)
    end
    for row in eachrow(subset(interchanges, :ICTYPE => ByRow(t -> !coalesce(t in ("MNSP", "REGULATED"), false))))
        _mnsp_fail("$(row.INTERCONNECTORID) has no valid ICTYPE at $start_date")
    end
    isempty(subset(interchanges, [:ICTYPE, :END_ICTYPE] => ByRow((a, b) -> !isequal(a, b)))) ||
        _mnsp_fail("ICTYPE differs between the first and last interval; split the run at the change")
    return interchanges
end


# Throws unless every table the MNSP offers are read from is cached.
function _check_mnsp_tables_cached(db)
    tables = (:MNSP_INTERCONNECTOR, :MNSP_DAYOFFER, :MNSP_BIDOFFERPERIOD, :DISPATCH_MNSPBIDTRK, :DISPATCHINTERCONNECTORRES)
    uncached = filter(t -> !_table_is_cached(db, t), tables)
    isempty(uncached) || _mnsp_fail(
        "required MNSP input tables are not cached: $(join(uncached, ", ")). " *
            "Populate the requested intervals and the offer dates named by DISPATCH_MNSPBIDTRK.",
    )
    return
end


# One row per directional link of the `required` MNSPs, sorted by interconnector and direction. Each
# interconnector must have exactly two links with compatible endpoints and valid losses, capacity and factor.
function _mnsp_links(db, required, start_date)
    registered = innerjoin(required, read_mnsp_links(db; as_of = start_date); on = :INTERCONNECTORID)
    counts = @chain registered begin
        groupby(:INTERCONNECTORID)
        combine(nrow => :n)
        leftjoin(select(required, :INTERCONNECTORID), _; on = :INTERCONNECTORID)
        transform(:n => ByRow(n -> coalesce(n, 0)) => :n)
    end
    for row in eachrow(subset(counts, :n => ByRow(!=(2))))
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) requires two registered directional links, found $(row.n)")
    end
    links = @chain registered begin
        transform(
            [:FROMREGION, :TOREGION, :from_area, :to_area] => ByRow(
                function (f, t, from, to)
                    if f == from && t == to
                        return MNSPDirection.FORWARD
                    elseif f == to && t == from
                        return MNSPDirection.REVERSE
                    else
                        return missing
                    end
                end,
            ) => :direction,
        )
        sort([:INTERCONNECTORID, :direction])
    end
    for row in eachrow(subset(links, :direction => ByRow(ismissing)))
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) link $(row.LINKID) has incompatible endpoints")
    end
    duplicates = @chain links begin
        groupby([:INTERCONNECTORID, :direction])
        combine(nrow => :n)
        subset(:n => ByRow(>(1)))
    end
    for row in eachrow(duplicates)
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) has duplicate $(lowercase(string(row.direction))) links")
    end
    is_positive(v) = v isa Real && isfinite(v) && v > 0
    for column in (:FROM_REGION_TLF, :TO_REGION_TLF, :MAXCAPACITY), row in eachrow(subset(links, column => ByRow(!is_positive)))
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) link $(row.LINKID) has invalid $column")
    end
    for row in eachrow(subset(links, :LHSFACTOR => ByRow(v -> !(v isa Real && isfinite(v)))))
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) link $(row.LINKID) has invalid LHSFACTOR")
    end
    return links
end


# The offers of `links`, sorted by link and interval: every link needs exactly one offer per interval,
# with valid bands, ramp and fixed load.
function _mnsp_offers(db, date_range, links, intervals)
    offers = @chain read_mnsp_offers(db, date_range) begin
        semijoin(links; on = :LINKID)
        sort([:LINKID, :INTERVAL_DATETIME])
    end
    offer_coverage = @chain offers begin
        groupby(:LINKID)
        combine(:INTERVAL_DATETIME => (t -> t == intervals) => :complete, nrow => :n)
        leftjoin(links, _; on = :LINKID)
        transform(:complete => ByRow(c -> coalesce(c, false)) => :complete, :n => ByRow(n -> coalesce(n, 0)) => :n)
    end
    for row in eachrow(subset(offer_coverage, :complete => ByRow(!)))
        _mnsp_fail(
            "MNSP $(row.INTERCONNECTORID) link $(row.LINKID) requires exactly one offer for every interval " *
                "from $(first(intervals)) to $(last(intervals)); found $(row.n) rows for $(length(intervals)) intervals. " *
                "Populate DISPATCH_MNSPBIDTRK and its referenced MNSP_DAYOFFER/MNSP_BIDOFFERPERIOD, including the previous month when required.",
        )
    end
    link_names = Dict(links.LINKID .=> links.INTERCONNECTORID)
    nonnegative(v) = v isa Real && isfinite(v) && v >= 0
    checks = [
        [(:MAXAVAIL, nonnegative), (:RAMPUPRATE, nonnegative)]
        [(column, nonnegative) for column in BAND_AVAIL_COLUMNS]
        [(column, _is_finite_real) for column in PRICE_BAND_COLUMNS]
    ]
    for (column, valid) in checks, row in eachrow(subset(offers, column => ByRow(!valid)))
        _mnsp_fail("MNSP $(link_names[row.LINKID]) link $(row.LINKID) has invalid $column at $(row.INTERVAL_DATETIME)")
    end
    for row in eachrow(subset(offers, :FIXEDLOAD => ByRow(v -> !(ismissing(v) || nonnegative(v)))))
        _mnsp_fail("MNSP $(link_names[row.LINKID]) link $(row.LINKID) has invalid FIXEDLOAD")
    end
    return offers
end


# The metered flow of each `required` MNSP over `intervals`, sorted by interconnector and stamp: the forward
# link of each MNSP also carries the metered flow of the whole range.
function _mnsp_flows(db, date_range, required, intervals, intervention)
    flows = @chain read_interconnector_limits(db, date_range; intervention) begin
        semijoin(required; on = :INTERCONNECTORID)
        sort([:INTERCONNECTORID, :SETTLEMENTDATE])
    end
    flow_coverage = @chain flows begin
        groupby(:INTERCONNECTORID)
        combine([:SETTLEMENTDATE, :METEREDMWFLOW] => ((t, f) -> t == intervals && all(_is_finite_real, f)) => :complete)
        leftjoin(select(required, :INTERCONNECTORID), _; on = :INTERCONNECTORID)
    end
    for row in eachrow(subset(flow_coverage, :complete => ByRow(c -> !coalesce(c, false))))
        _mnsp_fail("MNSP $(row.INTERCONNECTORID) requires finite metered flow for every interval")
    end
    return flows
end


# The name of the `kind` series (`:offer`, `:max_avail`, `:ramp_rate` or `:fixed_load`) of the MNSP link
# direction `direction`, from [`NEM_MNSP_SERIES`](@ref).
function _mnsp_link_series_name(direction::MNSPDirection, kind::Symbol)
    forward = direction == MNSPDirection.FORWARD
    kind === :offer && return forward ? NEM_MNSP_SERIES.forward_offer : NEM_MNSP_SERIES.reverse_offer
    kind === :max_avail && return forward ? NEM_MNSP_SERIES.forward_max_avail : NEM_MNSP_SERIES.reverse_max_avail
    kind === :ramp_rate && return forward ? NEM_MNSP_SERIES.forward_ramp_rate : NEM_MNSP_SERIES.reverse_ramp_rate
    kind === :fixed_load && return forward ? NEM_MNSP_SERIES.forward_fixed_load : NEM_MNSP_SERIES.reverse_fixed_load
    throw(ArgumentError("unknown MNSP link series kind $kind"))
end


# The name of the derived fixed-loading series of `kind` (`:value` or `:invoked`) of the MNSP link
# direction `direction`, from [`NEM_MNSP_FIXED_LOAD_SERIES`](@ref).
function _mnsp_fixed_load_series_name(direction::MNSPDirection, kind::Symbol)
    forward = direction == MNSPDirection.FORWARD
    kind === :value && return forward ? NEM_MNSP_FIXED_LOAD_SERIES.forward_value : NEM_MNSP_FIXED_LOAD_SERIES.reverse_value
    kind === :invoked && return forward ? NEM_MNSP_FIXED_LOAD_SERIES.forward_invoked : NEM_MNSP_FIXED_LOAD_SERIES.reverse_invoked
    throw(ArgumentError("unknown MNSP fixed loading series kind $kind"))
end


# Replaces the supplemental attributes and series of one MNSP `link` (a row of `_mnsp_links`) on its device from
# its offer `rows`; the forward link also writes the observed starting flow from `flow_groups`.
function _write_mnsp_link!(sys, link, rows, flow_groups, timestamps)
    device = link.device
    direction = link.direction
    _remove_link_attributes!(sys, device, direction)
    if direction == MNSPDirection.FORWARD
        for old in (get_supplemental_attributes(NEMMNSPObservedState, device)::Vector{NEMMNSPObservedState})
            remove_supplemental_attribute!(sys, device, old)
        end
        initial = flow_groups[(link.INTERCONNECTORID,)].METEREDMWFLOW
        flow_key = replace_single_series!(
            sys, device, single_series(NEM_MNSP_SERIES.initial_flow, timestamps, Float64.(initial), DISPATCH_INTERVAL),
        )
        add_supplemental_attribute!(sys, device, NEMMNSPObservedState(; initial_flow = flow_key))
    end
    series(kind, values) = replace_single_series!(
        sys, device, single_series(_mnsp_link_series_name(direction, kind), timestamps, values, DISPATCH_INTERVAL),
    )
    offer_key = series(:offer, [_mnsp_offer_curve(row) for row in eachrow(rows)])
    max_avail_key = series(:max_avail, Float64.(rows.MAXAVAIL))
    ramp_key = series(:ramp_rate, Float64.(rows.RAMPUPRATE))
    fixed_key = if all(ismissing, rows.FIXEDLOAD)
        remove_single_series!(sys, device, _mnsp_link_series_name(direction, :fixed_load))
        nothing
    else
        series(:fixed_load, Float64[ismissing(v) ? NaN : Float64(v) for v in rows.FIXEDLOAD])
    end
    add_supplemental_attribute!(
        sys, device,
        NEMMNSPLink(;
            direction, link_id = link.LINKID, from_region_tlf = link.FROM_REGION_TLF,
            to_region_tlf = link.TO_REGION_TLF, lhs_factor = link.LHSFACTOR, max_capacity = link.MAXCAPACITY,
        ),
    )
    add_supplemental_attribute!(
        sys, device,
        NEMMNSPBid(; direction, offer_curves = offer_key, max_avail = max_avail_key, ramp_up = ramp_key, fixed_load = fixed_key),
    )
    return
end


"""
    _remove_link_attributes!(sys, device, direction)

Removes the [`NEMMNSPLink`](@ref) and [`NEMMNSPBid`](@ref) supplemental attributes of `device` for
`direction`.
"""
function _remove_link_attributes!(sys, device, direction::MNSPDirection)
    for T in (NEMMNSPLink, NEMMNSPBid), attribute in collect(get_supplemental_attributes(T, device))
        attribute.direction == direction && remove_supplemental_attribute!(sys, device, attribute)
    end
    return
end


"""
    _mnsp_offer_curve(row) -> PSY.PiecewiseStepData

Builds a 10-band `PiecewiseStepData` from one MNSP offer row, preserving zero-width steps where
`BANDAVAIL` is zero.
"""
function _mnsp_offer_curve(row)
    avail = Float64[row[column] for column in BAND_AVAIL_COLUMNS]
    prices = Float64[row[column] for column in PRICE_BAND_COLUMNS]
    return PiecewiseStepData([0.0; cumsum(avail)], prices)
end
