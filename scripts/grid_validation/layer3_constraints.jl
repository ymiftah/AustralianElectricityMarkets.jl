# Layer 3: DC sensitivities of the open-data grid against the coefficients of NEMDE thermal constraints.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer3_constraints.jl
#
# A thermal constraint equation's left-hand side weighs each unit by the sensitivity of the monitored line's flow
# (after its contingency) to that unit's output, balanced at the unit's regional reference node. This script takes
# the system-normal ("Out= Nil") thermal constraints that bound most often in the month, resolves the monitored
# and tripped lines in the grid from their descriptions, and compares the grid's sensitivities with the
# constraint factors, scale-free: the uncentred R² of the proportional fit and the correlation, per constraint
# and per parameter variant.
include(joinpath(@__DIR__, "common.jl"))
include(joinpath(@__DIR__, "dc_model.jl"))
using .GridValidation
using AustralianElectricityMarkets
using DataFrames
using Dates
using DuckDB
using LinearAlgebra: Diagonal, I, det
using Printf
using AustralianElectricityMarketsData: AustralianElectricityMarketsData as AEMData
using Statistics
import AustralianElectricityMarkets as AEM

const AS_OF = DateTime(2026, 6, 15)
const N_CONSTRAINTS = 150
# Constraints of the interconnector-factor section: every system-normal thermal constraint dispatched in the month, up to this many.
const N_WIDE = 800
# A constraint whose fitted unit factors explain at least this share of the variance enters the interconnector scores.
const R2_MIN = 0.8
const REGION_OF_PREFIX = Dict('N' => "NSW1", 'Q' => "QLD1", 'V' => "VIC1", 'S' => "SA1", 'T' => "TAS1")
# Regional reference nodes: substation name and voltage.
const RRN = Dict(
    "NSW1" => ("Sydney West", 330.0), "QLD1" => ("South Pine", 275.0), "VIC1" => ("Thomastown", 220.0),
    "SA1" => ("Torrens Island", 275.0), "TAS1" => ("George Town", 220.0),
)

"""System-normal thermal constraints of `months`, with their latest description: the `limit` binding most often,
or with `dispatched` every one their dispatch invoked, ordered by binding count and then by intervals invoked.
With `outages`, constraints whose description starts "Out = <element>" are admitted too."""
function binding_constraints(mms; limit = N_CONSTRAINTS, dispatched = false, months = [MONTH], outages = false)
    pattern = outages ? raw"^\s*Out\s*=" : raw"^\s*Out\s*=\s*Nil"
    paths = join(["'$HIVE/DISPATCHCONSTRAINT/archive_month=$(Dates.format(m, "yyyy-mm-dd"))/*.parquet'" for m in months], ", ")
    having = dispatched ? "" : "HAVING count(*) FILTER (WHERE CAST(MARGINALVALUE AS DOUBLE) <> 0) > 0"
    return DataFrame(
        DuckDB.execute(
            mms, """
            WITH b AS (
                SELECT CONSTRAINTID, count(*) FILTER (WHERE CAST(MARGINALVALUE AS DOUBLE) <> 0) n, count(*) invoked
                FROM read_parquet([$paths])
                WHERE CAST(INTERVENTION AS INT) = 0 GROUP BY 1 $having),
            g AS (
                SELECT GENCONID, arg_max(DESCRIPTION, EFFECTIVEDATE) descr, arg_max(LIMITTYPE, EFFECTIVEDATE) lt
                FROM read_parquet('$HIVE/GENCONDATA/archive_month=*/*.parquet') GROUP BY 1)
            SELECT b.CONSTRAINTID genconid, b.n binding, g.descr FROM b JOIN g ON b.CONSTRAINTID = g.GENCONID
            WHERE g.lt = 'Thermal' AND regexp_matches(g.descr, '$pattern', 'i')
            ORDER BY n DESC, invoked DESC LIMIT $limit"""
        )
    )
end

"Energy factors of the constraints' connection points, latest version in force at `AS_OF`."
function constraint_factors(mms, ids)
    list = join(["'" * replace(i, "'" => "''") * "'" for i in ids], ", ")
    asof = Dates.format(AS_OF, "yyyy-mm-dd HH:MM:SS")
    return DataFrame(
        DuckDB.execute(
            mms, """
            WITH f AS (
                SELECT GENCONID, CONNECTIONPOINTID, CAST(FACTOR AS DOUBLE) factor, EFFECTIVEDATE, CAST(VERSIONNO AS INT) v
                FROM read_parquet('$HIVE/SPDCONNECTIONPOINTCONSTRAINT/archive_month=*/*.parquet')
                WHERE GENCONID IN ($list) AND coalesce(BIDTYPE, 'ENERGY') = 'ENERGY' AND EFFECTIVEDATE <= TIMESTAMP '$asof'),
            latest AS (SELECT GENCONID, arg_max(EFFECTIVEDATE, (EFFECTIVEDATE, v)) e, max_by(v, (EFFECTIVEDATE, v)) v FROM f GROUP BY 1)
            SELECT f.GENCONID genconid, f.CONNECTIONPOINTID cpid, f.factor
            FROM f JOIN latest l ON f.GENCONID = l.GENCONID AND f.EFFECTIVEDATE = l.e AND f.v = l.v"""
        )
    )
end

"""Interconnector factors of the constraints' left-hand sides (`SPDINTERCONNECTORCONSTRAINT`), latest version in
force at `AS_OF`: the weight of the interconnector's metered flow in its positive direction."""
function interconnector_factors(mms, ids)
    list = join(["'" * replace(i, "'" => "''") * "'" for i in ids], ", ")
    asof = Dates.format(AS_OF, "yyyy-mm-dd HH:MM:SS")
    return DataFrame(
        DuckDB.execute(
            mms, """
            WITH f AS (
                SELECT GENCONID, INTERCONNECTORID, CAST(FACTOR AS DOUBLE) factor, EFFECTIVEDATE, CAST(VERSIONNO AS INT) v
                FROM read_parquet('$HIVE/SPDINTERCONNECTORCONSTRAINT/archive_month=*/*.parquet')
                WHERE GENCONID IN ($list) AND EFFECTIVEDATE <= TIMESTAMP '$asof'),
            latest AS (SELECT GENCONID, max_by(EFFECTIVEDATE, (EFFECTIVEDATE, v)) e, max_by(v, (EFFECTIVEDATE, v)) v FROM f GROUP BY 1)
            SELECT f.GENCONID genconid, f.INTERCONNECTORID ic, f.factor FROM f JOIN latest l ON f.GENCONID = l.GENCONID AND f.EFFECTIVEDATE = l.e AND f.v = l.v"""
        )
    )
end

"Smallest nonzero interconnector factor magnitude AEMO publishes: a term below it is dropped from the equation."
function publication_threshold(mms)
    return only(
        DataFrame(
            DuckDB.execute(
                mms, "SELECT min(abs(CAST(FACTOR AS DOUBLE))) t FROM read_parquet('$HIVE/SPDINTERCONNECTORCONSTRAINT/archive_month=*/*.parquet') WHERE CAST(FACTOR AS DOUBLE) <> 0"
            )
        ).t
    )
end

const _NOISE = r"\((?:[^()]*)\)|\b\d+(?:\.\d+)?\s*kV\b|\b(?:line|lines|feeder|fdr|cct|circuit|trip|outage)\b|#\s*\d+|\bNo\.?\s*\d+\b|\busing\s+\d+\s*mins?\s+ratings?\b|\s+(?:with|considering)\s+.*$|\b(?:one|the|of|other|either|a)\b"i

"Endpoint names of `text` ('A to B' or 'A - B'; the first two of a three-ended line), or nothing."
function endpoints(text)
    t = strip(replace(text, _NOISE => " "))
    parts = split(t, r"\s+to\s+|\s*-\s+|\s+-\s*|(?<=[a-z])-(?=[A-Z])"i)
    length(parts) in (2, 3) || return nothing
    a, b = strip.(replace.(parts, r"\s+" => " "))
    (isempty(a) || isempty(b)) && return nothing
    return (String(a), String(b))
end

const _TX = r"([A-Za-z][A-Za-z .'-]*?)\s+(\d{2,3})\s*/\s*(\d{2,3})\s*kV\s*(?:[A-Z]\s+|#\s*\d+\s*|No\.?\s*\d+\s*)?(?:TX|transformer)"i
const _FILLER = r"\b(?:one|the|of|other|either|a|an|remaining)\b"i

"A transformer `(name, kv)` named in `text`, or nothing."
function transformer_in(text)
    m = match(_TX, text)
    isnothing(m) && return nothing
    name = strip(replace(replace(m.captures[1], _FILLER => " "), r"\s+" => " "))
    isempty(name) && return nothing
    return (; kind = :transformer, name = String(name), kv = (parse(Float64, m.captures[2]), parse(Float64, m.captures[3])))
end

"A monitored or tripped element of `text`: a transformer, a line between two named substations, or nothing."
function element(text)
    tx = transformer_in(text)
    isnothing(tx) || return tx
    ends = endpoints(text)
    # "757 or 758 (T174 Terranora to H4 Mudgeeraba)": the ends are in brackets, behind substation codes.
    inner = match(r"\(([^()]*\bto\b[^()]*)\)"i, text)
    isnothing(ends) && !isnothing(inner) && (ends = endpoints(replace(inner.captures[1], r"\b[A-Z]\d{1,3}\b" => " ")))
    isnothing(ends) && return nothing
    v = match(r"(\d{2,3})\s*kV"i, text)
    # NSW and Queensland name the circuit in brackets: "Molong to Orange North (94T)".
    id = match(r"\(\s*([0-9][0-9A-Z/]{0,5}|[A-Z]{0,2}[0-9][0-9A-Z]{0,4})\s*\)", text)
    return (; kind = :line, ends, kv = isnothing(v) ? NaN : parse(Float64, v.captures[1]), id = isnothing(id) ? nothing : String(id.captures[1]))
end

same_element(a, b) = a.kind == b.kind && (a.kind === :line ? Set(a.ends) == Set(b.ends) || (!isnothing(a.id) && a.id == b.id) : a.name == b.name)

"""Monitored and tripped elements of a constraint description. The trip is nothing for Nil, `:parallel` for the
other circuit or transformer, `:unknown` when it does not parse. The outage (the "Out = ..." clause) is nothing for
Nil or a description without one, else the element or `:unknown`."""
function parse_description(d)
    m = match(r"avoid\s+(?:O/L|overload(?:ing)?)\s+(?:on\s+)?(.*?)\s+(?:on|for)\s+(?:the\s+)?(?:trip|loss)\s+of\s+(.*?)(?:[,;]|$)"i, d)
    # "avoid overloading A-B for no contingencies": system normal.
    isnothing(m) && (m = match(r"avoid\s+(?:O/L|overload(?:ing)?)\s+(?:on\s+)?(.*?)\s+for\s+(no)\s+contingenc"i, d))
    # Also "avoid A to B O/L on (loss of) C".
    isnothing(m) && (m = match(r"avoid\s+(.*?)\s+(?:O/L|overload)\s+on\s+(?:the\s+)?(?:(?:trip|loss)\s+of\s+)?(.*?)(?:[,;]|$)"i, d))
    isnothing(m) && return nothing
    monitored = element(m.captures[1])
    isnothing(monitored) && return nothing
    trip_text = strip(m.captures[2])
    trip = if occursin(r"^(?:nil|no)\b"i, trip_text)
        nothing
    elseif occursin(r"\bother\b|\bremaining\b|\bparallel\b"i, trip_text)
        :parallel
    else
        something(element(trip_text), :unknown)
    end
    trip isa NamedTuple && same_element(trip, monitored) && (trip = :parallel)
    om = match(r"^\s*Out\s*=\s*(.*?)\s*(?:[,;]|\bavoid\b)"i, d)
    outage = if isnothing(om) || occursin(r"^nil\b"i, om.captures[1])
        nothing
    else
        # "A to B (96L) or C to B (96R)": the first alternative that parses; "O/S" marks the outage itself.
        alternatives = split(replace(om.captures[1], r"\bO/S\b"i => " "), r"\s+or\s+"i)
        parsed_alternatives = filter(!isnothing, element.(alternatives))
        isempty(parsed_alternatives) ? :unknown : first(parsed_alternatives)
    end
    # Circuits out: "8820 and 8864 (Western Downs to Braemar)" counts two, "both" all of them.
    outage_circuits = if isnothing(om)
        0
    elseif occursin(r"\bboth\b"i, om.captures[1])
        99
    else
        first_alternative = first(split(om.captures[1], r"\s+or\s+"i))
        1 + length(collect(eachmatch(r"\b\d{2,4}[A-Z]?\s*(?:and|\+|&)\s*(?=\d)"i, first_alternative)))
    end
    return (; monitored, trip, outage, outage_circuits)
end

"Grid inputs: buses, branches tables, substation names, and units on buses with region and connection point."
function load_inputs()
    db = aem_connect(CONFIG)
    buses = read_grid_buses(db)
    substations = read_grid_substations(db)
    lines = read_grid_lines(db)
    transformers = read_grid_transformers(db)
    dclinks = read_grid_dclinks(db)
    units = AEM.read_units(db, DateTime(2026, 6, 1, 0, 5):Minute(5):DateTime(2026, 7, 1, 0, 0))
    placement = AEM.unit_bus_map(db, units)
    bus_id_of = Dict(zip(buses.bus_name, buses.bus_id))
    bus_of = Dict(r.DUID => bus_id_of[r.bus_name] for r in eachrow(placement) if r.method != "fallback")
    unit_rows = unique(units, :DUID)
    return (; buses, substations, lines, transformers, dclinks, bus_of, units = unit_rows, circuit_ends = aemo_circuit_ends(substations))
end

"""Grid substations at the two ends of each AEMO circuit, by (circuit id, region): the ends of `read_aemo_network`
matched to grid substations by `match_aemo_substations`, for the ids naming one substation pair in the region."""
function aemo_circuit_ends(grid_substations)
    raw_dir = joinpath(dirname(GridValidation.grid_cache_path(CONFIG)), "raw")
    network = AEMData.read_aemo_network(raw_dir)
    isnothing(network) && return Dict{Tuple{String, String}, Tuple{Vector{String}, Vector{String}, Float64}}()
    matches = AEMData.match_aemo_substations(network.substations, grid_substations)
    candidates = Dict(zip(matches.SUBSTATIONID, matches.candidates))
    pairs = Dict{Tuple{String, String}, Set{Tuple{String, String, Float64}}}()
    for c in eachrow(network.circuits)
        (ismissing(c.EQUIPMENTID) || ismissing(c.REGIONID)) && continue
        push!(get!(pairs, (String(c.EQUIPMENTID), String(c.REGIONID)), Set{Tuple{String, String, Float64}}()), (c.from, c.to, c.kv))
    end
    ends = Dict{Tuple{String, String}, Tuple{Vector{String}, Vector{String}, Float64}}()
    for (key, set) in pairs
        length(set) == 1 || continue
        a, b, kv = only(set)
        ca, cb = get(candidates, a, String[]), get(candidates, b, String[])
        isempty(ca) || isempty(cb) || (ends[key] = (ca, cb, kv))
    end
    return ends
end

"""Bus indices of the substations whose name is within 0.1 of the best match to `name`: in `region` first, then in
any region (only in any region with `anywhere_only`), then with direction words dropped from `name`. A name no
substation matches (a wind or solar farm's switchyard, or the tee it connects at) falls back to the buses of the
placed units of the best-matching station."""
# Station codes and misspellings in constraint descriptions.
const _ABBREVIATIONS = (
    r"^YPS$"i => "Yallourn", r"^HWPS$"i => "Hazelwood", r"^ROTS$"i => "Rowville", r"^TIPS$"i => "Torrens Island",
    r"^Robt$"i => "Robertstown", r"^Can$"i => "Canowie", r"^Temp\s*W$"i => "Templers West", r"\bHerron\b"i => "Herons",
    r"\bDumarq\b"i => "Dumaresq", r"\bChinchllia\b"i => "Chinchilla",
)

# Switching stations cut into a grid line, absent from OSM and connecting nothing else in service: either section
# carries the whole line's flow, so a section stands for the line. Ravine and Maragle (Snowy 2.0): Transgrid lines
# 2 and 64; Uungala: the Central-West Orana cut-in of Stubbo to Wellington.
const _CUT_INS = (
    r"^Ravine$"i => ("Upper Tumut", "Yass"), r"^Maragle$"i => ("Upper Tumut", "Lower Tumut"),
    r"^Uungala$"i => ("Stubbo", "Wellington"),
)

"A line element with a cut-in end replaced by the original line's far end."
function through_cut_in(el)
    ends = collect(el.ends)
    for (i, e) in enumerate(ends), (pattern, (a, b)) in _CUT_INS
        occursin(pattern, strip(e)) || continue
        other = ends[3 - i]
        ends[i] = occursin(Regex("\\b" * a * "\\b", "i"), other) ? b : a
    end
    return merge(el, (; ends = Tuple(ends)))
end

function buses_named(inputs, name, region; anywhere_only = false)
    subs = inputs.substations
    name = replace(name, r"\bMt\b\.?"i => "Mount", r"\bMWP\s*(\d)\b"i => s"Morgan Whyalla Pumping Station \1")
    name = replace(strip(name), _ABBREVIATIONS...)
    for query in unique([name, strip(replace(name, r"\b(?:North|South|East|West|Tee)\b"i => ""))]), anywhere in (anywhere_only ? (true,) : (false, true))
        isempty(query) && continue
        tokens = Set(AEM._name_tokens(query))
        # A name holding every word of the query ("Mullumbimby" in a converter's long name) also matches.
        score(n) = max(AEM._name_similarity(query, n), !isempty(tokens) && tokens ⊆ Set(AEM._name_tokens(n)) ? 0.9 : 0.0)
        scored = [
            (score(r.name), r.substation_id) for r in eachrow(subs)
                if !ismissing(r.name) && (anywhere || r.region == region)
        ]
        filter!(t -> t[1] >= 0.5, scored)
        isempty(scored) && continue
        best = maximum(first, scored)
        set = Set(id for (sc, id) in scored if sc >= best - 0.1)
        return [i for (i, s) in enumerate(inputs.buses.substation_id) if s in set]
    end
    for query in unique([name, strip(replace(name, r"\b(?:North|South|East|West|Tee)\b"i => ""))])
        isempty(query) && continue
        tokens = Set(AEM._name_tokens(query))
        score(n) = max(AEM._name_similarity(query, n), !isempty(tokens) && tokens ⊆ Set(AEM._name_tokens(n)) ? 0.9 : 0.0)
        scored = [
            (score(u.STATIONNAME), u.DUID) for u in eachrow(inputs.units)
                if !ismissing(u.STATIONNAME) && u.REGIONID == region && haskey(inputs.bus_of, u.DUID)
        ]
        filter!(t -> t[1] >= 0.5, scored)
        isempty(scored) && continue
        best = maximum(first, scored)
        index_of = Dict(id => i for (i, id) in enumerate(inputs.buses.bus_id))
        return unique([index_of[inputs.bus_of[d]] for (sc, d) in scored if sc >= best - 0.1])
    end
    return Int[]
end

"""Branch index of the line leaving `from` towards `to` on the path of at most `hops` edges that passes through the
fewest other substations (`via_cost` each), then has the least reactance: its first edge, or the first edge past
the tees (`is_tee`) where a third usable branch joins and the circuit count drops: the double-circuit section
before such a tee carries both lines."""
function corridor(adj, br, from::Vector{Int}, to::Vector{Int}; hops = 40, usable = e -> true, via_cost = i -> 0.0, is_tee = i -> false)
    targets = Set(to)
    sources = Set(from)
    best = (Inf, Int[], Int[])
    for s in from
        dist = Dict(s => (0.0, 0))
        frontier = [(s, 0.0, Int[s], Int[])]
        while !isempty(frontier)
            node, d, nodes, edges = popfirst!(frontier)
            node in targets && node != s && (d < best[1] && (best = (d, nodes, edges)); continue)
            length(edges) >= hops && continue
            for (nb, e) in adj[node]
                # The monitored element is a line, not a transformer inside the starting substation.
                isempty(edges) && nb in sources && continue
                usable(e) || continue
                nd = d + br[e].x + (nb in targets ? 0.0 : via_cost(nb))
                haskey(dist, nb) && dist[nb][1] <= nd && continue
                dist[nb] = (nd, length(edges) + 1)
                push!(frontier, (nb, nd, [nodes; nb], [edges; e]))
            end
        end
    end
    _, nodes, edges = best
    isempty(edges) && return 0
    # At a tee, the named line continues past a shared multi-circuit section or a short stub into the substation's yard.
    for (k, e) in enumerate(edges)
        degree = count(t -> usable(t[2]), adj[nodes[k + 1]])
        (k == length(edges) || !is_tee(nodes[k + 1]) || degree < 3) && return e
        next = edges[k + 1]
        (br[e].circuits > br[next].circuits || br[e].x < 0.05 * br[next].x) || return e
    end
    return first(edges)
end

"Solve B z = e_f - e_t in the component of the branch, as a dense vector over all buses (zero elsewhere)."
function transfer(solvers, n, f, t)
    for (members, F) in solvers
        pos = Dict(b => i for (i, b) in enumerate(members))
        (haskey(pos, f) && haskey(pos, t)) || continue
        rhs = zeros(length(members))
        rhs[pos[f]] += 1
        rhs[pos[t]] -= 1
        z = zeros(n)
        z[members[2:end]] = F \ rhs[2:end]
        return z, Set(members)
    end
    return nothing
end

"Sign of a unit's constraint factor relative to an injection: -1 for a scheduled load, else 1."
unit_sign(u)::Float64 = hasproperty(u, :DISPATCHTYPE) && coalesce(u.DISPATCHTYPE, "") == "LOAD" ? -1.0 : 1.0

"Score the grid's sensitivities against every resolved constraint under a variant."
function evaluate(inputs, constraints, factors, v::Variant; sensitivities = nothing)
    buses = inputs.buses
    n = nrow(buses)
    br = branches(inputs, v)
    solvers, _ = factorise(n, br)
    adj = [Tuple{Int, Int}[] for _ in 1:n]
    for (e, b) in enumerate(br)
        push!(adj[b.f], (b.t, e))
        push!(adj[b.t], (b.f, e))
    end
    idx = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    rrn = Dict{String, Int}()
    for (region, (name, kv)) in RRN
        cands = buses_named(inputs, name, region)
        isempty(cands) && continue
        rrn[region] = argmin(i -> abs(buses.voltage_kv[i] - kv), cands)
    end
    # A scheduled load's factor applies to its consumption: the sensitivity of a withdrawal, of opposite sign.
    cp_units = Dict{String, Vector{Tuple{Int, String, Float64}}}()
    for r in eachrow(inputs.units)
        (ismissing(r.CONNECTIONPOINTID) || !haskey(inputs.bus_of, r.DUID) || ismissing(r.REGIONID)) && continue
        push!(
            get!(cp_units, String(r.CONNECTIONPOINTID), Tuple{Int, String, Float64}[]),
            (idx[inputs.bus_of[r.DUID]], String(r.REGIONID), unit_sign(r)),
        )
    end
    sub_name = Dict(r.substation_id => coalesce(r.name, r.substation_id) for r in eachrow(inputs.substations))
    label(i) = string(get(sub_name, buses.substation_id[i], buses.bus_name[i]), " ", round(Int, buses.voltage_kv[i]), " kV")
    describe(e) = e == 0 ? "" : string(label(br[e].f), " to ", label(br[e].t))
    # A named line runs between its two substations: passing through a third costs more than any reactance.
    via_cost(i) = startswith(buses.substation_id[i], "J") ? 0.0 : 10.0
    function resolve(el, region)
        if el.kind === :line
            el = through_cut_in(el)
            e = resolve_line(el, buses_named(inputs, el.ends[1], region), buses_named(inputs, el.ends[2], region), region)
            # A cut-in line keeps its id on one of the new sections, so the bracketed id only stands in for names that fail.
            ids = isnothing(el.id) ? nothing : get(inputs.circuit_ends, (el.id, region), nothing)
            (e != 0 || isnothing(ids)) && return e
            on(subs) = [i for (i, s) in enumerate(buses.substation_id) if s in subs]
            return resolve_line(isnan(el.kv) ? merge(el, (; kv = ids[3])) : el, on(Set(ids[1])), on(Set(ids[2])), region)
        end
        at = Set(buses_named(inputs, el.name, region))
        for (e, b) in enumerate(br)
            b.f in at && b.t in at && Set((buses.voltage_kv[b.f], buses.voltage_kv[b.t])) == Set(el.kv) && return e
        end
        return 0
    end
    function resolve_line(el, a, b, region)
        # Keep the buses at the line's stated voltage, looking in every region when the region's best
        # match has none ("Mudgee" for Mudgeeraba).
        has_kv(x) = any(i -> buses.voltage_kv[i] == el.kv, x)
        if !isnan(el.kv)
            has_kv(a) || (a = buses_named(inputs, el.ends[1], region; anywhere_only = true))
            has_kv(b) || (b = buses_named(inputs, el.ends[2], region; anywhere_only = true))
        end
        at_kv(x) = (y = filter(i -> buses.voltage_kv[i] == el.kv, x); isempty(y) ? x : y)
        isnan(el.kv) || (a = at_kv(a); b = at_kv(b))
        # A line's corridor stays at its voltage: no transformer, no other voltage level.
        usable(e) = isnan(el.kv) || (buses.voltage_kv[br[e].f] == el.kv && buses.voltage_kv[br[e].t] == el.kv)
        return isempty(a) || isempty(b) ? 0 : corridor(adj, br, a, b; usable, via_cost, is_tee = i -> startswith(buses.substation_id[i], "J"))
    end
    rows = NamedTuple[]
    points = NamedTuple[]
    row(c, status; n = 0, r2 = NaN, r = NaN, slope = NaN, m = 0, k = 0) =
        push!(rows, (; c.genconid, status, n, r2, r, slope, monitored = describe(m), tripped = describe(k)))
    for c in eachrow(constraints)
        parsed = parse_description(c.descr)
        isnothing(parsed) && (row(c, "unparsed"); continue)
        parsed.trip === :unknown && (row(c, "trip not parsed"); continue)
        parsed.outage === :unknown && (row(c, "outage not parsed"); continue)
        region = get(REGION_OF_PREFIX, first(c.genconid), nothing)
        isnothing(region) && (row(c, "region not in the constraint id"); continue)
        m = resolve(parsed.monitored, region)
        m == 0 && (row(c, "monitored element not found"); continue)
        zm = transfer(solvers, n, br[m].f, br[m].t)
        isnothing(zm) && (row(c, "monitored element islanded"; m); continue)
        zm, comp = zm
        # Flow on m per MW injected at bus i: z_m[i] / x_m (z solves B z = e_f - e_t; B symmetric).
        sens = zm ./ br[m].x
        k = 0
        if parsed.trip isa NamedTuple
            k = resolve(parsed.trip, region)
            k == 0 && (row(c, "tripped element not found"; m); continue)
        end
        # A trip resolving to the monitored branch is its parallel circuit, inside the same grid branch.
        k == m && (k = 0)
        # Branches out of service with the circuits removed from each (the outage first, then the trip).
        removed = Pair{Int, Int}[]
        if parsed.outage isa NamedTuple
            o = resolve(parsed.outage, region)
            o == 0 && (row(c, "outage element not found"; m, k); continue)
            o == m && br[m].circuits == 1 && (row(c, "outage is the monitored element"; m, k); continue)
            push!(removed, o => parsed.outage_circuits)
        end
        if k != 0
            j = findfirst(p -> first(p) == k, removed)
            isnothing(j) ? push!(removed, k => 1) : (removed[j] = k => last(removed[j]) + 1)
        end
        if !isempty(removed)
            ks = first.(removed)
            α = [min(last(p) / br[first(p)].circuits, 1.0) for p in removed]
            zs = [first(transfer(solvers, n, br[q].f, br[q].t)) for q in ks]
            pmk = [(zm[br[q].f] - zm[br[q].t]) / br[m].x for q in ks]
            pkk = [(zs[b][br[ks[a]].f] - zs[b][br[ks[a]].t]) / br[ks[a]].x for a in eachindex(ks), b in eachindex(ks)]
            sk = reduce(hcat, [z ./ br[q].x for (z, q) in zip(zs, ks)])'
            # Partial outages: s_m' = s_m + P_mK (I - diag(α) P_KK)⁻¹ diag(α) S_K, with S_K the rows z_k / x_k.
            mat = I - Diagonal(α) * pkk
            abs(det(mat)) < 1.0e-6 && (row(c, "contingency islands the network"; m, k); continue)
            sens = sens .+ vec(pmk' * (mat \ (α .* sk)))
        end
        model, actual, cps = Float64[], Float64[], String[]
        for f in eachrow(filter(:genconid => ==(c.genconid), factors))
            us = get(cp_units, String(f.cpid), nothing)
            isnothing(us) && continue
            i, ur, sign = first(us)
            (i in comp && haskey(rrn, ur) && rrn[ur] in comp) || continue
            push!(model, sign * (sens[i] - sens[rrn[ur]]))
            push!(actual, f.factor)
            push!(cps, String(f.cpid))
        end
        length(model) < 3 && (row(c, "fewer than 3 placed units"; n = length(model), m, k); continue)
        slope = sum(model .* actual) / max(sum(model .^ 2), 1.0e-12)
        r2 = 1 - sum((actual .- slope .* model) .^ 2) / sum(actual .^ 2)
        r = std(model) > 0 && std(actual) > 0 ? cor(model, actual) * sign(slope) : NaN
        isnothing(sensitivities) || (sensitivities[c.genconid] = (; sens, rrn = copy(rrn), slope, r2))
        row(c, "resolved"; n = length(model), r2, r, slope, m, k)
        append!(points, [(; c.genconid, connection_point = cp, model = x, factor = y, fitted = slope * x) for (cp, x, y) in zip(cps, model, actual)])
    end
    return DataFrame(rows), DataFrame(points)
end

"""Model factor of every interconnector in a constraint: the change of the constraint's left-hand side per MW of
metered flow in the interconnector's positive direction, in the constraint's own units (`slope` times the grid's
sensitivity). A flow from region A to region B raises A's net export and lowers B's, which at the regional reference
nodes is a withdrawal at B and an injection at A: the factor is `sens[rrn A] - sens[rrn B]`. A DC link also injects
at its ends, so it adds `sens[to end] - sens[from end]` on top. EnergyConnect has no interconnector of its own: its
flow is inside V-SA and VIC1-NSW1, so its transfer is the regional one and the grid's physical split sets the factor."""
function model_factors(inputs, s)
    buses = inputs.buses
    idx = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    out = Dict{String, Float64}()
    for (ic, (from, to)) in IC_REGIONS
        (haskey(s.rrn, from) && haskey(s.rrn, to)) || continue
        x = s.sens[s.rrn[from]] - s.sens[s.rrn[to]]
        dc = filter(:interconnector_id => ==(ic), inputs.dclinks)
        if !isempty(dc)
            a, b = idx[only(dc).from_bus], idx[only(dc).to_bus]
            buses.region[a] == from || ((a, b) = (b, a))
            x += s.sens[b] - s.sens[a]
        end
        out[ic] = s.slope * x
    end
    return out
end

"""Score the model's interconnector factors against AEMO's, by variant and interconnector. A factor AEMO does not
list is zero; the model's is zero when its magnitude is below `threshold`, AEMO's publication limit. Rows: constraints
scored, those `with_aemo_term`, RMSE and correlation over those, RMSE over all with the tolerance, and the
no-term constraints where the model's factor overshoots."""
function interconnector_scores(inputs, constraints, factors, icf, threshold, variants)
    actual = Dict((r.genconid, r.ic) => r.factor for r in eachrow(icf))
    rows = NamedTuple[]
    points = NamedTuple[]
    rms(x) = isempty(x) ? NaN : sqrt(mean(abs2, x))
    for v in variants
        sens = Dict{String, Any}()
        evaluate(inputs, constraints, factors, v; sensitivities = sens)
        modelled = Dict(g => model_factors(inputs, s) for (g, s) in sens)
        # The constraint's own region is the first letter of its id: N, V, S, Q or T.
        subsets = Tuple{String, Function}[("r2 >= $R2_MIN", g -> true)]
        append!(subsets, [("r2 >= $R2_MIN, $(p)>> constraints", g -> first(g) == p) for p in ('N', 'V', 'S')])
        for (subset, in_subset) in subsets
            ids = [g for (g, s) in sens if s.r2 >= R2_MIN && in_subset(g)]
            for ic in sort!(collect(keys(IC_REGIONS)))
                err_all, err_present, mod_p, aem_p, over = Float64[], Float64[], Float64[], Float64[], Float64[]
                for g in ids
                    m = get(modelled[g], ic, NaN)
                    isnan(m) && continue
                    a = get(actual, (g, ic), nothing)
                    if isnothing(a)
                        push!(err_all, abs(m) > threshold ? m : 0.0)
                        abs(m) > threshold && push!(over, m)
                    else
                        push!(err_all, m - a)
                        push!(err_present, m - a)
                        push!(mod_p, m)
                        push!(aem_p, a)
                        subset == first(subsets)[1] && push!(points, (; variant = v.name, interconnector = ic, genconid = g, aemo = a, model = m))
                    end
                end
                push!(
                    rows, (;
                        variant = v.name, subset, interconnector = ic, constraints = length(err_all), with_aemo_term = length(aem_p),
                        rmse_with_term = rms(err_present),
                        corr_with_term = length(aem_p) >= 3 && std(mod_p) > 0 && std(aem_p) > 0 ? cor(mod_p, aem_p) : NaN,
                        rms_aemo_term = rms(aem_p), no_term_overshoot = length(over), rms_overshoot = rms(over), rmse_all = rms(err_all),
                    )
                )
            end
        end
    end
    return DataFrame(rows), DataFrame(points)
end

function main()
    mms = DuckDB.DB()
    constraints = binding_constraints(mms)
    factors = constraint_factors(mms, constraints.genconid)
    inputs = load_inputs()
    variants = [
        Variant(; name = "as built"),
        Variant(; name = "transformers x0.5", transformer_scale = 0.5),
        Variant(; name = "transformers x2", transformer_scale = 2.0),
        Variant(; name = "sub-transmission (<=132 kV) x2", x_scale = Dict(66.0 => 2.0, 110.0 => 2.0, 132.0 => 2.0)),
        Variant(; name = "sub-transmission (<=132 kV) x0.5", x_scale = Dict(66.0 => 0.5, 110.0 => 0.5, 132.0 => 0.5)),
        Variant(; name = "66 kV dropped", min_line_kv = 110.0),
        Variant(; name = "border ties below 220 kV open", open_border_kv = 220.0),
    ]
    summary = DataFrame()
    detail = DataFrame()
    points = DataFrame()
    for v in variants
        d, pts = evaluate(inputs, constraints, factors, v)
        pts.variant .= v.name
        append!(points, pts; promote = true)
        d.variant .= v.name
        ok = filter(:status => ==("resolved"), d)
        push!(
            summary, (;
                variant = v.name, resolved = nrow(ok), median_r2 = round(median(ok.r2); digits = 3),
                mean_r2 = round(mean(ok.r2); digits = 3), share_r2_above_0_8 = round(mean(ok.r2 .> 0.8); digits = 3),
                median_r = round(median(filter(isfinite, ok.r)); digits = 3),
            ); promote = true,
        )
        append!(detail, d; promote = true)
        @info "variant" v.name nrow(ok) median(ok.r2)
    end
    show(stdout, summary; allrows = true)
    println()
    base = filter(:variant => ==("as built"), detail)
    base = leftjoin(base, select(constraints, :genconid, :binding, :descr => ByRow(d -> first(d, 90)) => :description); on = :genconid)
    sort!(base, [:status, :binding]; rev = [false, true])
    save_analysis("layer3_variants", summary)
    save_analysis("layer3_constraints", leftjoin(detail, select(constraints, :genconid, :binding, :descr); on = :genconid))
    save_analysis("layer3_points", points)
    wide = binding_constraints(mms; limit = N_WIDE, dispatched = true)
    wide_factors = constraint_factors(mms, wide.genconid)
    icf = interconnector_factors(mms, wide.genconid)
    threshold = publication_threshold(mms)
    ic_scores, ic_points = interconnector_scores(inputs, wide, wide_factors, icf, threshold, pec_variants(inputs))
    save_analysis("layer3_interconnector_scores", ic_scores)
    save_analysis("layer3_interconnector_points", ic_points)
    show(stdout, ic_scores; allrows = true, truncate = 40)
    println()
    lines = String[
        "# Layer 3: grid sensitivities against NEMDE thermal constraint factors",
        "",
        "Generated by `scripts/grid_validation/layer3_constraints.jl` on $(today()). The $(nrow(constraints)) " *
            "system-normal thermal constraints binding most often in $(Dates.format(MONTH, "yyyy-mm")); factors in force " *
            "on $(Dates.format(AS_OF, "yyyy-mm-dd")). `r2` is the uncentred R² of the factors on the grid's sensitivities " *
            "through the origin, `r` their correlation, `slope` the scale between them.",
        "",
        "## Variants",
        "",
        md_table(summary)...,
        "",
        "## Constraints (as built)",
        "",
        md_table(select(base, :genconid, :binding, :status, :n, :r2, :r, :slope, :description); digits = 3)...,
        "",
        "## Grid branches the resolved constraints monitor and trip (as built)",
        "",
        md_table(select(filter(:status => ==("resolved"), base), :genconid, :monitored, :tripped))...,
        "",
        "## Interconnector factors",
        "",
        "The weight of each interconnector's metered flow in the constraints' left-hand sides " *
            "(`SPDINTERCONNECTORCONSTRAINT`, in force on $(Dates.format(AS_OF, "yyyy-mm-dd"))) against the grid's. " *
            "The sample is the $(nrow(wide)) system-normal thermal constraints dispatched in $(Dates.format(MONTH, "yyyy-mm")) " *
            "(up to $N_WIDE, binding ones first); `r2 >= $R2_MIN` keeps those whose unit factors the grid explains. " *
            "A flow from region A to region B has the factor `sens[A reference node] - sens[B reference node]` (a DC link adds " *
            "its two ends), scaled by the constraint's fitted slope. EnergyConnect is inside V-SA and VIC1-NSW1, so the grid's " *
            "physical split decides what they get. AEMO lists no term below $(round(threshold; digits = 3)); " *
            "such a term is zero, and the model's counts as zero below that magnitude. `no_term_overshoot` counts constraints " *
            "with no AEMO term where the grid's is larger. The variants are the grid as built (every line, all of PEC), the grid in " *
            "service on 2026-06-01 by the `in_service_from` dates of the grid cache (stage 1 only, the network of June 2026) with the " *
            "Bundey to Buronga line passive, and that grid with the line held by its phase shifting transformer (it then carries a fixed flow and has no sensitivity).",
        "",
        md_table(ic_scores; digits = 3)...,
    ]
    write_report("layer3-constraints.md", lines)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main()
