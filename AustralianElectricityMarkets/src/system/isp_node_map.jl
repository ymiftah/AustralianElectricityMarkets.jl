# NEM region id of an ISP region name: "NSW" -> "NSW1"; a name already ending in a digit is kept.
_isp_region_id(region::AbstractString) = occursin(r"\d$", region) ? String(region) : String(region) * "1"

# Multi-source Dijkstra over `adj` (bus id => (neighbour, weight) pairs): the label of the nearest seed
# of every reachable bus, ties broken by the smaller label. The queue is a vector sorted in descending order.
function _nearest_labels(adj::Dict{Int, Vector{Tuple{Int, Float64}}}, seeds::Dict{Int, String})
    dist = Dict{Int, Float64}(b => 0.0 for b in keys(seeds))
    label = copy(seeds)
    heap = Tuple{Float64, String, Int}[]
    push_sorted!(q, item) = insert!(q, searchsortedfirst(q, item; rev = true), item)
    for (b, l) in seeds
        push_sorted!(heap, (0.0, l, b))
    end
    while !isempty(heap)
        d, l, b = pop!(heap)
        (d > dist[b] || l != label[b]) && continue
        for (nb, w) in get(adj, b, Tuple{Int, Float64}[])
            nd = d + w
            if !haskey(dist, nb) || nd < dist[nb] || (nd == dist[nb] && l < label[nb])
                dist[nb] = nd
                label[nb] = l
                push_sorted!(heap, (nd, l, nb))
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

"""
    _isp_node_bus_map(buses, lines, transformers, placement, nodes, unit_nodes, node_overrides) -> DataFrame

Assigns each grid bus to an ISP node of its region; `placement` is the output of [`unit_bus_map`](@ref). A
substation in `node_overrides` gives its buses that node. Next, a bus hosting a unit (fallback placements
excluded) whose DUID equals the name of an ISP `Generator` or `Battery`, ignoring case, takes that object's node
(the node with most such units wins). Every other bus takes the node of the nearest labelled bus of its region by
summed branch reactance over lines and transformers; a bus no label reaches takes its region's reference node.
Returns `bus_name`, `isp_node` and `method` (`"override"`, `"seed"`, `"propagated"` or `"reference"`).
"""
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
