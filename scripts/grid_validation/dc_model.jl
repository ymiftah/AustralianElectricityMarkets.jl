# DC network model shared by the grid validation layers: branch reactances under a parameter variant and a
# factorised susceptance matrix per connected component. Included by the layer scripts after `common.jl`.
using LinearAlgebra
using SparseArrays

"""
    Variant(name; open_border_kv = 0.0, min_line_kv = 0.0, x_scale = Dict(), transformer_scale = 1.0)

A set of network parameters: AC branches between regions below `open_border_kv` are opened, lines below
`min_line_kv` are dropped, line reactances are multiplied by `x_scale[voltage_kv]` and transformer
reactances by `transformer_scale`.
"""
Base.@kwdef struct Variant
    name::String
    open_border_kv::Float64 = 0.0
    min_line_kv::Float64 = 0.0
    x_scale::Dict{Float64, Float64} = Dict{Float64, Float64}()
    transformer_scale::Float64 = 1.0
    open_lines::Set{String} = Set{String}()
end

"Branches of a variant: (from index, to index, reactance, region pair, label)."
function branches(inputs, v::Variant)
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    region = inputs.buses.region
    out = NamedTuple{(:f, :t, :x, :kv, :label, :circuits), Tuple{Int, Int, Float64, Float64, String, Int}}[]
    for l in eachrow(inputs.lines)
        l.voltage_kv < v.min_line_kv && continue
        l.line_id in v.open_lines && continue
        f, t = idx[l.from_bus], idx[l.to_bus]
        region[f] != region[t] && l.voltage_kv < v.open_border_kv && continue
        x = l.x_pu * get(v.x_scale, l.voltage_kv, 1.0)
        x > 0 && push!(out, (; f, t, x, kv = l.voltage_kv, label = l.line_id, circuits = Int(l.circuits)))
    end
    for tr in eachrow(inputs.transformers)
        f, t = idx[tr.from_bus], idx[tr.to_bus]
        x = tr.x_pu * v.transformer_scale
        x > 0 && push!(out, (; f, t, x, kv = tr.primary_kv, label = tr.transformer_id, circuits = 1))
    end
    return out
end

"Connected components of the AC network and a factorised reduced susceptance matrix for each."
function factorise(n, br)
    parent = collect(1:n)
    find(i) = parent[i] == i ? i : (parent[i] = find(parent[i]))
    for b in br
        parent[find(b.f)] = find(b.t)
    end
    comps = Dict{Int, Vector{Int}}()
    for i in 1:n
        push!(get!(comps, find(i), Int[]), i)
    end
    B = spzeros(n, n)
    I, J, V = Int[], Int[], Float64[]
    for b in br
        y = 1 / b.x
        append!(I, (b.f, b.t, b.f, b.t))
        append!(J, (b.f, b.t, b.t, b.f))
        append!(V, (y, y, -y, -y))
    end
    B = sparse(I, J, V, n, n)
    solvers = Tuple{Vector{Int}, Any}[]
    for members in values(comps)
        length(members) == 1 && continue
        rest = members[2:end]
        push!(solvers, (members, lu(B[rest, rest])))
    end
    return solvers, collect(values(comps))
end
