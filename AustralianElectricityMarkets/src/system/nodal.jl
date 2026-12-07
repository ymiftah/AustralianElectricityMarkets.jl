# Substation names whose highest-voltage bus is the angle reference of each synchronous area.
const _REF_SUBSTATIONS = Dict("MAINLAND" => "Sydney West", "TASMANIA" => "George Town")

"""
    _nodal_bus_dataframe(buses, substations, lines, transformers, dclinks) -> DataFrame

Bus table of the nodal grid in the layout of `get_bus_dataframe`: `bus_id`, `name`, `region`,
`base_voltage`, `bustype` and the voltage and angle columns. One bus per synchronous area is `REF`: the
highest-voltage bus of the substation named in `_REF_SUBSTATIONS`, else the highest-voltage bus with the
most branches.
"""
function _nodal_bus_dataframe(buses, substations, lines, transformers, dclinks)
    degrees = AustralianElectricityMarkets._bus_degrees(lines, transformers, dclinks)
    names = Dict(zip(substations.substation_id, substations.name))
    refs = Set{Int}()
    for g in groupby(buses, :synchronous_area)
        wanted = get(_REF_SUBSTATIONS, only(unique(g.synchronous_area)), nothing)
        named = isnothing(wanted) ? g[falses(nrow(g)), :] :
            subset(g, :substation_id => ByRow(s -> isequal(lowercase(String(coalesce(get(names, s, missing), ""))), lowercase(wanted))))
        pool = isempty(named) ? g : named
        best = argmax(i -> (pool.voltage_kv[i], get(degrees, pool.bus_id[i], 0), -pool.bus_id[i]), 1:nrow(pool))
        push!(refs, pool.bus_id[best])
    end
    return DataFrame(
        bus_id = buses.bus_id, name = buses.bus_name, region = buses.region,
        base_voltage = buses.voltage_kv, angle = 0.0, magnitude = 1.0,
        voltage_limits_min = 0.9, voltage_limits_max = 1.1,
        bustype = [b in refs ? ACBusTypes.REF : ACBusTypes.PQ for b in buses.bus_id],
    )
end

# Rows in the layout of `get_branch_dataframe` for `_add_branches!`; ratings are in MVA.
function _nodal_line_dataframe(lines, security_factor)
    return DataFrame(
        name = lines.line_id, bus_from = lines.from_bus, bus_to = lines.to_bus,
        r = lines.r_pu, x = lines.x_pu, b = lines.b_pu,
        rate = security_factor .* lines.rating_mva ./ BASE_POWER,
    )
end

function _add_transformers!(sys, transformers)
    return add_components!(
        sys, (
            Transformer2W(;
                name = row.transformer_id, available = true, active_power_flow = 0.0, reactive_power_flow = 0.0,
                arc = Arc(; from = get_bus(sys, row.from_bus), to = get_bus(sys, row.to_bus)),
                r = row.r_pu, x = row.x_pu, primary_shunt = 0.0im, rating = row.rating_mva / BASE_POWER,
                base_power = BASE_POWER, base_voltage_primary = row.primary_kv, base_voltage_secondary = row.secondary_kv,
            ) for row in eachrow(transformers)
        )
    )
end

# A DC link between two buses with symmetric active power limits `-into`..`out` in MW.
function _hvdc_line(sys, name, from_bus, to_bus, into, out)
    flow = (min = -into / BASE_POWER, max = out / BASE_POWER)
    return TwoTerminalGenericHVDCLine(;
        name, available = true, active_power_flow = 0.0,
        arc = Arc(; from = get_bus(sys, from_bus), to = get_bus(sys, to_bus)),
        active_power_limits_from = flow, active_power_limits_to = flow,
        reactive_power_limits_from = (min = 0.0, max = 0.0), reactive_power_limits_to = (min = 0.0, max = 0.0),
        loss = LinearCurve(0.0),
    )
end

# MW limits (into, out) of each interconnector from its NEMWEB limits.
_interconnector_limits(interconnectors) = Dict(r.INTERCONNECTORID => (abs(r.MAXMWIN), abs(r.MAXMWOUT)) for r in eachrow(interconnectors))

# DC links with active power limits from the NEMWEB limits of their interconnector, else the cache rating.
function _add_dclinks!(sys, dclinks, interconnectors)
    limits = _interconnector_limits(interconnectors)
    function link(row)
        into, out = get(limits, coalesce(row.interconnector_id, ""), (row.rating_mw, row.rating_mw))
        return _hvdc_line(sys, row.dclink_id, row.from_bus, row.to_bus, into, out)
    end
    return add_components!(sys, (link(row) for row in eachrow(dclinks)))
end

# One PowerLoad per participation bus carrying its weight of the regional demand series.
function _add_nodal_loads!(sys, participation, bus_df, demand, date_range)
    resolution = Minute(5)
    stamps = collect(DateTime(first(date_range)):resolution:(DateTime(last(date_range)) - resolution))
    demand = subset(demand, :SETTLEMENTDATE => ByRow(in(Set(stamps))))
    regions = Dict{String, DataFrame}(String(only(unique(g.REGIONID))) => sort(g, :SETTLEMENTDATE) for g in groupby(demand, :REGIONID))
    for region in sort!(unique(participation.region))
        d = get(regions, region, nothing)
        (isnothing(d) || d.SETTLEMENTDATE != stamps) &&
            throw(ArgumentError("missing regional demand inputs for $region over $date_range"))
        all(isfinite, d.TOTALDEMAND) && all(isfinite, d.LOSSDEMAND) ||
            throw(ArgumentError("regional demand inputs must be finite"))
    end
    names = Dict(zip(bus_df.bus_id, bus_df.name))
    for row in eachrow(participation)
        d = regions[row.region]
        peak = max(row.weight * maximum(d.TOTALDEMAND), 1.0e-6)
        load = PowerLoad(;
            name = names[row.bus_id] * " Load", available = true, bus = get_bus(sys, row.bus_id),
            active_power = 0.0, reactive_power = 0.0, base_power = BASE_POWER,
            max_active_power = peak / BASE_POWER, max_reactive_power = 0.0,
        )
        add_component!(sys, load)
        for (name, column) in (("loss_demand", :LOSSDEMAND), (AustralianElectricityMarkets.NEM_SERIES.max_active_power, :TOTALDEMAND))
            add_time_series!(
                sys, load,
                SingleTimeSeries(; name, data = TimeArray(stamps, row.weight .* Float64.(d[!, column]) ./ peak), scaling_factor_multiplier = get_max_active_power),
            )
        end
    end
    return sys
end

"""
    _lines_in_service(lines, date_range) -> DataFrame

The rows of the grid `lines` in service when `date_range` starts: those without an `in_service_from` date
(or in a cache without that column) and those whose date is on or before `Date(first(date_range))`. A line
energised later in the range is left out for the whole range, as a nodal system has one topology.
"""
function _lines_in_service(lines::DataFrame, date_range)::DataFrame
    hasproperty(lines, :in_service_from) || return lines
    start = Date(first(date_range))
    keep = [ismissing(d) || d <= start for d in lines.in_service_from]
    return all(keep) ? lines : lines[keep, :]
end

# Buses outside the largest connected component of lines, transformers and DC links, with the branches and
# participation rows on them removed and the weights of each region renormalised. Returns the tables unchanged
# when the network is one component.
function _drop_stranded_buses(buses, lines, transformers, dclinks, participation)
    parent = Dict{Int, Int}(b => b for b in buses.bus_id)
    function root(b)
        while parent[b] != b
            parent[b] = parent[parent[b]]
            b = parent[b]
        end
        return b
    end
    for df in (lines, transformers, dclinks), r in eachrow(df)
        parent[root(r.from_bus)] = root(r.to_bus)
    end
    sizes = Dict{Int, Int}()
    for b in buses.bus_id
        sizes[root(b)] = get(sizes, root(b), 0) + 1
    end
    length(sizes) == 1 && return (; buses, lines, transformers, dclinks, participation, dropped = Int[])
    main = argmax(r -> (sizes[r], -r), collect(keys(sizes)))
    kept = Set(b for b in buses.bus_id if root(b) == main)
    on_main(df) = df[[r.from_bus in kept && r.to_bus in kept for r in eachrow(df)], :]
    part = participation[[b in kept for b in participation.bus_id], :]
    part = transform(groupby(part, :region), :weight => (w -> w ./ sum(w)) => :weight)
    return (;
        buses = buses[[b in kept for b in buses.bus_id], :], lines = on_main(lines), transformers = on_main(transformers),
        dclinks = on_main(dclinks), participation = part, dropped = sort!([b for b in buses.bus_id if !(b in kept)]),
    )
end

"""
    nem_system(db, cfg::NodalNetworkConfiguration; date_range, time_series_in_memory = true, kwargs...)

Builds an energy-only `PowerSystems.System` on the nodal grid of the grid cache with ISP 2025 generator
operating costs and no [`NEMUnitData`](@ref). Units, batteries and scheduled loads sit on the buses of
[`unit_bus_map`](@ref); regional demand is attached to one `PowerLoad` per `LOAD_PARTICIPATION` bus,
scaled by its weight. The system has no `AreaInterchange`. A grid line whose `in_service_from` date (see
[`read_grid_lines`](@ref)) is after `Date(first(date_range))` is left out, together with the buses, branches and
participation rows it leaves disconnected from the main network; an `ArgumentError` is thrown when a unit's
[`unit_bus_map`](@ref) bus is one of them.

# Arguments
- `db`: an `AEMDB` connection.
- `cfg`: a [`NodalNetworkConfiguration`](@ref).
- `date_range`: half-open range of interval-ending stamps over which units, interconnector limits and
  demand are resolved.
- `time_series_in_memory`: store time series in memory when `true`.
- `kwargs...`: passed to the `PowerSystems.System` constructor.

# Returns
A `PowerSystems.System`.
"""
function AustralianElectricityMarkets.nem_system(
        db, cfg::NodalNetworkConfiguration; date_range, time_series_in_memory = true, kwargs...
    )
    snapshot = cfg.snapshot
    @info "reading the grid cache"
    buses = read_grid_buses(db; snapshot)
    all_lines = read_grid_lines(db; snapshot)
    lines = _lines_in_service(all_lines, date_range)
    transformers = read_grid_transformers(db; snapshot)
    dclinks = read_grid_dclinks(db; snapshot)
    participation = read_load_participation(db; snapshot)
    if nrow(lines) < nrow(all_lines)
        (; buses, lines, transformers, dclinks, participation, dropped) = _drop_stranded_buses(buses, lines, transformers, dclinks, participation)
        @info "grid lines not yet in service at $(first(date_range)): $(nrow(all_lines) - nrow(lines)) dropped, with $(length(dropped)) stranded buses"
    end
    bus_df = _nodal_bus_dataframe(buses, read_grid_substations(db; snapshot), lines, transformers, dclinks)
    interconnectors = read_interconnectors(db, date_range)
    units = read_units(db, date_range)
    unit_df = _map_unit_technology(units)
    placement = AustralianElectricityMarkets.unit_bus_map(
        db, units; snapshot, overrides = cfg.overrides, connection_points = cfg.connection_points,
    )
    bus_of = Dict{String, String}(zip(placement.DUID, placement.bus_name))
    stranded = sort!([d for (d, n) in bus_of if !(n in bus_df.name)])
    isempty(stranded) || throw(ArgumentError("units placed on buses that are not in service over $date_range: $(join(stranded, ", "))"))
    gen_df = get_generators_dataframe(bus_df, unit_df; bus_of)
    batteries_df = get_batteries_dataframe(bus_df, unit_df; bus_of)
    scheduled_loads_df = get_scheduled_loads_dataframe(bus_df, units; bus_of)

    sys = System(BASE_POWER; time_series_in_memory = time_series_in_memory, kwargs...)
    _add_buses!(sys, bus_df)
    _add_branches!(sys, _nodal_line_dataframe(lines, cfg.security_factor))
    _add_transformers!(sys, transformers)
    _add_dclinks!(sys, dclinks, interconnectors)
    _add_generation!(sys, gen_df)
    _add_batteries!(sys, batteries_df)
    _add_scheduled_loads!(sys, scheduled_loads_df)
    _add_nodal_loads!(sys, participation, bus_df, read_demand(db, date_range), date_range)
    return _set_isp_generation_costs!(sys, gen_df)
end

AustralianElectricityMarkets.table_requirements(::NodalNetworkConfiguration) =
    AustralianElectricityMarkets.table_requirements(RegionalNetworkConfiguration())
