# Layer 2: DC flow replay of the open-data grid against metered interconnector flows.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer2_flows.jl
#
# Each sampled interval injects every unit's SCADA output (DISPATCHLOAD.INITIALMW) at its mapped bus, fixes the
# DC links to their metered flow, and spreads each region's demand (its injections less its metered net export,
# so losses and non-scheduled generation are inside it) over the load participation buses. With every region
# balanced, the flow across a boundary of the regional chain is fixed by the data; what the replay tests is the
# split of South Australia's exports between Heywood (V-SA) and EnergyConnect, and the region labels of buses
# at the borders. Parameter variants are compared on the same intervals.
include(joinpath(@__DIR__, "common.jl"))
include(joinpath(@__DIR__, "dc_model.jl"))
using .GridValidation
using AustralianElectricityMarkets
using DataFrames
using Dates
using DuckDB
using LinearAlgebra
using Printf
using SparseArrays
using Statistics
import AustralianElectricityMarkets as AEM

const MONTH = Date(2026, 6, 1)
# Four intervals a day on every other day of the month.
const SAMPLE = [DateTime(2026, 6, d, h, 0) for d in 1:2:29 for h in (3, 9, 13, 19)]

# Metered direction of each interconnector: from region, to region.
const IC_REGIONS = Dict(
    "NSW1-QLD1" => ("NSW1", "QLD1"), "VIC1-NSW1" => ("VIC1", "NSW1"), "V-SA" => ("VIC1", "SA1"),
    "T-V-MNSP1" => ("TAS1", "VIC1"), "V-S-MNSP1" => ("VIC1", "SA1"), "N-Q-MNSP1" => ("NSW1", "QLD1"),
)
const AC_INTERCONNECTORS = ["NSW1-QLD1", "VIC1-NSW1", "V-SA"]


"Grid tables, units on buses, and the sampled measurements."
function load_inputs()
    db = aem_connect(CONFIG)
    buses = read_grid_buses(db)
    lines = read_grid_lines(db)
    substations = read_grid_substations(db)
    transformers = read_grid_transformers(db)
    dclinks = read_grid_dclinks(db)
    participation = read_load_participation(db)
    units = AEM.read_units(db, DateTime(2026, 6, 1, 0, 5):Minute(5):DateTime(2026, 7, 1, 0, 0))
    placement = AEM.unit_bus_map(db, units)
    bus_id_of = Dict(zip(buses.bus_name, buses.bus_id))
    bus_of = Dict(r.DUID => bus_id_of[r.bus_name] for r in eachrow(placement))
    connection_of = Dict(r.DUID => bus_id_of[r.connection_bus_name] for r in eachrow(placement))
    kind_of = Dict(String(r.DUID) => String(coalesce(r.DISPATCHTYPE, "GENERATOR")) for r in eachrow(units))
    stamps = join(["TIMESTAMP '" * Dates.format(t, "yyyy-mm-dd HH:MM:SS") * "'" for t in SAMPLE], ", ")
    month = Dates.format(MONTH, "yyyy-mm-dd")
    mms = DuckDB.DB()
    dispatch = DataFrame(
        DuckDB.execute(
            mms, """
            SELECT SETTLEMENTDATE, DUID, CAST(INITIALMW AS DOUBLE) mw
            FROM read_parquet('$HIVE/DISPATCHLOAD/archive_month=$month/*.parquet')
            WHERE CAST(INTERVENTION AS INT) = 0 AND SETTLEMENTDATE IN ($stamps) AND INITIALMW IS NOT NULL"""
        )
    )
    flows = DataFrame(
        DuckDB.execute(
            mms, """
            SELECT SETTLEMENTDATE, INTERCONNECTORID, CAST(METEREDMWFLOW AS DOUBLE) metered, CAST(MWFLOW AS DOUBLE) target
            FROM read_parquet('$HIVE/DISPATCHINTERCONNECTORRES/archive_month=$month/*.parquet')
            WHERE CAST(INTERVENTION AS INT) = 0 AND SETTLEMENTDATE IN ($stamps)"""
        )
    )
    # Units trade in their market region wherever their bus lies (Murray and Hume's Victorian unit sit in NSW).
    region_of_unit = Dict(String(r.DUID) => String(r.REGIONID) for r in eachrow(units) if !ismissing(r.REGIONID))
    name_of = Dict(zip(buses.bus_id, buses.bus_name))
    region_of_bus = Dict(zip(buses.bus_id, buses.region))
    relabelled = sort!(
        DataFrame(
            [
                (; DUID = d, bus_name = name_of[b], bus_region = region_of_bus[b], market_region = region_of_unit[d])
                    for (d, b) in bus_of if haskey(region_of_unit, d) && region_of_unit[d] != region_of_bus[b]
            ]
        ), :DUID
    )
    @info "units whose market region differs from their bus's region" nrow(relabelled)
    unmapped = setdiff(unique(dispatch.DUID), keys(bus_of))
    isempty(unmapped) || @info "DUIDs dispatched but not placed (ignored)" length(unmapped) first(unmapped, 10)
    return (; buses, substations, lines, transformers, dclinks, participation, bus_of, connection_of, kind_of, region_of_unit, dispatch, flows, placement, relabelled)
end


"Bus angles (MW-scaled) for injections `p`; each component's imbalance is spread over its `sink` weights."
function angles(n, solvers, p, sink)
    θ = zeros(n)
    for (members, F) in solvers
        q = p[members]
        w = sink[members]
        total = sum(w)
        q .-= sum(q) .* (total > 0 ? w ./ total : fill(1 / length(members), length(members)))
        θ[members[2:end]] = F \ q[2:end]
    end
    return θ
end

"""Injections of one interval, the metered interconnector flows used, and the flow each pair of regions exchanges
at connection points: a unit or a load share whose region differs from its bus's region crosses the boundary there."""
function injections(inputs, stamp)
    buses = inputs.buses
    n = nrow(buses)
    idx = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    p = zeros(n)
    generation = Dict(r => 0.0 for r in unique(buses.region))
    at_connection = Dict{Tuple{String, String}, Float64}()
    units = filter(:SETTLEMENTDATE => ==(stamp), inputs.dispatch)
    for r in eachrow(units)
        haskey(inputs.bus_of, r.DUID) || continue
        sign = get(inputs.kind_of, r.DUID, "GENERATOR") == "LOAD" ? -1.0 : 1.0
        i = idx[inputs.bus_of[r.DUID]]
        p[i] += sign * r.mw
        market = get(inputs.region_of_unit, r.DUID, buses.region[i])
        generation[market] += sign * r.mw
        market == buses.region[i] || (at_connection[(market, buses.region[i])] = get(at_connection, (market, buses.region[i]), 0.0) + sign * r.mw)
    end
    metered = Dict(r.INTERCONNECTORID => r.metered for r in eachrow(filter(:SETTLEMENTDATE => ==(stamp), inputs.flows)))
    export_of = Dict(r => 0.0 for r in keys(generation))
    for (ic, (from, to)) in IC_REGIONS
        f = get(metered, ic, 0.0)
        export_of[from] += f
        export_of[to] -= f
    end
    for dc in eachrow(inputs.dclinks)
        f = get(metered, dc.interconnector_id, 0.0)
        from_region = IC_REGIONS[dc.interconnector_id][1]
        a, b = idx[dc.from_bus], idx[dc.to_bus]
        buses.region[a] == from_region || ((a, b) = (b, a))
        p[a] -= f
        p[b] += f
    end
    for r in eachrow(inputs.participation)
        i = idx[r.bus_id]
        demand = (generation[r.region] - export_of[r.region]) * r.weight
        p[i] -= demand
        r.region == buses.region[i] || (at_connection[(buses.region[i], r.region)] = get(at_connection, (buses.region[i], r.region), 0.0) + demand)
    end
    return p, metered, at_connection
end

"Flows across region boundaries for every sampled interval under a variant."
function replay(inputs, v::Variant)
    n = nrow(inputs.buses)
    br = branches(inputs, v)
    solvers, comps = factorise(n, br)
    region = inputs.buses.region
    rows = NamedTuple[]
    imbalance = Float64[]
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    sink = zeros(n)
    for r in eachrow(inputs.participation)
        sink[idx[r.bus_id]] += r.weight
    end
    dc_ends = [(idx[d.from_bus], idx[d.to_bus], d.interconnector_id) for d in eachrow(inputs.dclinks)]
    # Directlink is in series with the Terranora AC lines: where both its ends share a region, the AC lines carry it.
    terranora_ac = any(e[3] == "N-Q-MNSP1" && region[e[1]] == region[e[2]] for e in dc_ends)
    # A phase-shifter-controlled line carries `controlled_mw` from its South Australian end to the other end.
    controlled = nothing
    if !isempty(v.controlled)
        l = only(filter(:line_id => ==(v.controlled), inputs.lines))
        a, b = idx[l.from_bus], idx[l.to_bus]
        region[a] == "SA1" || ((a, b) = (b, a))
        controlled = (; a, b, mw = v.controlled_mw)
    end
    for stamp in SAMPLE
        p, metered, at_connection = injections(inputs, stamp)
        isempty(metered) && continue
        if !isnothing(controlled)
            p[controlled.a] -= controlled.mw
            p[controlled.b] += controlled.mw
        end
        θ = angles(n, solvers, p, sink)
        push!(imbalance, sum(abs(sum(p[m])) for m in comps))
        boundary = copy(at_connection)
        isnothing(controlled) || region[controlled.a] == region[controlled.b] ||
            (boundary[(region[controlled.a], region[controlled.b])] = get(boundary, (region[controlled.a], region[controlled.b]), 0.0) + controlled.mw)
        for b in br
            region[b.f] == region[b.t] && continue
            flow = (θ[b.f] - θ[b.t]) / b.x
            key = (region[b.f], region[b.t])
            boundary[key] = get(boundary, key, 0.0) + flow
        end
        across(a, z) = get(boundary, (a, z), 0.0) - get(boundary, (z, a), 0.0)
        for ic in AC_INTERCONNECTORS
            from, to = IC_REGIONS[ic]
            measured = metered[ic] + (ic == "NSW1-QLD1" && terranora_ac ? metered["N-Q-MNSP1"] : 0.0)
            push!(rows, (; variant = v.name, stamp, interconnector = ic, metered = measured, model = across(from, to)))
        end
        push!(rows, (; variant = v.name, stamp, interconnector = "SA1-NSW1 (EnergyConnect)", metered = NaN, model = across("SA1", "NSW1")))
        # AEMO meters EnergyConnect's flow as South Australia to Victoria (V-SA) and Victoria to New South Wales.
        push!(
            rows, (;
                variant = v.name, stamp, interconnector = "V-SA incl. EnergyConnect", metered = metered["V-SA"],
                model = across("VIC1", "SA1") - across("SA1", "NSW1"),
            )
        )
        push!(
            rows, (;
                variant = v.name, stamp, interconnector = "VIC1-NSW1 incl. EnergyConnect", metered = metered["VIC1-NSW1"],
                model = across("VIC1", "NSW1") + across("SA1", "NSW1"),
            )
        )
    end
    return DataFrame(rows), mean(imbalance), terranora_ac
end

"Error statistics of the model against metered flows, by interconnector."
function score(df)
    out = combine(
        groupby(df, [:variant, :interconnector]),
        :metered => (m -> round(mean(m); digits = 1)) => :metered_mean,
        :model => (m -> round(mean(m); digits = 1)) => :model_mean,
        [:metered, :model] => ((a, b) -> all(isnan, a) ? NaN : round(sqrt(mean((b .- a) .^ 2)); digits = 1)) => :rmse,
        [:metered, :model] => ((a, b) -> all(isnan, a) ? NaN : round(cor(a, b); digits = 3)) => :correlation,
    )
    return out
end

"""Statistics of the modelled South Australia to New South Wales flow E (EnergyConnect) per variant. AEMO publishes no
flow for it: it is inside the metered V-SA and VIC1-NSW1 flows, so E is the model's free quantity."""
function ec_statistics(df)
    ec = filter(:interconnector => ==("SA1-NSW1 (EnergyConnect)"), df)
    return combine(
        groupby(ec, :variant),
        :model => (m -> round(mean(m); digits = 1)) => :mean_mw,
        :model => (m -> round(sqrt(mean(m .^ 2)); digits = 1)) => :rms_mw,
        :model => (m -> round(quantile(m, 0.05); digits = 1)) => :p05,
        :model => (m -> round(quantile(m, 0.95); digits = 1)) => :p95,
        :model => (m -> round(maximum(abs, m); digits = 1)) => :max_abs,
        :model => (m -> round(mean(abs.(m) .> 150); digits = 2)) => :share_above_150,
    )
end

"Dispatched units on buses outside the two largest AC components (mainland and Tasmania), with their mean output."
function stranded_units(inputs, v::Variant)
    n = nrow(inputs.buses)
    _, comps = factorise(n, branches(inputs, v))
    sort!(comps; by = length, rev = true)
    main = Set(vcat(comps[1], comps[2]))
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    out = combine(groupby(inputs.dispatch, :DUID), :mw => (m -> round(mean(m); digits = 1)) => :mean_mw)
    filter!(r -> haskey(inputs.bus_of, r.DUID) && !(idx[inputs.bus_of[r.DUID]] in main) && r.mean_mw != 0, out)
    out.bus_name = [inputs.buses.bus_name[idx[inputs.bus_of[d]]] for d in out.DUID]
    out.component_size = [only(length(c) for c in comps if idx[inputs.bus_of[d]] in c) for d in out.DUID]
    return sort!(out, :mean_mw; by = abs, rev = true)
end

function main()
    inputs = load_inputs()
    variants = [
        Variant(; name = "as built"),
        Variant(; name = "border ties below 220 kV open", open_border_kv = 220.0),
        Variant(; name = "lines below 110 kV dropped", min_line_kv = 110.0),
        Variant(; name = "border ties below 220 kV open, lines below 110 kV dropped", open_border_kv = 220.0, min_line_kv = 110.0),
        Variant(; name = "transformers x0.5", transformer_scale = 0.5),
        Variant(; name = "transformers x2", transformer_scale = 2.0),
        Variant(; name = "sub-transmission (<=132 kV) x0.5", x_scale = Dict(66.0 => 0.5, 110.0 => 0.5, 132.0 => 0.5)),
        Variant(; name = "sub-transmission (<=132 kV) x2", x_scale = Dict(66.0 => 2.0, 110.0 => 2.0, 132.0 => 2.0)),
        Variant(; name = "275-500 kV x1.25", x_scale = Dict(275.0 => 1.25, 330.0 => 1.25, 500.0 => 1.25)),
        pec_variants(inputs)[2:end]...,
    ]
    results = DataFrame()
    imbalances = Dict{String, Float64}()
    for v in variants
        df, imb, terranora_ac = replay(inputs, v)
        terranora_ac && v === first(variants) && @info "NSW1-QLD1 is compared with QNI plus Terranora (Directlink ends share a region)"
        append!(results, df; promote = true)
        imbalances[v.name] = imb
        @info "variant" v.name imb
    end
    scores = score(results)
    ec_stats = ec_statistics(results)
    show(stdout, scores; allrows = true, truncate = 60)
    println()
    lines = String[
        "# Layer 2: DC flow replay against metered interconnector flows",
        "",
        "Generated by `scripts/grid_validation/layer2_flows.jl` on $(today()). $(length(SAMPLE)) dispatch intervals of " *
            "$(Dates.format(MONTH, "yyyy-mm")); units at `INITIALMW` on their mapped bus, DC links at their metered flow, " *
            "each region balanced on its metered net export.",
        "",
        "## Flows across region boundaries",
        "",
        md_table(scores)...,
        "",
        "## Modelled South Australia to New South Wales flow E (EnergyConnect, MW)",
        "",
        "AEMO publishes no EnergyConnect flow: stage 1 is not an interconnector in `INTERCONNECTOR`, and the metered " *
            "V-SA and VIC1-NSW1 flows carry it (the `incl. EnergyConnect` rows above). Each region balances on its metered " *
            "net export, so the model's V-SA and VIC1-NSW1 differ from the metered ones by +E and -E: their RMSE is the " *
            "RMS of E, and a model with EnergyConnect open scores perfectly. E is the free quantity of this layer, " *
            "and the layer cannot tell a right split from a wrong one. Stage 1 is rated 150 MW either way (AEMO), and " *
            "the controlled variant holds E at its setting.",
        "",
        md_table(ec_stats)...,
        "",
        "## Mean injection on AC islands, spread over each island's load buses (MW)",
        "",
        md_table(DataFrame(variant = collect(keys(imbalances)), mw = round.(collect(values(imbalances)); digits = 1)))...,
        "",
        "## Dispatched units on buses outside the mainland and Tasmanian AC networks (as built)",
        "",
        md_table(stranded_units(inputs, first(variants)))...,
        "",
        "## Units whose market region differs from their bus's region (metered at their connection point)",
        "",
        md_table(inputs.relabelled)...,
    ]
    save_analysis("layer2_intervals", results)
    save_analysis("layer2_scores", scores)
    save_analysis("layer2_ec_flow", ec_stats)
    save_analysis("layer2_islands", DataFrame(variant = collect(keys(imbalances)), mw = collect(values(imbalances))))
    write_report("layer2-flows.md", lines)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main()
