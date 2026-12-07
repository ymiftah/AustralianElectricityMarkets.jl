# DC network model shared by the grid validation layers: branch reactances under a parameter variant and a
# factorised susceptance matrix per connected component. Included by the layer scripts after `common.jl`.
using Dates
using LinearAlgebra
using SparseArrays

"""
    Variant(name; open_border_kv = 0.0, min_line_kv = 0.0, x_scale = Dict(), transformer_scale = 1.0,
        open_lines = String[], in_service_at = nothing, controlled = "", controlled_mw = 0.0)

A set of network parameters: AC branches between regions below `open_border_kv` are opened, lines below
`min_line_kv` are dropped, line reactances are multiplied by `x_scale[voltage_kv]` and transformer
reactances by `transformer_scale`. The lines `open_lines` (ids) are out of service, as are those whose
`in_service_from` is after the date `in_service_at` (the rule of `nem_system`, which this variant mirrors). The line `controlled`
is a phase-shifter-controlled branch: it carries a fixed `controlled_mw` from its from end to its to end,
whatever the angles, so the AC network sees it as a pair of fixed injections and not as a susceptance.
"""
Base.@kwdef struct Variant
    name::String
    open_border_kv::Float64 = 0.0
    min_line_kv::Float64 = 0.0
    x_scale::Dict{Float64, Float64} = Dict{Float64, Float64}()
    transformer_scale::Float64 = 1.0
    open_lines::Vector{String} = String[]
    in_service_at::Union{Nothing, Date} = nothing
    controlled::String = ""
    controlled_mw::Float64 = 0.0
end

"Whether grid line `l` has an `in_service_from` date after `at` (never when `at` is `nothing`)."
function not_yet_in_service(l, at)::Bool
    (isnothing(at) || !hasproperty(l, :in_service_from)) && return false
    return !ismissing(l.in_service_from) && l.in_service_from > at
end

"Branches of a variant: (from index, to index, reactance, voltage, label, circuits)."
function branches(inputs, v::Variant)
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    region = inputs.buses.region
    out = NamedTuple{(:f, :t, :x, :kv, :label, :circuits), Tuple{Int, Int, Float64, Float64, String, Int}}[]
    for l in eachrow(inputs.lines)
        l.voltage_kv < v.min_line_kv && continue
        (l.line_id in v.open_lines || l.line_id == v.controlled) && continue
        not_yet_in_service(l, v.in_service_at) && continue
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

# Project EnergyConnect (PEC) as the network stood in June 2026, the month of the sample. Stage 1 (Robertstown to
# Bundey at 275 kV, one 330 kV circuit Bundey to Buronga behind a phase shifting transformer, 150 MW) is in the
# market; stage 2 (Buronga to Dinawan to Wagga Wagga) was being energised on 10 June 2026 and AEMO's inter-network
# testing starts later in 2026. Stage 2 is dated in `line_in_service.csv` of AustralianElectricityMarketsData, so the
# variants below use the in-service rule of `nem_system`. Sources: AEMO, "PEC Stage 1 and HIC: Inter-network Test
# Program Document" (2024), section 2.1; Transgrid, "EnergyConnect powers up" (10 June 2026).
const PEC_PST_ENDS = (r"^Bundey", r"^Buronga", 330.0)
const PEC_SAMPLE_START = Date(2026, 6, 1)

"Ids of the grid lines between substations whose names match `a` and `b` at `kv`."
function lines_between(inputs, a::Regex, b::Regex, kv)
    sub_name = Dict(r.substation_id => coalesce(r.name, "") for r in eachrow(inputs.substations))
    sub_of = Dict(zip(inputs.buses.bus_id, inputs.buses.substation_id))
    out = String[]
    for l in eachrow(inputs.lines)
        l.voltage_kv == kv || continue
        na, nb = sub_name[sub_of[l.from_bus]], sub_name[sub_of[l.to_bus]]
        (occursin(a, na) && occursin(b, nb)) || (occursin(b, na) && occursin(a, nb)) || continue
        push!(out, l.line_id)
    end
    return out
end

"""
The June 2026 PEC variants: the as-built grid (every line, stage 2 in, no flow control), the grid as in service at
`PEC_SAMPLE_START` by the `in_service_from` rule of `nem_system` (stage 2 out) with the Bundey to Buronga line
passive, and that grid with the line phase-shifter-controlled at `controlled_mw` (SA to NSW).
"""
function pec_variants(inputs; controlled_mw = 0.0)
    hasproperty(inputs.lines, :in_service_from) && any(!ismissing, inputs.lines.in_service_from) ||
        error("the grid cache has no `in_service_from` dates; rebuild it with the reviewed line_in_service.csv")
    pst = only(lines_between(inputs, PEC_PST_ENDS...))
    return [
        Variant(; name = "as built"),
        Variant(; name = "in service at $(PEC_SAMPLE_START)", in_service_at = PEC_SAMPLE_START),
        Variant(;
            name = "in service at $(PEC_SAMPLE_START), Bundey-Buronga controlled at $(round(Int, controlled_mw)) MW",
            in_service_at = PEC_SAMPLE_START, controlled = pst, controlled_mw,
        ),
    ]
end
