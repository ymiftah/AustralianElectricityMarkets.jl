# Layer 4: marginal loss factors of the open-data grid against AEMO's published transmission loss factors.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer4_loss_factors.jl
#
# Layer 2's replay gives each branch's flow in every sampled interval. A branch loses r f² (per unit), so one
# more MW injected at bus i and taken at its region's reference node changes losses by Σ 2 r_l f_l PTDF_l,i,
# which one solve of the susceptance matrix gives for every bus at once. The model's loss factor of a unit is
# one less that change, averaged over the intervals weighted by the unit's output, and is compared with its
# DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR. AEMO's factors are a forecast over a financial year, so the intervals
# sample every cached month of the year the June factors apply to, and the test is their spread across the
# network; the slope of the fit of AEMO's loss
# sensitivities (1 - MLF) on the model's measures the scale of the grid's resistances. AEMO's factor covers the
# transmission network only (distribution losses have their own factor), so distribution branches are lossless:
# lines OSM tags with a distribution network operator, and untagged lines below their region's transmission voltage.
# A unit injects at its own bus, and its factor is read at its connection point's bus, where AEMO defines it.
# A unit at a TNI that also serves load carries the TNI's load factor, which AEMO weights by the TNI's load:
# such a unit's factor is averaged over every sampled interval with equal weight, not over its output.
include(joinpath(@__DIR__, "layer2_flows.jl"))

# Regional reference nodes: substation name and voltage.
const REFERENCE_NODES = Dict(
    "NSW1" => ("Sydney West Bulk Supply Substation", 330.0), "QLD1" => ("South Pine Substation", 275.0),
    "VIC1" => ("Thomastown Terminal Station", 66.0), "SA1" => ("Torrens Island B", 66.0), "TAS1" => ("George Town Substation", 220.0),
)
const BASE_MVA = 100.0
# Financial year of the factors in `MONTH`'s DUDETAILSUMMARY: every cached month of it is sampled.
const LOSS_FACTOR_MONTHS = filter(
    m -> isdir(joinpath(HIVE, "DISPATCHLOAD", "archive_month=" * Dates.format(m, "yyyy-mm-dd"))),
    [MONTH - Month(k) for k in 11:-1:0],
)
const LOSS_FACTOR_SAMPLE = [
    DateTime(year(m), month(m), d, h, 0) for m in LOSS_FACTOR_MONTHS for d in 2:4:daysinmonth(m) for h in (3, 9, 13, 19)
]

"Dispatch targets and metered interconnector flows of the `LOSS_FACTOR_SAMPLE` intervals."
function year_dispatch()
    mms = DuckDB.DB()
    stamps = join(["TIMESTAMP '" * Dates.format(t, "yyyy-mm-dd HH:MM:SS") * "'" for t in LOSS_FACTOR_SAMPLE], ", ")
    files(table) = "[" * join(["'$HIVE/$table/archive_month=$(Dates.format(m, "yyyy-mm-dd"))/*.parquet'" for m in LOSS_FACTOR_MONTHS], ", ") * "]"
    dispatch = DataFrame(
        DuckDB.execute(
            mms, """
            SELECT SETTLEMENTDATE, DUID, CAST(INITIALMW AS DOUBLE) mw FROM read_parquet($(files("DISPATCHLOAD")), union_by_name = true)
            WHERE CAST(INTERVENTION AS INT) = 0 AND SETTLEMENTDATE IN ($stamps) AND INITIALMW IS NOT NULL"""
        )
    )
    flows = DataFrame(
        DuckDB.execute(
            mms, """
            SELECT SETTLEMENTDATE, INTERCONNECTORID, CAST(METEREDMWFLOW AS DOUBLE) metered, CAST(MWFLOW AS DOUBLE) target
            FROM read_parquet($(files("DISPATCHINTERCONNECTORRES")), union_by_name = true)
            WHERE CAST(INTERVENTION AS INT) = 0 AND SETTLEMENTDATE IN ($stamps)"""
        )
    )
    return dispatch, flows
end
# Lowest transmission voltage of each region (Victoria's 66 kV belongs to its distribution networks).
const TRANSMISSION_KV = Dict("NSW1" => 132.0, "QLD1" => 110.0, "VIC1" => 220.0, "SA1" => 132.0, "TAS1" => 110.0)
const TNSP_OPERATORS = r"transgrid|powerlink|electranet|ausnet transmission|tasnetworks|basslink|directlink|murraylink"
const DNSP_OPERATORS = r"ausgrid|essential|endeavour|ergon|energex|sa power|sapn|etsa|powercor|citipower|jemena|united energy|evoenergy|actewagl"

"OpenStreetMap operator (lower case, empty when untagged) of each grid line's first way."
function line_operators()
    df = grid_query("SELECT l.line_id, o.operator FROM NETWORK_LINE l LEFT JOIN OSM_LINE o ON o.osm_id = l.osm_ids[1]")
    return Dict(String(r.line_id) => lowercase(coalesce(r.operator, "")) for r in eachrow(df))
end

"Whether a line belongs to a distribution network: by its operator tag, else by its region's transmission voltage."
function distribution_line(operator, voltage_kv, region)
    occursin(TNSP_OPERATORS, operator) && return false
    occursin(DNSP_OPERATORS, operator) && return true
    return voltage_kv < get(TRANSMISSION_KV, region, 0.0)
end

"Index of each region's reference node bus."
function reference_buses(inputs)
    subs = read_grid_substations(aem_connect(CONFIG))
    name_of = Dict(zip(subs.substation_id, coalesce.(subs.name, "")))
    buses = inputs.buses
    return Dict(
        region => only(i for i in 1:nrow(buses) if name_of[buses.substation_id[i]] == name && buses.voltage_kv[i] == kv)
            for (region, (name, kv)) in REFERENCE_NODES
    )
end

"Branch resistances (per unit) by label, scaled by `r_scale`; distribution branches are lossless when `transmission_only`."
function resistances(inputs, r_scale; transmission_only = true)
    r = Dict(zip(inputs.lines.line_id, inputs.lines.r_pu .* r_scale))
    merge!(r, Dict(zip(inputs.transformers.transformer_id, inputs.transformers.r_pu .* r_scale)))
    transmission_only || return r
    region = Dict(zip(inputs.buses.bus_id, inputs.buses.region))
    kv = Dict(zip(inputs.buses.bus_id, inputs.buses.voltage_kv))
    operator = line_operators()
    for l in eachrow(inputs.lines)
        distribution_line(get(operator, l.line_id, ""), l.voltage_kv, region[l.from_bus]) && (r[l.line_id] = 0.0)
    end
    for t in eachrow(inputs.transformers)
        max(kv[t.from_bus], kv[t.to_bus]) < get(TRANSMISSION_KV, region[t.from_bus], 0.0) && (r[t.transformer_id] = 0.0)
    end
    return r
end

"DUIDs whose connection point's TNI is also listed as a load connection point."
function load_tni_units(path = AEM.DEFAULT_CONNECTION_POINTS)
    rows = DataFrame(
        DuckDB.execute(
            DuckDB.DB(), """SELECT DISTINCT g.duid FROM read_csv(?, all_varchar = true) g
            JOIN read_csv(?, all_varchar = true) l ON l.tni = g.tni AND l.kind = 'load'
            WHERE g.kind <> 'load' AND g.duid IS NOT NULL""", [path, path],
        ),
    )
    return Set{String}(rows.duid)
end

"Each unit's output-weighted marginal loss factor over the sampled intervals, relative to its region's reference node;
units in `load_tni` are weighted equally over every interval, as their TNI's load factor is."
function loss_factors(inputs, v::Variant; r_scale = 1.0, transmission_only = true, stamps = LOSS_FACTOR_SAMPLE, at_connection = true, load_tni = load_tni_units())
    n = nrow(inputs.buses)
    br = branches(inputs, v)
    solvers, _ = factorise(n, br)
    r = resistances(inputs, r_scale; transmission_only)
    reference = reference_buses(inputs)
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    sink = zeros(n)
    for row in eachrow(inputs.participation)
        sink[idx[row.bus_id]] += row.weight
    end
    weighted = Dict{String, Float64}()
    weight = Dict{String, Float64}()
    output = Dict{String, Float64}()
    by_stamp = groupby(inputs.dispatch, :SETTLEMENTDATE)
    for stamp in stamps
        haskey(by_stamp, (stamp,)) || continue
        p, metered, _ = injections(inputs, stamp)
        isempty(metered) && continue
        θ = angles(n, solvers, p, sink)
        # dL/dθ: each branch adds 2 r f / x to its ends, with f the per-unit flow.
        g = zeros(n)
        for b in br
            f = (θ[b.f] - θ[b.t]) / b.x / BASE_MVA
            c = 2 * get(r, b.label, 0.0) * f / b.x
            g[b.f] += c
            g[b.t] -= c
        end
        s = zeros(n)
        for (members, F) in solvers
            s[members[2:end]] = F \ g[members[2:end]]
        end
        for row in eachrow(by_stamp[(stamp,)])
            (haskey(inputs.bus_of, row.DUID) && row.mw > 1.0) || continue
            get(inputs.kind_of, row.DUID, "GENERATOR") == "GENERATOR" || continue
            i = idx[(at_connection ? inputs.connection_of : inputs.bus_of)[row.DUID]]
            region = get(inputs.region_of_unit, row.DUID, inputs.buses.region[i])
            output[row.DUID] = get(output, row.DUID, 0.0) + row.mw
            row.DUID in load_tni && continue
            mlf = 1 - (s[i] - s[reference[region]])
            weighted[row.DUID] = get(weighted, row.DUID, 0.0) + row.mw * mlf
            weight[row.DUID] = get(weight, row.DUID, 0.0) + row.mw
        end
        for duid in load_tni
            haskey(inputs.bus_of, duid) || continue
            i = idx[(at_connection ? inputs.connection_of : inputs.bus_of)[duid]]
            region = get(inputs.region_of_unit, duid, inputs.buses.region[i])
            weighted[duid] = get(weighted, duid, 0.0) + 1 - (s[i] - s[reference[region]])
            weight[duid] = get(weight, duid, 0.0) + 1.0
        end
    end
    keep = [d for d in keys(weighted) if get(output, d, 0.0) > 0]
    return DataFrame(DUID = keep, model_mlf = [weighted[d] / weight[d] for d in keep], mwh = [output[d] for d in keep])
end

"AEMO's transmission loss factor and region of each unit in the sampled month."
function published_loss_factors()
    month = Dates.format(MONTH, "yyyy-mm-dd")
    return DataFrame(
        DuckDB.execute(
            DuckDB.DB(), """
            SELECT DUID, arg_max(CAST(TRANSMISSIONLOSSFACTOR AS DOUBLE), START_DATE) aemo_mlf, arg_max(REGIONID, START_DATE) region
            FROM read_parquet('$HIVE/DUDETAILSUMMARY/archive_month=$month/*.parquet')
            WHERE TRANSMISSIONLOSSFACTOR IS NOT NULL GROUP BY DUID"""
        )
    )
end

"Fit of AEMO's loss sensitivities on the model's by region: slope through the origin, correlation and RMSE."
function fit(df)
    rows = NamedTuple[]
    for (key, g) in pairs(groupby(df, :region; sort = true))
        a, m = 1 .- g.aemo_mlf, 1 .- g.model_mlf
        push!(
            rows, (;
                region = key.region, units = nrow(g), slope = round(sum(a .* m) / sum(m .^ 2); digits = 2),
                correlation = round(cor(a, m); digits = 3), rmse = round(sqrt(mean((g.aemo_mlf .- g.model_mlf) .^ 2)); digits = 4),
                aemo_sd = round(std(g.aemo_mlf); digits = 4), model_sd = round(std(g.model_mlf); digits = 4),
            ),
        )
    end
    return DataFrame(rows)
end

function main_loss_factors()
    inputs = load_inputs()
    dispatch, flows = year_dispatch()
    inputs = merge(inputs, (; dispatch, flows))
    published = published_loss_factors()
    as_built = Variant(; name = "as built")
    results = DataFrame()
    scores = DataFrame()
    runs = (
        ("as built", 1.0, true, true), ("resistances x0.5", 0.5, true, true), ("resistances x2", 2.0, true, true),
        ("distribution losses included", 1.0, false, true), ("at the unit's own bus", 1.0, true, false),
    )
    for (name, r_scale, transmission_only, at_connection) in runs
        df = innerjoin(loss_factors(inputs, as_built; r_scale, transmission_only, at_connection), published; on = :DUID)
        df.variant .= name
        append!(results, df)
        s = fit(df)
        s.variant .= name
        append!(scores, s)
    end
    select!(scores, :variant, Not(:variant))
    show(stdout, scores; allrows = true)
    println()
    base = filter(:variant => ==("as built"), results)
    base.error = base.model_mlf .- base.aemo_mlf
    worst = first(sort(base, :error; by = abs, rev = true), 25)
    worst.bus_name = [inputs.buses.bus_name[findfirst(==(inputs.bus_of[d]), inputs.buses.bus_id)] for d in worst.DUID]
    lines = String[
        "# Layer 4: marginal loss factors against AEMO's transmission loss factors",
        "",
        "Generated by `scripts/grid_validation/layer4_loss_factors.jl` on $(today()). $(length(unique(dispatch.SETTLEMENTDATE))) dispatch " *
            "intervals of $(join(Dates.format.(LOSS_FACTOR_MONTHS, "yyyy-mm"), ", ")) replayed as in layer 2; each generating unit's marginal loss factor relative to " *
            "its regional reference node, weighted by its output (equally over every interval for a unit at a TNI that also serves load, whose factor is the TNI's load factor), against `DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR`. Distribution " *
            "branches are lossless (operator tag, else below the region's transmission voltage), and factors are read at the " *
            "unit's connection point bus, except in the variants named for them.",
        "",
        "## Fit by region",
        "",
        "Slope: AEMO's loss sensitivity (1 - MLF) over the model's, through the origin; 1 means the grid's resistances have the right scale.",
        "",
        md_table(scores)...,
        "",
        "## Largest differences (as built)",
        "",
        md_table(select(worst, :DUID, :region, :bus_name, :aemo_mlf, :model_mlf, :error); digits = 4)...,
    ]
    save_analysis("layer4_units", results)
    save_analysis("layer4_scores", scores)
    write_report("layer4-loss-factors.md", lines)
    return
end

main_loss_factors()
