# Methods live in RegionModel, where the system builders are.
function isp_line_equivalents end

# NEM region id of an ISP region name: "NSW" -> "NSW1"; a name already ending in a digit is kept.
_isp_region_id(region::AbstractString) = occursin(r"\d$", region) ? String(region) : String(region) * "1"

# Minimal binary min-heap on a vector of comparable items.
function _heap_push!(heap::Vector{T}, item::T) where {T}
    push!(heap, item)
    i = length(heap)
    while i > 1 && heap[i] < heap[i >> 1]
        heap[i], heap[i >> 1] = heap[i >> 1], heap[i]
        i >>= 1
    end
    return heap
end

function _heap_pop!(heap::Vector)
    top = first(heap)
    last_item = pop!(heap)
    if !isempty(heap)
        heap[1] = last_item
        i, n = 1, length(heap)
        while true
            child = 2i
            child > n && break
            child < n && heap[child + 1] < heap[child] && (child += 1)
            heap[child] < heap[i] || break
            heap[i], heap[child] = heap[child], heap[i]
            i = child
        end
    end
    return top
end

# Multi-source Dijkstra over `adj` (bus id => (neighbour, weight) pairs): the label of the nearest seed
# of every reachable bus, ties broken by the smaller label.
function _nearest_labels(adj::Dict{Int, Vector{Tuple{Int, Float64}}}, seeds::Dict{Int, String})
    dist = Dict{Int, Float64}(b => 0.0 for b in keys(seeds))
    label = copy(seeds)
    heap = Tuple{Float64, String, Int}[]
    for (b, l) in seeds
        _heap_push!(heap, (0.0, l, b))
    end
    while !isempty(heap)
        d, l, b = _heap_pop!(heap)
        (d > dist[b] || l != label[b]) && continue
        for (nb, w) in get(adj, b, Tuple{Int, Float64}[])
            nd = d + w
            if !haskey(dist, nb) || nd < dist[nb] || (nd == dist[nb] && l < label[nb])
                dist[nb] = nd
                label[nb] = l
                _heap_push!(heap, (nd, l, nb))
            end
        end
    end
    return label
end

function _read_isp_node_overrides(path::AbstractString)
    isfile(path) || return Dict{String, String}()
    overrides = CSV.read(path, DataFrame; types = Dict(:substation_id => String, :isp_node => String), stringtype = String)
    return Dict{String, String}(zip(overrides.substation_id, overrides.isp_node))
end

# ISP line => substations of its cut-set, from the `isp_line,substation_id,note` CSV at `path`.
function _read_isp_line_cutsets(path::AbstractString)
    cutsets = Dict{String, Set{String}}()
    isfile(path) || return cutsets
    table = CSV.read(path, DataFrame; types = Dict(:isp_line => String, :substation_id => String), stringtype = String)
    for r in eachrow(table)
        push!(get!(cutsets, r.isp_line, Set{String}()), r.substation_id)
    end
    return cutsets
end

# The bus map over already-read grid and ISP tables; `placement` is the output of `unit_bus_map`.
function _isp_node_bus_map(buses, lines, transformers, placement, nodes, unit_nodes, node_overrides)
    node_region = Dict{String, String}(String(n) => _isp_region_id(r) for (n, r) in zip(nodes.node, nodes.region) if !ismissing(r))
    reference = Dict{String, String}()
    for r in eachrow(nodes)
        (r.is_reference && !ismissing(r.region)) && (reference[_isp_region_id(r.region)] = r.node)
    end
    bus_region = Dict{String, String}(zip(buses.bus_name, buses.region))
    bus_id = Dict{String, Int}(zip(buses.bus_name, buses.bus_id))
    unit_node = Dict{String, String}(lowercase(u) => n for (u, n) in zip(unit_nodes.unit, unit_nodes.node))

    forced = Dict{String, String}()
    for (sub, node) in node_overrides
        haskey(node_region, node) || throw(ArgumentError("isp node override names $node, which is not an ISP node"))
        for r in eachrow(buses)
            (r.substation_id == sub) || continue
            r.region == node_region[node] || throw(ArgumentError("isp node override puts bus $(r.bus_name) of $(r.region) on $node of $(node_region[node])"))
            forced[r.bus_name] = node
        end
    end

    # Buses hosting a unit that carries an ISP object name vote for that object's node; fallback placements are guesses.
    votes = Dict{String, Dict{String, Int}}()
    for r in eachrow(placement)
        (r.method == "fallback" || haskey(forced, r.bus_name)) && continue
        node = get(unit_node, lowercase(r.DUID), nothing)
        (isnothing(node) || get(node_region, node, nothing) != get(bus_region, r.bus_name, nothing)) && continue
        tally = get!(votes, r.bus_name, Dict{String, Int}())
        tally[node] = get(tally, node, 0) + 1
    end
    seeds = Dict{String, String}(bus => first(sort!(collect(tally); by = p -> (-last(p), first(p)))).first for (bus, tally) in votes)

    start = Dict{Int, String}()
    for (bus, node) in forced
        start[bus_id[bus]] = node
    end
    for (bus, node) in seeds
        start[bus_id[bus]] = node
    end
    adj = Dict{Int, Vector{Tuple{Int, Float64}}}()
    names = Dict{Int, String}(zip(buses.bus_id, buses.bus_name))
    for df in (lines, transformers), r in eachrow(df)
        bus_region[names[r.from_bus]] == bus_region[names[r.to_bus]] || continue
        w = max(Float64(r.x_pu), 1.0e-9)
        push!(get!(adj, r.from_bus, Tuple{Int, Float64}[]), (r.to_bus, w))
        push!(get!(adj, r.to_bus, Tuple{Int, Float64}[]), (r.from_bus, w))
    end
    label = _nearest_labels(adj, start)

    rows = NamedTuple{(:bus_name, :isp_node, :method), Tuple{String, String, String}}[]
    for b in eachrow(buses)
        region = b.region
        if haskey(forced, b.bus_name)
            push!(rows, (; bus_name = b.bus_name, isp_node = forced[b.bus_name], method = "override"))
        elseif haskey(seeds, b.bus_name)
            push!(rows, (; bus_name = b.bus_name, isp_node = seeds[b.bus_name], method = "seed"))
        elseif haskey(label, b.bus_id)
            push!(rows, (; bus_name = b.bus_name, isp_node = label[b.bus_id], method = "propagated"))
        elseif haskey(reference, region)
            push!(rows, (; bus_name = b.bus_name, isp_node = reference[region], method = "reference"))
        else
            throw(ArgumentError("region $region of bus $(b.bus_name) has no ISP reference node"))
        end
    end
    return DataFrame(rows)
end

"""
    isp_node_bus_map(db::AEMDB, units::DataFrame; snapshot = nothing, scenario = :step_change,
        overrides = DEFAULT_UNIT_BUS_OVERRIDES, node_overrides = DEFAULT_ISP_NODE_OVERRIDES,
        connection_points = DEFAULT_CONNECTION_POINTS)::DataFrame

Assigns each bus of the grid cache to an ISP node of its region. A substation in the `node_overrides` CSV
gives its buses that node. Next, a bus hosting a unit (placed by [`unit_bus_map`](@ref), fallback placements
excluded) whose DUID equals the name of an ISP `Generator` or `Battery` object, ignoring case, takes that
object's node; the node with most such units wins on a bus. Every other bus takes the node of the nearest
labelled bus of the same region, measured by the sum of branch reactances over lines and transformers
(DC links are ignored). A bus no label reaches takes the reference node of its region.

# Arguments
- `db::AEMDB`: an `AEMDB` connection.
- `units::DataFrame`: units as returned by [`read_units`](@ref).
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `scenario::Symbol`: ISP scenario schema of the ISP cache.
- `overrides::AbstractString`: path of the `DUID,bus_name,note` CSV of [`unit_bus_map`](@ref).
- `node_overrides::AbstractString`: path of a `substation_id,isp_node,note` CSV; a missing file means none.
- `connection_points::AbstractString`: path of the connection point CSV of [`unit_bus_map`](@ref).

# Returns
A `DataFrame` with one row per bus: `bus_name`, `isp_node` and `method` (`"override"`, `"seed"`,
`"propagated"` or `"reference"`).
"""
function isp_node_bus_map(
        db::AEMDB, units::DataFrame; snapshot::Union{Nothing, Date} = nothing, scenario::Symbol = :step_change,
        overrides::AbstractString = DEFAULT_UNIT_BUS_OVERRIDES, node_overrides::AbstractString = DEFAULT_ISP_NODE_OVERRIDES,
        connection_points::AbstractString = DEFAULT_CONNECTION_POINTS,
    )::DataFrame
    placement = unit_bus_map(db, units; snapshot, overrides, connection_points)
    return _isp_node_bus_map(
        read_grid_buses(db; snapshot), read_grid_lines(db; snapshot), read_grid_transformers(db; snapshot), placement,
        read_isp_nodes(db; scenario), read_isp_unit_nodes(db; scenario), _read_isp_node_overrides(node_overrides),
    )
end
