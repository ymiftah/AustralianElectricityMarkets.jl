# Synchronous area of a NEM region: Tasmania is its own, the rest is the mainland.
_synchronous_area(region) = region == "TAS1" ? "TASMANIA" : "MAINLAND"

# Everything `nem_system` and `isp_line_equivalents` share: the grid tables, the node of each bus, and the
# equivalent of the nodal branches that cross each ISP line.
function _isp_topology(db, cfg::ISPSubregionalConfiguration, units)
    AEM = AustralianElectricityMarkets
    snapshot = cfg.snapshot
    buses = read_grid_buses(db; snapshot)
    lines = read_grid_lines(db; snapshot)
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
    # Per node pair: Σ 1/x, Σ 1/r, whether any branch has no resistance, Σ rating and the branch count.
    acc = Dict{Tuple{String, String}, NamedTuple{(:y, :g, :zero_r, :rating, :n), Tuple{Float64, Float64, Bool, Float64, Int}}}()
    unmatched = 0
    for df in (lines, transformers), r in eachrow(df)
        a, b = node_of_id[r.from_bus], node_of_id[r.to_bus]
        a == b && continue
        key = pair(a, b)
        if !haskey(by_pair, key)
            unmatched += 1
            continue
        end
        cur = get(acc, key, (y = 0.0, g = 0.0, zero_r = false, rating = 0.0, n = 0))
        zero_r = cur.zero_r || r.r_pu <= 0
        acc[key] = (
            y = cur.y + 1 / max(Float64(r.x_pu), 1.0e-9), g = zero_r ? 0.0 : cur.g + 1 / Float64(r.r_pu),
            zero_r, rating = cur.rating + Float64(r.rating_mva), n = cur.n + 1,
        )
    end
    dc_of = Dict{Int, Any}()
    dc_count = zeros(Int, nrow(isp_lines))
    for r in eachrow(dclinks)
        key = pair(node_of_id[r.from_bus], node_of_id[r.to_bus])
        haskey(by_pair, key) || continue
        for i in by_pair[key]
            dc_count[i] += 1
        end
        get!(dc_of, first(by_pair[key]), r)
    end
    rows = NamedTuple[]
    for (i, r) in enumerate(eachrow(isp_lines))
        key = pair(r.node_from, r.node_to)
        a = get(acc, key, nothing)
        # Parallel ISP lines between the same nodes share the crossing branches equally.
        k = length(by_pair[key])
        push!(
            rows, (
                isp_line = r.line, node_from = r.node_from, node_to = r.node_to,
                x_pu = isnothing(a) ? missing : k / a.y,
                r_pu = isnothing(a) ? missing : (a.zero_r ? 0.0 : k / a.g),
                rating_mva = isnothing(a) ? 0.0 : a.rating / k, n_branches = isnothing(a) ? 0 : a.n,
                n_dc_links = dc_count[i],
            )
        )
    end
    equivalents = DataFrame(rows)
    return (; buses, nodes, placement, node_of, node_of_id, equivalents, dc_of, unmatched)
end

"""
    isp_line_equivalents(db, cfg::ISPSubregionalConfiguration; date_range)::DataFrame

Reduces the nodal branches of the grid cache to the ISP lines. The nodal lines and transformers whose end
buses map to the two nodes of an ISP line (in either direction, see [`isp_node_bus_map`](@ref)) are taken in
parallel: `x = 1 / Σ(1/x_i)`, `r` likewise (zero when any branch has zero resistance) and the rating is the
sum. Several ISP lines between the same two nodes share the crossing branches equally.

# Arguments
- `db::AEMDB`: an `AEMDB` connection.
- `cfg::ISPSubregionalConfiguration`: the configuration whose snapshot, scenario and overrides apply.
- `date_range`: half-open range of interval-ending stamps over which units are read for placement.

# Returns
A `DataFrame` with one row per ISP line: `isp_line`, `node_from`, `node_to`, `x_pu` and `r_pu` (per unit
on the system base, `missing` when no nodal branch crosses the line), `rating_mva` (the unscaled sum),
`n_branches` and `n_dc_links` (DC links joining the same two nodes).
"""
function AustralianElectricityMarkets.isp_line_equivalents(db, cfg::ISPSubregionalConfiguration; date_range)::DataFrame
    return _isp_topology(db, cfg, read_units(db, date_range)).equivalents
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
with the parallel equivalent reactance and resistance of [`isp_line_equivalents`](@ref), no susceptance and
a rating of `security_factor` times the summed nodal ratings. An ISP line that no nodal branch crosses is
added with `x = 0.1` and rating zero, and a warning names it. A DC link between the two nodes of an ISP line
replaces the `Line` with a `TwoTerminalGenericHVDCLine` limited by its interconnector. Nodal branches
between two nodes that no ISP line joins are dropped and counted in a warning. Units sit on the node of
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
    topo = _isp_topology(db, cfg, units)
    bus_df = _isp_bus_dataframe(topo.nodes)
    id_of = Dict{String, Int}(zip(bus_df.name, bus_df.bus_id))
    reference_nodes = Set(topo.nodes.node[topo.nodes.is_reference])
    reference = Dict{String, String}(r.region => r.name for r in eachrow(bus_df) if r.name in reference_nodes)

    eq = topo.equivalents
    no_branch = eq.isp_line[ismissing.(eq.x_pu) .& (eq.n_dc_links .== 0)]
    isempty(no_branch) || @warn "ISP lines without a crossing nodal branch get x = 0.1 and rating 0: $(join(no_branch, ", "))"
    topo.unmatched > 0 && @warn "$(topo.unmatched) nodal branch(es) cross between ISP nodes that no ISP line joins and are dropped"

    ac = eq[[!(i in keys(topo.dc_of)) for i in 1:nrow(eq)], :]
    branch_df = DataFrame(
        name = ac.isp_line, bus_from = [id_of[n] for n in ac.node_from], bus_to = [id_of[n] for n in ac.node_to],
        r = coalesce.(ac.r_pu, 0.0), x = coalesce.(ac.x_pu, 0.1), b = zeros(nrow(ac)),
        rate = cfg.security_factor .* ac.rating_mva ./ BASE_POWER,
    )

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
    limits = _interconnector_limits(read_interconnectors(db, date_range))
    for (i, row) in sort!(collect(topo.dc_of); by = first)
        into, out = get(limits, coalesce(row.interconnector_id, ""), (row.rating_mw, row.rating_mw))
        from, to = id_of[topo.node_of_id[row.from_bus]], id_of[topo.node_of_id[row.to_bus]]
        add_component!(sys, _hvdc_line(sys, eq.isp_line[i], from, to, into, out))
    end
    _add_generation!(sys, gen_df)
    _add_batteries!(sys, batteries_df)
    _add_scheduled_loads!(sys, scheduled_loads_df)
    _add_nodal_loads!(sys, participation, bus_df, read_demand(db, date_range), date_range)
    return _set_isp_generation_costs!(sys, gen_df)
end

AustralianElectricityMarkets.table_requirements(::ISPSubregionalConfiguration) =
    AustralianElectricityMarkets.table_requirements(RegionalNetworkConfiguration())
