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
using Printf
using Statistics
import AustralianElectricityMarkets as AEM

const MONTH = Date(2026, 6, 1)
const AS_OF = DateTime(2026, 6, 15)
const N_CONSTRAINTS = 150
const REGION_OF_PREFIX = Dict('N' => "NSW1", 'Q' => "QLD1", 'V' => "VIC1", 'S' => "SA1", 'T' => "TAS1")
# Regional reference nodes: substation name and voltage.
const RRN = Dict(
    "NSW1" => ("Sydney West", 330.0), "QLD1" => ("South Pine", 275.0), "VIC1" => ("Thomastown", 220.0),
    "SA1" => ("Torrens Island", 275.0), "TAS1" => ("George Town", 220.0),
)

"Most often binding system-normal thermal constraints of the month, with their latest description."
function binding_constraints(mms)
    month = Dates.format(MONTH, "yyyy-mm-dd")
    return DataFrame(
        DuckDB.execute(
            mms, """
            WITH b AS (
                SELECT CONSTRAINTID, count(*) n FROM read_parquet('$HIVE/DISPATCHCONSTRAINT/archive_month=$month/*.parquet')
                WHERE CAST(MARGINALVALUE AS DOUBLE) <> 0 AND CAST(INTERVENTION AS INT) = 0 GROUP BY 1),
            g AS (
                SELECT GENCONID, arg_max(DESCRIPTION, EFFECTIVEDATE) descr, arg_max(LIMITTYPE, EFFECTIVEDATE) lt
                FROM read_parquet('$HIVE/GENCONDATA/archive_month=*/*.parquet') GROUP BY 1)
            SELECT b.CONSTRAINTID genconid, b.n binding, g.descr FROM b JOIN g ON b.CONSTRAINTID = g.GENCONID
            WHERE g.lt = 'Thermal' AND regexp_matches(g.descr, '^\\s*Out\\s*=\\s*Nil', 'i')
            ORDER BY n DESC LIMIT $N_CONSTRAINTS"""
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

const _NOISE = r"\((?:[^()]*)\)|\b\d+(?:\.\d+)?\s*kV\b|\b(?:line|lines|feeder|fdr|cct|circuit|trip|outage)\b|#\s*\d+|\bNo\.?\s*\d+\b|\busing\s+\d+\s*mins?\s+rating\b|\s+with\s+.*$|\b(?:one|the|of|other|either|a)\b"i

"Endpoint names of `text` ('A to B' or 'A - B'; the first two of a three-ended line), or nothing."
function endpoints(text)
    t = strip(replace(text, _NOISE => " "))
    parts = split(t, r"\s+to\s+|\s*-\s+|\s+-\s*|(?<=[a-z])-(?=[A-Z])"i)
    length(parts) in (2, 3) || return nothing
    a, b = strip.(replace.(parts, r"\s+" => " "))
    (isempty(a) || isempty(b)) && return nothing
    return (String(a), String(b))
end

const _TX = r"([A-Za-z][A-Za-z .'-]*?)\s+(\d{2,3})\s*/\s*(\d{2,3})\s*kV\s*(?:[A-Z]\s+)?(?:TX|transformer)"i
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
    return (; kind = :line, ends, kv = isnothing(v) ? NaN : parse(Float64, v.captures[1]))
end

same_element(a, b) = a.kind == b.kind && (a.kind === :line ? Set(a.ends) == Set(b.ends) : a.name == b.name)

"""Monitored and tripped elements of a constraint description. The trip is nothing for Nil, `:parallel` for the
other circuit or transformer, `:unknown` when it does not parse."""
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
    elseif occursin(r"\bother\b|\bremaining\b"i, trip_text)
        :parallel
    else
        something(element(trip_text), :unknown)
    end
    trip isa NamedTuple && same_element(trip, monitored) && (trip = :parallel)
    return (; monitored, trip)
end

"Grid inputs: buses, branches tables, substation names, and units on buses with region and connection point."
function load_inputs()
    db = aem_connect(CONFIG)
    buses = read_grid_buses(db)
    substations = read_grid_substations(db)
    lines = read_grid_lines(db)
    transformers = read_grid_transformers(db)
    units = AEM.read_units(db, DateTime(2026, 6, 1, 0, 5):Minute(5):DateTime(2026, 7, 1, 0, 0))
    placement = AEM.unit_bus_map(db, units)
    bus_id_of = Dict(zip(buses.bus_name, buses.bus_id))
    bus_of = Dict(r.DUID => bus_id_of[r.bus_name] for r in eachrow(placement) if r.method != "fallback")
    unit_rows = unique(units, :DUID)
    return (; buses, substations, lines, transformers, bus_of, units = unit_rows)
end

"""Bus indices of the substations whose name is within 0.1 of the best match to `name`: in `region` first, then in
any region (only in any region with `anywhere_only`), then with direction words dropped from `name`. A name no
substation matches (a wind or solar farm's switchyard, or the tee it connects at) falls back to the buses of the
placed units of the best-matching station."""
function buses_named(inputs, name, region; anywhere_only = false)
    subs = inputs.substations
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
    for (k, e) in enumerate(edges)
        degree = count(t -> usable(t[2]), adj[nodes[k + 1]])
        (k == length(edges) || !is_tee(nodes[k + 1]) || degree < 3 || br[e].circuits <= br[edges[k + 1]].circuits) && return e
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

"Score the grid's sensitivities against every resolved constraint under a variant."
function evaluate(inputs, constraints, factors, v::Variant)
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
    cp_units = Dict{String, Vector{Tuple{Int, String}}}()
    for r in eachrow(inputs.units)
        (ismissing(r.CONNECTIONPOINTID) || !haskey(inputs.bus_of, r.DUID) || ismissing(r.REGIONID)) && continue
        push!(get!(cp_units, String(r.CONNECTIONPOINTID), Tuple{Int, String}[]), (idx[inputs.bus_of[r.DUID]], String(r.REGIONID)))
    end
    sub_name = Dict(r.substation_id => coalesce(r.name, r.substation_id) for r in eachrow(inputs.substations))
    label(i) = string(get(sub_name, buses.substation_id[i], buses.bus_name[i]), " ", round(Int, buses.voltage_kv[i]), " kV")
    describe(e) = e == 0 ? "" : string(label(br[e].f), " to ", label(br[e].t))
    # A named line runs between its two substations: passing through a third costs more than any reactance.
    via_cost(i) = startswith(buses.substation_id[i], "J") ? 0.0 : 10.0
    function resolve(el, region)
        if el.kind === :line
            a, b = buses_named(inputs, el.ends[1], region), buses_named(inputs, el.ends[2], region)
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
        at = Set(buses_named(inputs, el.name, region))
        for (e, b) in enumerate(br)
            b.f in at && b.t in at && Set((buses.voltage_kv[b.f], buses.voltage_kv[b.t])) == Set(el.kv) && return e
        end
        return 0
    end
    rows = NamedTuple[]
    points = NamedTuple[]
    row(c, status; n = 0, r2 = NaN, r = NaN, slope = NaN, m = 0, k = 0) =
        push!(rows, (; c.genconid, status, n, r2, r, slope, monitored = describe(m), tripped = describe(k)))
    for c in eachrow(constraints)
        parsed = parse_description(c.descr)
        isnothing(parsed) && (row(c, "unparsed"); continue)
        parsed.trip === :unknown && (row(c, "trip not parsed"); continue)
        region = REGION_OF_PREFIX[first(c.genconid)]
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
        if k != 0
            zk = first(transfer(solvers, n, br[k].f, br[k].t))
            ptdf_mk = (zm[br[k].f] - zm[br[k].t]) / br[m].x
            ptdf_kk = (zk[br[k].f] - zk[br[k].t]) / br[k].x
            # The trip takes out one circuit of the grid branch: a partial outage of a fraction `α` of it.
            α = 1 / br[k].circuits
            abs(1 - α * ptdf_kk) < 1.0e-6 && (row(c, "trip islands the network"; m, k); continue)
            sens = sens .+ (α * ptdf_mk / (1 - α * ptdf_kk)) .* (zk ./ br[k].x)
        end
        model, actual, cps = Float64[], Float64[], String[]
        for f in eachrow(filter(:genconid => ==(c.genconid), factors))
            us = get(cp_units, String(f.cpid), nothing)
            isnothing(us) && continue
            i, ur = first(us)
            (i in comp && haskey(rrn, ur) && rrn[ur] in comp) || continue
            push!(model, sens[i] - sens[rrn[ur]])
            push!(actual, f.factor)
            push!(cps, String(f.cpid))
        end
        length(model) < 3 && (row(c, "fewer than 3 placed units"; n = length(model), m, k); continue)
        slope = sum(model .* actual) / max(sum(model .^ 2), 1.0e-12)
        r2 = 1 - sum((actual .- slope .* model) .^ 2) / sum(actual .^ 2)
        r = std(model) > 0 && std(actual) > 0 ? cor(model, actual) * sign(slope) : NaN
        row(c, "resolved"; n = length(model), r2, r, slope, m, k)
        append!(points, [(; c.genconid, connection_point = cp, model = x, factor = y, fitted = slope * x) for (cp, x, y) in zip(cps, model, actual)])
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
    ]
    write_report("layer3-constraints.md", lines)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main()
