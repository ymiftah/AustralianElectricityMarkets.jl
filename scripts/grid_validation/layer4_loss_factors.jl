# Layer 4: marginal loss factors of the open-data grid against AEMO's published transmission loss factors.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer4_loss_factors.jl
#
# Layer 2's replay gives each branch's flow in every sampled interval. A branch loses r f² (per unit), so one
# more MW injected at bus i and taken at its region's reference node changes losses by Σ 2 r_l f_l PTDF_l,i,
# which one solve of the susceptance matrix gives for every bus at once. The model's loss factor of a unit is
# one less that change, averaged over the intervals weighted by the unit's output, and is compared with its
# DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR. AEMO's factors are a forecast over a financial year, so the test is
# their spread across the network, not their level in a single month; the slope of the fit of AEMO's loss
# sensitivities (1 - MLF) on the model's measures the scale of the grid's resistances.
include(joinpath(@__DIR__, "layer2_flows.jl"))

# Regional reference nodes: substation name and voltage.
const REFERENCE_NODES = Dict(
    "NSW1" => ("Sydney West Bulk Supply Substation", 330.0), "QLD1" => ("South Pine Substation", 275.0),
    "VIC1" => ("Thomastown Terminal Station", 66.0), "SA1" => ("Torrens Island B", 66.0), "TAS1" => ("George Town Substation", 220.0),
)
const BASE_MVA = 100.0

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

"Branch resistances (per unit) by label, scaled by `r_scale`."
function resistances(inputs, r_scale)
    r = Dict(zip(inputs.lines.line_id, inputs.lines.r_pu .* r_scale))
    merge!(r, Dict(zip(inputs.transformers.transformer_id, inputs.transformers.r_pu .* r_scale)))
    return r
end

"Each unit's output-weighted marginal loss factor over the sampled intervals, relative to its region's reference node."
function loss_factors(inputs, v::Variant; r_scale = 1.0)
    n = nrow(inputs.buses)
    br = branches(inputs, v)
    solvers, _ = factorise(n, br)
    r = resistances(inputs, r_scale)
    reference = reference_buses(inputs)
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    sink = zeros(n)
    for row in eachrow(inputs.participation)
        sink[idx[row.bus_id]] += row.weight
    end
    weighted = Dict{String, Float64}()
    weight = Dict{String, Float64}()
    for stamp in SAMPLE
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
        units = filter(:SETTLEMENTDATE => ==(stamp), inputs.dispatch)
        for row in eachrow(units)
            (haskey(inputs.bus_of, row.DUID) && row.mw > 1.0) || continue
            get(inputs.kind_of, row.DUID, "GENERATOR") == "GENERATOR" || continue
            i = idx[inputs.bus_of[row.DUID]]
            region = get(inputs.region_of_unit, row.DUID, inputs.buses.region[i])
            mlf = 1 - (s[i] - s[reference[region]])
            weighted[row.DUID] = get(weighted, row.DUID, 0.0) + row.mw * mlf
            weight[row.DUID] = get(weight, row.DUID, 0.0) + row.mw
        end
    end
    return DataFrame(DUID = collect(keys(weighted)), model_mlf = [weighted[d] / weight[d] for d in keys(weighted)], mwh = [weight[d] for d in keys(weighted)])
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
    published = published_loss_factors()
    as_built = Variant(; name = "as built")
    results = DataFrame()
    scores = DataFrame()
    for (name, r_scale) in (("as built", 1.0), ("resistances x0.5", 0.5), ("resistances x2", 2.0))
        df = innerjoin(loss_factors(inputs, as_built; r_scale), published; on = :DUID)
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
        "Generated by `scripts/grid_validation/layer4_loss_factors.jl` on $(today()). $(length(SAMPLE)) dispatch intervals of " *
            "$(Dates.format(MONTH, "yyyy-mm")) replayed as in layer 2; each generating unit's marginal loss factor relative to " *
            "its regional reference node, weighted by its output, against `DUDETAILSUMMARY.TRANSMISSIONLOSSFACTOR`.",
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
