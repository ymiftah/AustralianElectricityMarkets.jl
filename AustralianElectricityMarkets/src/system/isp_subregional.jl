# Synchronous area of a NEM region: Tasmania is its own, the rest is the mainland.
_synchronous_area(region) = region == "TAS1" ? "TASMANIA" : "MAINLAND"

# The ISP line among `candidates` (indices into `names`) that takes a nodal branch between substations `a` and `b`, and
# whether that choice is ambiguous: the only candidate; else the one whose cut-set holds `a` or `b` (an MNSP line
# absorbs the branch); else the only AC (non-MNSP) candidate without a cut-set, else the only AC candidate. An ambiguous
# branch stays on the first AC candidate; the index is 0 when the pair has no AC line.
function _isp_branch_line(candidates::Vector{Int}, names, cutsets, mnsp, a::AbstractString, b::AbstractString)
    length(candidates) == 1 && return (only(candidates), false)
    for i in candidates
        cut = get(cutsets, names[i], nothing)
        !isnothing(cut) && (a in cut || b in cut) && return (i, false)
    end
    ac = [i for i in candidates if !(names[i] in mnsp)]
    open = [i for i in ac if !haskey(cutsets, names[i])]
    length(open) == 1 && return (only(open), false)
    length(ac) == 1 && return (only(ac), false)
    return (isempty(ac) ? 0 : first(ac), true)
end

# IDs of the NEMWEB MNSP interconnectors: those of type MNSP in force at `first(date_range)` and those with a link in
# `MNSP_INTERCONNECTOR` (which still lists Directlink and Murraylink, now registered as regulated).
function _isp_mnsp_ids(db, date_range)::Set{String}
    interconnectors = read_interconnectors(db, date_range)
    ids = Set{String}(String.(interconnectors.INTERCONNECTORID[coalesce.(interconnectors.ICTYPE, "") .== "MNSP"]))
    if AustralianElectricityMarkets.Readers._table_is_cached(db, :MNSP_INTERCONNECTOR)
        union!(ids, String.(read_mnsp_links(db; as_of = DateTime(first(date_range))).INTERCONNECTORID))
    end
    return ids
end

# Everything `nem_system` and `isp_line_equivalents` share: the grid tables, the node of each bus, and the
# equivalent of the nodal branches that cross each ISP line.
function _isp_topology(db, cfg::ISPSubregionalConfiguration, units, mnsp, date_range)
    AEM = AustralianElectricityMarkets
    snapshot = cfg.snapshot
    buses = read_grid_buses(db; snapshot)
    lines = _lines_in_service(read_grid_lines(db; snapshot), date_range)
    transformers = read_grid_transformers(db; snapshot)
    dclinks = read_grid_dclinks(db; snapshot)
    nodes = read_isp_nodes(db; cfg.scenario)
    isp_lines = read_isp_lines(db; cfg.scenario)
    placement = AEM.unit_bus_map(db, units; snapshot, cfg.overrides, cfg.connection_points)
    node_map = AEM._isp_node_bus_map(
        buses, lines, transformers, placement, nodes, read_isp_unit_nodes(db; cfg.scenario),
        AEM._read_isp_node_overrides(cfg.node_overrides),
    )
    node_of = Dict{String, String}(zip(node_map.bus_name, node_map.isp_node))
    node_of_id = Dict{Int, String}(id => node_of[name] for (id, name) in zip(buses.bus_id, buses.bus_name))

    pair(a, b) = a < b ? (a, b) : (b, a)
    by_pair = Dict{Tuple{String, String}, Vector{Int}}()
    for (i, r) in enumerate(eachrow(isp_lines))
        push!(get!(by_pair, pair(r.node_from, r.node_to), Int[]), i)
    end
    cutsets = AEM._read_isp_line_cutsets(cfg.line_cutsets)
    substation_of = Dict{Int, String}(zip(buses.bus_id, buses.substation_id))
    # Per ISP line: Σ 1/x, Σ 1/r, whether any branch has no resistance, Σ rating and the branch count.
    acc = Dict{Int, NamedTuple{(:y, :g, :zero_r, :rating, :n), Tuple{Float64, Float64, Bool, Float64, Int}}}()
    unmatched = 0
    ambiguous = String[]
    absorbed = zeros(Int, nrow(isp_lines))
    for df in (lines, transformers), r in eachrow(df)
        a, b = node_of_id[r.from_bus], node_of_id[r.to_bus]
        a == b && continue
        key = pair(a, b)
        if !haskey(by_pair, key)
            unmatched += 1
            continue
        end
        i, unsure = _isp_branch_line(by_pair[key], isp_lines.line, cutsets, mnsp, substation_of[r.from_bus], substation_of[r.to_bus])
        unsure && push!(ambiguous, "$(substation_of[r.from_bus])-$(substation_of[r.to_bus])")
        if i == 0 || isp_lines.line[i] in mnsp
            i > 0 && (absorbed[i] += 1)
            continue
        end
        cur = get(acc, i, (y = 0.0, g = 0.0, zero_r = false, rating = 0.0, n = 0))
        zero_r = cur.zero_r || r.r_pu <= 0
        acc[i] = (
            y = cur.y + 1 / max(Float64(r.x_pu), 1.0e-9), g = zero_r ? 0.0 : cur.g + 1 / Float64(r.r_pu),
            zero_r, rating = cur.rating + Float64(r.rating_mva), n = cur.n + 1,
        )
    end
    isempty(ambiguous) || @warn "$(length(ambiguous)) nodal branch(es) cross a node pair with several ISP lines and match none of their cut-sets and no single AC line; they stay on the first AC line, or are dropped when the pair has none: $(join(ambiguous, ", "))"
    # A DC link joins the ISP line named like its interconnector, else the only line between its two nodes. A link
    # whose ends are in one node is internal to it and is not attached.
    dc_of = Dict{Int, Any}()
    dc_count = zeros(Int, nrow(isp_lines))
    dc_internal = String[]
    dc_unattached = String[]
    for r in eachrow(dclinks)
        a, b = node_of_id[r.from_bus], node_of_id[r.to_bus]
        if a == b
            push!(dc_internal, "$(r.name) ($(r.interconnector_id)) in $a")
            continue
        end
        candidates = get(by_pair, pair(a, b), Int[])
        named = [i for i in candidates if isp_lines.line[i] == coalesce(r.interconnector_id, "")]
        i = !isempty(named) ? first(named) : (length(candidates) == 1 ? only(candidates) : nothing)
        if isnothing(i)
            push!(dc_unattached, "$(r.name) ($(r.interconnector_id)) $a-$b")
            continue
        end
        dc_count[i] += 1
        get!(dc_of, i, r)
    end
    rows = NamedTuple[]
    for (i, r) in enumerate(eachrow(isp_lines))
        a = get(acc, i, nothing)
        push!(
            rows, (
                isp_line = r.line, node_from = r.node_from, node_to = r.node_to,
                x_pu = isnothing(a) ? missing : 1 / a.y,
                r_pu = isnothing(a) ? missing : (a.zero_r ? 0.0 : 1 / a.g),
                rating_mva = isnothing(a) ? 0.0 : a.rating, n_branches = isnothing(a) ? 0 : a.n,
                n_dc_links = dc_count[i], mnsp = r.line in mnsp, n_absorbed = absorbed[i],
            )
        )
    end
    equivalents = DataFrame(rows)
    return (; buses, nodes, placement, node_of, node_of_id, equivalents, dc_of, unmatched, dc_internal, dc_unattached)
end

"""
    isp_line_equivalents(db, cfg::ISPSubregionalConfiguration; date_range)::DataFrame

Reduces the nodal branches of the grid cache to the ISP lines. The nodal lines and transformers whose end
buses map to the two nodes of an ISP line (in either direction, see [`isp_node_bus_map`](@ref)) are taken in
parallel: `x = 1 / Σ(1/x_i)`, `r` likewise (zero when any branch has zero resistance) and the rating is the
sum. Where several ISP lines join the same two nodes, each crossing branch goes to the line whose cut-set
(the `line_cutsets` CSV of the configuration) holds one of its end substations, else to the only line without a cut-set
entry, else to the only AC line; a branch that is still ambiguous stays on the first AC line and a warning counts it.
An ISP line named like a NEMWEB MNSP interconnector (type `MNSP`, or listed in `MNSP_INTERCONNECTOR`) is a controllable
HVDC line in [`nem_system`](@ref AustralianElectricityMarkets.nem_system): the branches its cut-set claims are
absorbed by it, count in `n_absorbed` and enter no equivalent, and no unmatched branch goes to it.

# Arguments
- `db::AEMDB`: an `AEMDB` connection.
- `cfg::ISPSubregionalConfiguration`: the configuration whose snapshot, scenario and overrides apply.
- `date_range`: half-open range of interval-ending stamps over which units are read for placement. Grid lines
  whose `in_service_from` date is after `Date(first(date_range))` are left out of the equivalents.

# Returns
A `DataFrame` with one row per ISP line: `isp_line`, `node_from`, `node_to`, `x_pu` and `r_pu` (per unit
on the system base, `missing` when no nodal branch crosses the line), `rating_mva` (the unscaled sum),
`n_branches`, `n_dc_links` (DC links joining the same two nodes), `mnsp` (whether the line is an MNSP) and
`n_absorbed` (branches absorbed by an MNSP line).
"""
function AustralianElectricityMarkets.isp_line_equivalents(db, cfg::ISPSubregionalConfiguration; date_range)::DataFrame
    return _isp_topology(db, cfg, read_units(db, date_range), _isp_mnsp_ids(db, date_range), date_range).equivalents
end

const _ISP_LINE_LIMITS = (:iasr, :thermal)
const _ISP_LINE_LOSSES = (:iasr, :reduced)
const _ISP_CONDITIONS = (:peak_demand, :summer_typical, :winter_reference)

function _check_isp_line_options(cfg::ISPSubregionalConfiguration)
    cfg.line_limits in _ISP_LINE_LIMITS ||
        throw(ArgumentError("line_limits must be one of $(_ISP_LINE_LIMITS), got $(repr(cfg.line_limits))"))
    cfg.losses in _ISP_LINE_LOSSES ||
        throw(ArgumentError("losses must be one of $(_ISP_LINE_LOSSES), got $(repr(cfg.losses))"))
    cfg.condition in _ISP_CONDITIONS ||
        throw(ArgumentError("condition must be one of $(_ISP_CONDITIONS), got $(repr(cfg.condition))"))
    return nothing
end

# IASR forward and reverse limit (MW) and loss coefficients of each row of the line equivalents `eq`, `missing`
# where the line has no IASR value or the configuration does not ask for it.
function _isp_iasr_values(db, cfg::ISPSubregionalConfiguration, eq::DataFrame)
    n = nrow(eq)
    col() = Vector{Union{Float64, Missing}}(missing, n)
    values = (forward = col(), reverse = col(), linear = col(), quadratic = col())
    (cfg.line_limits === :iasr || cfg.losses === :iasr) || return values
    limits = read_iasr_line_limits(db)
    losses = read_iasr_line_losses(db)
    if ismissing(limits) || ismissing(losses)
        throw(
            ArgumentError(
                "the ISP cache has no IASR tables, which line_limits = :iasr and losses = :iasr read; load them with " *
                    "`populate_iasr(config, workbook_path)` of AustralianElectricityMarketsData, or pass " *
                    "line_limits = :thermal and losses = :reduced"
            )
        )
    end
    at = Dict(r.line => r for r in eachrow(limits) if r.condition == String(cfg.condition))
    loss_of = Dict(r.line => r for r in eachrow(losses))
    for (i, line) in enumerate(eq.isp_line)
        if cfg.line_limits === :iasr && haskey(at, line)
            values.forward[i], values.reverse[i] = at[line].forward_mw, at[line].reverse_mw
        end
        if cfg.losses === :iasr && haskey(loss_of, line)
            values.linear[i], values.quadratic[i] = loss_of[line].linear_coefficient, loss_of[line].quadratic_coefficient
        end
    end
    return values
end

# One bus per ISP node in the layout of `get_bus_dataframe`; one REF node per synchronous area.
function _isp_bus_dataframe(nodes)
    orphans = nodes.node[ismissing.(nodes.region)]
    isempty(orphans) || throw(ArgumentError("ISP nodes without a region: $(join(orphans, ", "))"))
    nodes = sort(nodes, :node)
    region = AustralianElectricityMarkets._isp_region_id.(nodes.region)
    refs = Set{String}()
    for area in ("MAINLAND", "TASMANIA")
        candidates = [i for i in 1:nrow(nodes) if _synchronous_area(region[i]) == area && nodes.is_reference[i]]
        isempty(candidates) && continue
        # Prefer NSW1 on the mainland, else the first reference node by name.
        preferred = [i for i in candidates if region[i] == "NSW1"]
        push!(refs, nodes.node[isempty(preferred) ? first(candidates) : first(preferred)])
    end
    return DataFrame(
        bus_id = 1:nrow(nodes), name = nodes.node, region = region,
        base_voltage = 330.0, angle = 0.0, magnitude = 1.0, voltage_limits_min = 0.9, voltage_limits_max = 1.1,
        bustype = [n in refs ? ACBusTypes.REF : ACBusTypes.PQ for n in nodes.node],
    )
end

"""
    nem_system(db, cfg::ISPSubregionalConfiguration; date_range, time_series_in_memory = true, kwargs...)

Builds an energy-only `PowerSystems.System` on the ISP sub-regional topology with ISP 2025 generator
operating costs and no [`NEMUnitData`](@ref). There is one `Area` per region and one `ACBus` per ISP node
with a nominal base voltage of 330 kV (the ISP has no voltages); one bus per synchronous area, the reference
node of NSW1 on the mainland and of TAS1 in Tasmania, is the angle reference. Each ISP line is a `Line`
with the parallel equivalent reactance of [`isp_line_equivalents`](@ref) and no susceptance. With
`line_limits = :iasr` (the default) its rating is the larger of the IASR forward and reverse transfer
capability of its flow path(s) for `condition` in MW over the system base, and the two directional limits are
kept in `ext` as `"flow_limit_from_to_mw"` and `"flow_limit_to_from_mw"`; a `Line` has one rating, so the
smaller direction is not enforced. With `:thermal` the rating is `security_factor` times the summed nodal
ratings. With `losses = :iasr` (the default) the resistance is `b` times the system base, where `b` is the
quadratic coefficient of the IASR loss equation `loss = a F + b F^2`, so the resistive loss of the line is the
IASR quadratic loss; the linear coefficient `a`, which a branch cannot represent, is kept in `ext` as
`"loss_linear_coefficient"`. With `:reduced` the resistance is the parallel equivalent. `ext["limit_source"]`
and `ext["loss_source"]` name where each value came from (`"iasr"`, `"thermal"` or `"reduced"`; a DC link
without IASR limits has `"interconnector"`). A line with no IASR value (such as Marinus) keeps the thermal
rating and the reduced resistance, and one warning lists them.
The IASR tables are read from the ISP cache, where `populate_iasr` of AustralianElectricityMarketsData stores
them; an `ArgumentError` is thrown when they are absent. An ISP line that no nodal branch crosses and that
has no DC link is not built, and a warning names it. A DC link joins the ISP line named like its interconnector
(else the only line between its two nodes) and replaces the `Line` with a `TwoTerminalGenericHVDCLine`, as does
an ISP line named like a NEMWEB MNSP interconnector whether or not a nodal DC link joins it (the nodal AC branches of
its cut-set carry its flow and are dropped). The HVDC line runs from the node of the ISP line to its other node, and its
active power limits are, with `:iasr`, the IASR forward limit for from-to flow and the reverse limit for to-from flow, else those of its interconnector; its
loss stays zero; a DC link with both ends in one node is internal to it and is not built, and a warning names it.
Nodal branches between two nodes that no ISP line joins are dropped and counted in a warning. Grid lines whose
`in_service_from` is after the start of `date_range` are not in the equivalents, as in the nodal system. Units sit on the node of
their [`unit_bus_map`](@ref) bus, a unit on an unmapped bus on the reference node of its region. Regional
demand is split over the nodes by the summed participation weights of their buses.

# Arguments
- `db`: an `AEMDB` connection.
- `cfg`: an [`ISPSubregionalConfiguration`](@ref).
- `date_range`: half-open range of interval-ending stamps over which units, interconnector limits and
  demand are resolved.
- `time_series_in_memory`: store time series in memory when `true`.
- `kwargs...`: passed to the `PowerSystems.System` constructor.

# Returns
A `PowerSystems.System`.
"""
function AustralianElectricityMarkets.nem_system(
        db, cfg::ISPSubregionalConfiguration; date_range, time_series_in_memory = true, kwargs...
    )
    @info "reading the grid and ISP caches"
    units = read_units(db, date_range)
    topo = _isp_topology(db, cfg, units, _isp_mnsp_ids(db, date_range), date_range)
    bus_df = _isp_bus_dataframe(topo.nodes)
    id_of = Dict{String, Int}(zip(bus_df.name, bus_df.bus_id))
    reference_nodes = Set(topo.nodes.node[topo.nodes.is_reference])
    reference = Dict{String, String}(r.region => r.name for r in eachrow(bus_df) if r.name in reference_nodes)

    _check_isp_line_options(cfg)
    eq = topo.equivalents
    iasr = _isp_iasr_values(db, cfg, eq)
    is_dc = eq.mnsp .| (eq.n_dc_links .> 0)
    no_branch = eq.isp_line[ismissing.(eq.x_pu) .& .!is_dc]
    isempty(no_branch) || @warn "ISP lines with neither a crossing nodal branch nor a DC link are not built: $(join(no_branch, ", "))"
    isempty(topo.dc_internal) || @warn "DC links with both ends in one ISP node are internal to it and are not built: $(join(topo.dc_internal, ", "))"
    isempty(topo.dc_unattached) || @warn "DC links between ISP nodes that no ISP line named like their interconnector joins are not built: $(join(topo.dc_unattached, ", "))"
    topo.unmatched > 0 && @warn "$(topo.unmatched) nodal branch(es) cross between ISP nodes that no ISP line joins and are dropped"

    is_ac = .!is_dc .& .!ismissing.(eq.x_pu)
    ac = eq[is_ac, :]
    fwd, rev, lin, quad = (v[is_ac] for v in (iasr.forward, iasr.reverse, iasr.linear, iasr.quadratic))
    has_limit = .!(ismissing.(fwd) .| ismissing.(rev))
    has_loss = .!ismissing.(quad)
    branch_df = DataFrame(
        name = ac.isp_line, bus_from = [id_of[n] for n in ac.node_from], bus_to = [id_of[n] for n in ac.node_to],
        r = [has_loss[i] ? quad[i] * BASE_POWER : coalesce(ac.r_pu[i], 0.0) for i in 1:nrow(ac)],
        x = ac.x_pu, b = zeros(nrow(ac)),
        rate = [has_limit[i] ? max(fwd[i], rev[i]) : cfg.security_factor * ac.rating_mva[i] for i in 1:nrow(ac)] ./ BASE_POWER,
    )
    kept = String[]
    cfg.line_limits === :iasr && append!(kept, ["$l (limit)" for l in ac.isp_line[.!has_limit]])
    cfg.losses === :iasr && append!(kept, ["$l (loss)" for l in ac.isp_line[.!has_loss]])

    unit_df = _map_unit_technology(units)
    region_of = Dict{String, String}(String(d) => String(r) for (d, r) in zip(units.DUID, units.REGIONID))
    bus_of = Dict{String, String}()
    for r in eachrow(topo.placement)
        node = get(topo.node_of, r.bus_name, get(reference, get(region_of, r.DUID, ""), nothing))
        isnothing(node) || (bus_of[r.DUID] = node)
    end
    gen_df = get_generators_dataframe(bus_df, unit_df; bus_of)
    batteries_df = get_batteries_dataframe(bus_df, unit_df; bus_of)
    scheduled_loads_df = get_scheduled_loads_dataframe(bus_df, units; bus_of)

    weights = leftjoin(topo.buses, read_load_participation(db; cfg.snapshot); on = [:bus_id, :region], makeunique = true)
    dropmissing!(weights, :weight)
    weights.bus_id = [id_of[topo.node_of[n]] for n in weights.bus_name]
    participation = combine(groupby(weights, [:bus_id, :region]), :weight => sum => :weight)

    sys = System(BASE_POWER; time_series_in_memory = time_series_in_memory, kwargs...)
    _add_buses!(sys, bus_df)
    _add_branches!(sys, branch_df)
    for (k, name) in enumerate(ac.isp_line)
        ext = get_ext(get_component(Line, sys, name))
        ext["limit_source"] = has_limit[k] ? "iasr" : "thermal"
        ext["loss_source"] = has_loss[k] ? "iasr" : "reduced"
        if has_limit[k]
            ext["flow_limit_from_to_mw"], ext["flow_limit_to_from_mw"] = fwd[k], rev[k]
        end
        has_loss[k] && !ismissing(lin[k]) && (ext["loss_linear_coefficient"] = lin[k])
    end
    limits = _interconnector_limits(read_interconnectors(db, date_range))
    for i in findall(is_dc)
        row = get(topo.dc_of, i, nothing)
        into, out = isnothing(row) ? get(limits, eq.isp_line[i], (0.0, 0.0)) : get(limits, coalesce(row.interconnector_id, ""), (row.rating_mw, row.rating_mw))
        from_iasr = !(ismissing(iasr.forward[i]) || ismissing(iasr.reverse[i]))
        if from_iasr
            into, out = iasr.reverse[i], iasr.forward[i]
        elseif cfg.line_limits === :iasr
            push!(kept, "$(eq.isp_line[i]) (limit)")
        end
        from, to = id_of[eq.node_from[i]], id_of[eq.node_to[i]]
        hvdc = _hvdc_line(sys, eq.isp_line[i], from, to, into, out)
        get_ext(hvdc)["limit_source"] = from_iasr ? "iasr" : "interconnector"
        add_component!(sys, hvdc)
    end
    isempty(kept) || @warn "ISP lines with no IASR value keep the thermal rating (DC links: interconnector limits) or reduced resistance: $(join(kept, ", "))"
    _add_generation!(sys, gen_df)
    _add_batteries!(sys, batteries_df)
    _add_scheduled_loads!(sys, scheduled_loads_df)
    _add_nodal_loads!(sys, participation, bus_df, read_demand(db, date_range), date_range)
    return _set_isp_generation_costs!(sys, gen_df)
end

AustralianElectricityMarkets.table_requirements(::ISPSubregionalConfiguration) =
    AustralianElectricityMarkets.table_requirements(RegionalNetworkConfiguration())
