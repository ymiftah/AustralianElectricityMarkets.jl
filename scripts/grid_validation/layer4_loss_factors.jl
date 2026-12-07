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

# Resistance classes of the grid build: overhead lines by the nominal voltage of their parameter-table row, cables, transformers.
const LINE_CLASS_KV = [500.0, 330.0, 275.0, 220.0, 132.0, 110.0, 66.0]
const RESISTANCE_CLASSES = vcat(string.(Int.(LINE_CLASS_KV)), ["cable", "transformer"])

"Resistance class of a line: its parameter-table voltage (the higher on a tie), or `cable`."
resistance_class(kv, is_cable) = is_cable ? "cable" : string(Int(LINE_CLASS_KV[argmin(abs.(LINE_CLASS_KV .- kv))]))

"Resistance class of every line and transformer label."
function branch_classes(inputs)
    c = Dict(String(l.line_id) => resistance_class(l.voltage_kv, l.is_cable) for l in eachrow(inputs.lines))
    for t in eachrow(inputs.transformers)
        c[String(t.transformer_id)] = "transformer"
    end
    return c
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
function load_tni_units()
    path = AEM.DEFAULT_CONNECTION_POINTS
    rows = DataFrame(
        DuckDB.execute(
            DuckDB.DB(), """SELECT DISTINCT g.duid FROM read_csv(?, all_varchar = true) g
            JOIN read_csv(?, all_varchar = true) l ON l.tni = g.tni AND l.kind = 'load'
            WHERE g.kind <> 'load' AND g.duid IS NOT NULL""", [path, path],
        ),
    )
    return Set{String}(rows.duid)
end

"""Each unit's output-weighted marginal loss deficit relative to its region's reference node, by resistance class: column
`d_<class>` is the loss sensitivity the class's branches contribute at unit resistance factors, so a model with class
factors `k` has loss factor `1 - Σ k_c d_c`. Units in `load_tni` are weighted equally over every interval, as their TNI's load factor is."""
function loss_deficits(inputs, v::Variant; r_scale = 1.0, transmission_only = true, stamps = LOSS_FACTOR_SAMPLE, at_connection = true)
    load_tni = load_tni_units()
    n = nrow(inputs.buses)
    br = branches(inputs, v)
    solvers, _ = factorise(n, br)
    r = resistances(inputs, r_scale; transmission_only)
    class_of = branch_classes(inputs)
    column = Dict(c => k for (k, c) in enumerate(RESISTANCE_CLASSES))
    nc = length(RESISTANCE_CLASSES)
    reference = reference_buses(inputs)
    idx = Dict(b => i for (i, b) in enumerate(inputs.buses.bus_id))
    sink = zeros(n)
    for row in eachrow(inputs.participation)
        sink[idx[row.bus_id]] += row.weight
    end
    weighted = Dict{String, Vector{Float64}}()
    weight = Dict{String, Float64}()
    output = Dict{String, Float64}()
    by_stamp = groupby(inputs.dispatch, :SETTLEMENTDATE)
    for stamp in stamps
        haskey(by_stamp, (stamp,)) || continue
        p, metered, _ = injections(inputs, stamp)
        isempty(metered) && continue
        θ = angles(n, solvers, p, sink)
        # dL/dθ by class: each branch adds 2 r f / x to its ends, with f the per-unit flow.
        g = zeros(n, nc)
        for b in br
            f = (θ[b.f] - θ[b.t]) / b.x / BASE_MVA
            c = 2 * get(r, b.label, 0.0) * f / b.x
            k = column[class_of[b.label]]
            g[b.f, k] += c
            g[b.t, k] -= c
        end
        s = zeros(n, nc)
        for (members, F) in solvers
            s[members[2:end], :] = F \ g[members[2:end], :]
        end
        deficit(i, region) = s[i, :] .- s[reference[region], :]
        for row in eachrow(by_stamp[(stamp,)])
            (haskey(inputs.bus_of, row.DUID) && row.mw > 1.0) || continue
            get(inputs.kind_of, row.DUID, "GENERATOR") == "GENERATOR" || continue
            i = idx[(at_connection ? inputs.connection_of : inputs.bus_of)[row.DUID]]
            region = get(inputs.region_of_unit, row.DUID, inputs.buses.region[i])
            output[row.DUID] = get(output, row.DUID, 0.0) + row.mw
            row.DUID in load_tni && continue
            w = get!(weighted, row.DUID, zeros(nc))
            w .+= row.mw .* deficit(i, region)
            weight[row.DUID] = get(weight, row.DUID, 0.0) + row.mw
        end
        for duid in load_tni
            haskey(inputs.bus_of, duid) || continue
            i = idx[(at_connection ? inputs.connection_of : inputs.bus_of)[duid]]
            region = get(inputs.region_of_unit, duid, inputs.buses.region[i])
            w = get!(weighted, duid, zeros(nc))
            w .+= deficit(i, region)
            weight[duid] = get(weight, duid, 0.0) + 1.0
        end
    end
    keep = sort!([d for d in keys(weighted) if get(output, d, 0.0) > 0])
    df = DataFrame(DUID = keep, mwh = [output[d] for d in keep])
    for (k, c) in enumerate(RESISTANCE_CLASSES)
        df[!, "d_" * c] = [weighted[d][k] / weight[d] for d in keep]
    end
    return df
end

"Model loss factor `1 - Σ k_c d_c` of a `loss_deficits` frame under class factors `scale` (default 1)."
function model_loss_factor(df, scale = Dict{String, Float64}())
    return 1 .- sum(get(scale, c, 1.0) .* df[!, "d_" * c] for c in RESISTANCE_CLASSES)
end

"Each unit's output-weighted marginal loss factor over the sampled intervals, relative to its region's reference node (see `loss_deficits`)."
function loss_factors(inputs, v::Variant; kwargs...)
    df = loss_deficits(inputs, v; kwargs...)
    return DataFrame(DUID = df.DUID, model_mlf = model_loss_factor(df), mwh = df.mwh)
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

# ── Calibration of the resistance scale ──────────────────────────────────────────────────────
# The grid build multiplies each class's textbook resistance by a factor (`RESISTANCE_SCALE`). The fit below
# recovers the factors from the model's loss deficits at unit factors and AEMO's loss sensitivities.
const SCALE_BOUNDS = (0.5, 1.2)
# Classes fitted; the others stay at 1: 500 kV, 66 kV, cable and transformers (under 2% of the marginal losses) cannot be identified, and 220 kV is fixed at the textbook value because Victoria and Tasmania disagree on it.
const CALIBRATED_CLASSES = ["330", "275", "132", "110"]
# Months whose intervals train the fit (odd calendar months); the rest are the holdout.
TRAIN_MONTH(m) = isodd(m)

"Resistance scale the cache was built with (`GRID_METADATA.resistance_scale`); empty (all 1) when absent."
function cache_resistance_scale()
    meta = grid_query("SELECT key, value FROM GRID_METADATA WHERE key = 'resistance_scale'")
    scale = Dict{String, Float64}()
    isempty(meta) && return scale
    for kv in split(only(meta.value), ",")
        k, v = split(kv, "=")
        scale[String(k)] = parse(Float64, v)
    end
    return scale
end

"The `loss_deficits` frame `df` at unit factors: each class's column divided by the factor the cache was built with."
function unscaled_deficits(df, built)
    out = copy(df)
    for c in RESISTANCE_CLASSES
        out[!, "d_" * c] = df[!, "d_" * c] ./ get(built, c, 1.0)
    end
    return out
end

"""
    fit_resistance_scale(df; classes = CALIBRATED_CLASSES, bounds = SCALE_BOUNDS) -> Dict{String, Float64}

Factors of `classes` minimising the squared difference between AEMO's loss sensitivity `1 - aemo_mlf` and the model's
`Σ k_c d_c` over the units of `df` (a joined, unscaled `loss_deficits` frame), within `bounds`; the other classes are 1.
Cyclic coordinate descent on the box-constrained least squares.
"""
function fit_resistance_scale(df; classes = CALIBRATED_CLASSES, bounds = SCALE_BOUNDS)
    scale = Dict(c => 1.0 for c in RESISTANCE_CLASSES)
    y = 1 .- df.aemo_mlf
    for c in RESISTANCE_CLASSES
        c in classes || (y = y .- df[!, "d_" * c])
    end
    X = Matrix(df[:, "d_" .* classes])
    H = X' * X
    b = X' * y
    k = ones(length(classes))
    for _ in 1:100_000
        previous = copy(k)
        for j in eachindex(k)
            k[j] = clamp((b[j] - H[j, :]' * k + H[j, j] * k[j]) / H[j, j], bounds...)
        end
        maximum(abs.(k .- previous)) < 1.0e-12 && break
    end
    for (c, v) in zip(classes, k)
        scale[c] = v
    end
    return scale
end

"Per-region fit of AEMO's loss factors against the model's with class factors `scale` applied to the unscaled frame `df`."
function scored(df, scale)
    out = copy(df)
    out.model_mlf = model_loss_factor(df, scale)
    return fit(out)
end

"Calibration on the training months, scored on the holdout months: factors table, and fit per region before and after."
function calibrate(inputs, v::Variant, published, built)
    train = filter(t -> TRAIN_MONTH(month(t)), LOSS_FACTOR_SAMPLE)
    test = filter(t -> !TRAIN_MONTH(month(t)), LOSS_FACTOR_SAMPLE)
    frame(stamps) = innerjoin(unscaled_deficits(loss_deficits(inputs, v; stamps), built), published; on = :DUID)
    d_train, d_test = frame(train), frame(test)
    fitted = fit_resistance_scale(d_train)
    rows = DataFrame()
    for (set, df, stamps) in (("train", d_train, train), ("test", d_test, test))
        for (name, scale) in (("textbook (all 1)", Dict{String, Float64}()), ("fitted", fitted))
            s = scored(df, scale)
            s.set .= set
            s.resistances .= name
            s.intervals .= length(stamps)
            append!(rows, s)
        end
    end
    select!(rows, :set, :resistances, :intervals, Not([:set, :resistances, :intervals]))
    total = sum(sum(abs, d_train[!, "d_" * c]) for c in RESISTANCE_CLASSES)
    factors = DataFrame(
        class = RESISTANCE_CLASSES,
        loss_share = [round(sum(abs, d_train[!, "d_" * c]) / total; digits = 3) for c in RESISTANCE_CLASSES],
        fitted = [round(fitted[c]; digits = 3) for c in RESISTANCE_CLASSES],
        build = [get(built, c, 1.0) for c in RESISTANCE_CLASSES],
        status = [
            c == "220" ? "fixed at 1, regions disagree" : !(c in CALIBRATED_CLASSES) ? "not identifiable, fixed at 1" :
                fitted[c] <= SCALE_BOUNDS[1] + 1.0e-6 ? "at lower bound" : fitted[c] >= SCALE_BOUNDS[2] - 1.0e-6 ? "at upper bound" : "interior"
                for c in RESISTANCE_CLASSES
        ],
    )
    return factors, rows, (; train = length(train), test = length(test), units_train = nrow(d_train), units_test = nrow(d_test))
end

"Share of each region's marginal loss deficit carried by each resistance class, from the units' mean deficits."
function class_shares(df)
    rows = NamedTuple[]
    for g in groupby(df, :region; sort = true)
        total = sum(sum(g[!, "d_" * c]) for c in RESISTANCE_CLASSES)
        push!(rows, (; region = g.region[1], (Symbol(c) => round(sum(g[!, "d_" * c]) / total; digits = 3) for c in RESISTANCE_CLASSES)...))
    end
    return DataFrame(rows)
end

"Physical alternative: 45 C conductor temperature, 0.90 of the 75 C resistance, on every overhead and cable class; transformers 1."
const TEMPERATURE_SCALE = Dict(c => (c == "transformer" ? 1.0 : 0.9) for c in RESISTANCE_CLASSES)

"""Leave-one-region-out check of the pooled fit on the unscaled frame `df` of all intervals: per region, its fit with
textbook resistances, with the factors fitted on every unit, with factors fitted on the other regions' units only,
and with `TEMPERATURE_SCALE`; and the factors of each leave-one-out fit."""
function leave_one_region_out(df)
    pooled = fit_resistance_scale(df)
    rows = DataFrame()
    factors = DataFrame(:left_out => String[], (Symbol(c) => Float64[] for c in CALIBRATED_CLASSES)...)
    for region in sort(unique(df.region))
        held = df[df.region .== region, :]
        f = fit_resistance_scale(df[df.region .!= region, :])
        push!(factors, (region, (round(f[c]; digits = 2) for c in CALIBRATED_CLASSES)...))
        for (name, scale) in (("textbook", Dict{String, Float64}()), ("pooled fit", pooled), ("fit without region", f), ("45 C", TEMPERATURE_SCALE))
            s = scored(held, scale)
            s.resistances .= name
            append!(rows, s)
        end
    end
    select!(rows, :region, :resistances, :units, :slope, :correlation, :rmse)
    return rows, factors, pooled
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
    built = cache_resistance_scale()
    shares = class_shares(innerjoin(loss_deficits(inputs, as_built), published; on = :DUID))
    factors, calibration, split = calibrate(inputs, as_built, published, built)
    show(stdout, factors; allrows = true)
    println()
    show(stdout, calibration; allrows = true)
    println()
    d_all = innerjoin(unscaled_deficits(loss_deficits(inputs, as_built), built), published; on = :DUID)
    loro, loro_factors, pooled_all = leave_one_region_out(d_all)
    show(stdout, loro; allrows = true)
    println()
    show(stdout, loro_factors; allrows = true)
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
        "## Marginal losses by resistance class",
        "",
        "Share of each region's summed loss sensitivity (over its units) carried by the branches of each class, on the cache as built.",
        "",
        md_table(shares; digits = 3)...,
        "",
        "## Resistance scale: calibration and holdout",
        "",
        "The grid build multiplies the textbook resistance of each class by a factor (`RESISTANCE_SCALE` of `AustralianElectricityMarketsData`, " *
            "stored in `GRID_METADATA`; this cache: " * join(["$c=$(get(built, c, 1.0))" for c in RESISTANCE_CLASSES], ", ") * "). " *
            "The model's loss sensitivity is linear in the resistances, so the deficits of each class are computed once at unit factors " *
            "(this cache's divided by its build factors) and one factor per class is fitted by least squares to AEMO's loss sensitivities " *
            "`1 - MLF` of all units pooled over the regions (no per-region factor), within [$(SCALE_BOUNDS[1]), $(SCALE_BOUNDS[2])]. " *
            "Training uses the $(split.train) intervals of the odd calendar months ($(split.units_train) units) and the holdout the $(split.test) intervals " *
            "of the even months ($(split.units_test) units); AEMO's factors are a forecast for the whole year, so the units are the same in both sets " *
            "and the split is over dispatch, not over units. Classes under 2 percent of the loss sensitivity cannot be identified and stay at 1.",
        "",
        md_table(factors; digits = 3)...,
        "",
        "Fit by region on the training and holdout months, with the textbook resistances and with the fitted factors:",
        "",
        md_table(calibration; digits = 3)...,
        "",
        "## Leave-one-region-out",
        "",
        "The month split shares its units and AEMO targets between training and holdout, so the fit is also checked across regions: " *
            "each region is scored with factors fitted on the other four regions' units (all intervals, same bounds and classes), " *
            "beside the textbook resistances, the factors fitted on every unit (" * join(["$c=$(round(pooled_all[c]; digits = 2))" for c in CALIBRATED_CLASSES], ", ") *
            "), and a uniform 0.90 (45 C conductor) on every overhead and cable class with transformers at 1.",
        "",
        md_table(loro; digits = 3)...,
        "",
        "Factors fitted without each region:",
        "",
        md_table(loro_factors; digits = 2)...,
        "",
        "## Largest differences (as built)",
        "",
        md_table(select(worst, :DUID, :region, :bus_name, :aemo_mlf, :model_mlf, :error); digits = 4)...,
    ]
    save_analysis("layer4_units", results)
    save_analysis("layer4_scores", scores)
    save_analysis("layer4_calibration", calibration)
    save_analysis("layer4_scale", factors)
    save_analysis("layer4_loro", loro)
    write_report("layer4-loss-factors.md", lines)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main_loss_factors()
