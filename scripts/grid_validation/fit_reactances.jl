# Fit of corridor reactance multipliers to the NEMDE thermal constraint unit factors, with a holdout.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/fit_reactances.jl
#
# Branch reactances are scaled by one multiplier per group (lines of 220 kV and above by region and voltage, lines below
# 220 kV by region, transformers by region). A coordinate search lowers the mean of 1 - R² of the unit factors over the
# constraints of the training families; the holdout families (a stable hash of the constraint family) check the fit.
include(joinpath(@__DIR__, "layer5_unit_locations.jl"))

const GROUP_MIN = 5
const TRIALS = [0.5, 0.7, 0.85, 1.15, 1.4, 2.0]
const MULT_RANGE = (0.33, 3.0)
const MIN_GAIN = 1.0e-4
const SLOW_S = 90.0
const MAX_PASSES = 2

is_holdout(g) = hash(constraint_family(g)) % 5 == 0

"Groups of branches sharing a multiplier: (name, kind, region, kv, member indices into the lines or transformers table)."
function corridor_groups(inputs)
    region_of = Dict(zip(inputs.buses.bus_id, inputs.buses.region))
    members = Dict{Tuple{Symbol, String, Float64}, Vector{Int}}()
    for (i, l) in enumerate(eachrow(inputs.lines))
        kv = l.voltage_kv >= 220 ? Float64(l.voltage_kv) : 0.0
        push!(get!(members, (:line, String(region_of[l.from_bus]), kv), Int[]), i)
    end
    for (i, t) in enumerate(eachrow(inputs.transformers))
        push!(get!(members, (:transformer, String(region_of[t.from_bus]), 0.0), Int[]), i)
    end
    groups = NamedTuple[]
    for ((kind, region, kv), idx) in members
        length(idx) < GROUP_MIN && continue
        name = kind === :transformer ? "transformers $region" : kv > 0 ? "lines $region $(round(Int, kv)) kV" : "lines $region < 220 kV"
        push!(groups, (; name, kind, region, kv, idx))
    end
    return sort!(groups; by = g -> g.name)
end

"`inputs` with each group's reactances scaled by its multiplier."
function scaled_inputs(inputs, base_line_x, base_tr_x, groups, mult)
    lx, tx = copy(base_line_x), copy(base_tr_x)
    for (g, m) in zip(groups, mult)
        v = g.kind === :transformer ? tx : lx
        v[g.idx] .*= m
    end
    lines, transformers = copy(inputs.lines), copy(inputs.transformers)
    lines.x_pu = lx
    transformers.x_pu = tx
    return merge(inputs, (; lines, transformers))
end

"R² per constraint id from an `evaluate` diagnostics table; absent or non-finite counts as 0."
function r2_of(diag, ids)
    d = Dict(r.genconid => (r.status == "resolved" && isfinite(r.r2) ? r.r2 : 0.0) for r in eachrow(diag))
    return [get(d, g, 0.0) for g in ids]
end

function evaluate_r2(inputs, wide, factors, v, ids)
    sub = filter(:genconid => in(Set(ids)), wide)
    diag, _ = evaluate(inputs, sub, factors, v)
    return r2_of(diag, ids)
end

objective(r2) = mean(1 .- r2)

function class_run(inputs, wide, factors, v, placement)
    sens = Dict{String, Any}()
    diag, _ = evaluate(inputs, wide, factors, v; sensitivities = sens)
    ok = Set(r.genconid for r in eachrow(diag) if r.status == "resolved" && r.r2 >= R2_KEEP && r.n >= N_PLACED_MIN)
    sens = Dict(g => s for (g, s) in sens if g in ok)
    return locate_units(inputs, placement, factors, sens), length(sens)
end

function main()
    t_start = time()
    mms = DuckDB.DB()
    months = sample_months()
    wide = binding_constraints(mms; limit = N_SAMPLE, dispatched = true, months, outages = true)
    factors = constraint_factors(mms, wide.genconid)
    inputs = load_inputs()
    v = pec_variants(inputs)[2]
    db = aem_connect(CONFIG)
    placement = AEM.unit_bus_map(db, inputs.units)
    base_line_x, base_tr_x = Float64.(inputs.lines.x_pu), Float64.(inputs.transformers.x_pu)

    groups = corridor_groups(inputs)
    println("groups"); flush(stdout)
    group_table = DataFrame(group = [g.name for g in groups], members = [length(g.idx) for g in groups])
    show(stdout, group_table; allrows = true); println()

    t0 = time()
    diag0, _ = evaluate(inputs, wide, factors, v)
    t_full = time() - t0
    resolved = [r.genconid for r in eachrow(diag0) if r.status == "resolved" && isfinite(r.r2)]
    train_ids = [g for g in resolved if !is_holdout(g)]
    hold_ids = [g for g in resolved if is_holdout(g)]
    r2_train0 = r2_of(diag0, train_ids)
    r2_hold0 = r2_of(diag0, hold_ids)
    println("resolved ", length(resolved), " train ", length(train_ids), " holdout ", length(hold_ids), " full eval ", round(t_full; digits = 1), " s")
    println("baseline objective train ", objective(r2_train0), " holdout ", objective(r2_hold0)); flush(stdout)

    t0 = time()
    evaluate_r2(inputs, wide, factors, v, train_ids)
    t_train = time() - t0
    println("train-set eval ", round(t_train; digits = 1), " s"); flush(stdout)
    passes = MAX_PASSES
    active = collect(eachindex(groups))
    reduced = t_train > SLOW_S
    if reduced
        passes = 1
        active = [i for i in active if groups[i].kind === :transformer || groups[i].kv >= 220]
        println("evaluation slower than $(SLOW_S) s: one pass, groups of 220 kV and above and transformers only")
    end

    mult = ones(length(groups))
    best = objective(r2_train0)
    history = NamedTuple[]
    n_eval = 0
    for pass in 1:passes
        changed = false
        for gi in active
            cand = nothing
            for t in TRIALS
                m = clamp(mult[gi] * t, MULT_RANGE...)
                m == mult[gi] && continue
                trial = copy(mult)
                trial[gi] = m
                x = scaled_inputs(inputs, base_line_x, base_tr_x, groups, trial)
                o = objective(evaluate_r2(x, wide, factors, v, train_ids))
                n_eval += 1
                (isnothing(cand) || o < cand[1]) && (cand = (o, m))
            end
            if !isnothing(cand) && cand[1] < best - MIN_GAIN
                println("pass $pass ", groups[gi].name, ": ", round(mult[gi]; digits = 3), " -> ", round(cand[2]; digits = 3), ", train objective ", round(best; digits = 4), " -> ", round(cand[1]; digits = 4))
                mult[gi] = cand[2]
                best = cand[1]
                changed = true
            end
            push!(history, (; pass, group = groups[gi].name, multiplier = mult[gi], objective = best))
            println("  ", round((time() - t_start) / 60; digits = 1), " min, evaluations ", n_eval); flush(stdout)
        end
        changed || break
    end

    fitted = scaled_inputs(inputs, base_line_x, base_tr_x, groups, mult)
    diag1, _ = evaluate(fitted, wide, factors, v)
    r2_train1 = r2_of(diag1, train_ids)
    r2_hold1 = r2_of(diag1, hold_ids)
    stats(r2) = (; n = length(r2), objective = objective(r2), mean_r2 = mean(r2), n_r2_ge_0_8 = count(>=(R2_KEEP), r2))
    split_table = DataFrame(
        [
            (; split = "train", network = "baseline", stats(r2_train0)...), (; split = "train", network = "fitted", stats(r2_train1)...),
            (; split = "holdout", network = "baseline", stats(r2_hold0)...), (; split = "holdout", network = "fitted", stats(r2_hold1)...),
        ]
    )
    show(stdout, split_table; allrows = true); println()
    mult_table = DataFrame(group = [g.name for g in groups], members = [length(g.idx) for g in groups], multiplier = mult)
    changed_table = filter(:multiplier => !=(1.0), mult_table)
    show(stdout, changed_table; allrows = true); println()
    save_analysis("reactance_fit", mult_table)

    println("layer 5 classification"); flush(stdout)
    res0, kept0 = class_run(inputs, wide, factors, v, placement)
    res1, kept1 = class_run(fitted, wide, factors, v, placement)
    count_classes(res) = combine(groupby(res, :class), nrow => :connection_points, :mw => (x -> round(Int, sum(x))) => :mw)
    classes = ["consistent", "misplaced", "ambiguous", "unplaced"]
    cls0, cls1 = count_classes(res0), count_classes(res1)
    n_of(t, c) = (i = findfirst(==(c), t.class); isnothing(i) ? 0 : t.connection_points[i])
    mw_of(t, c) = (i = findfirst(==(c), t.class); isnothing(i) ? 0 : t.mw[i])
    class_table = DataFrame(
        class = classes, baseline_cps = [n_of(cls0, c) for c in classes], fitted_cps = [n_of(cls1, c) for c in classes],
        baseline_mw = [mw_of(cls0, c) for c in classes], fitted_mw = [mw_of(cls1, c) for c in classes],
    )
    push!(class_table, (; class = "kept constraints", baseline_cps = kept0, fitted_cps = kept1, baseline_mw = 0, fitted_mw = 0))
    show(stdout, class_table; allrows = true); println()
    a = select(res0, :cpid, :station, :mw, :class => :class_base, :rel0 => :rel0_base, :best_bus => :best_base)
    b = select(res1, :cpid, :class => :class_fit, :rel0 => :rel0_fit, :best_bus => :best_fit)
    cmp = outerjoin(a, b; on = :cpid)
    cmp = filter(r -> coalesce(r.class_base, "") != "consistent" || coalesce(r.class_fit, "") != "consistent", cmp)
    cmp.changed = [coalesce(r.class_base, "none") != coalesce(r.class_fit, "none") || coalesce(r.best_base, "") != coalesce(r.best_fit, "") for r in eachrow(cmp)]
    sort!(cmp, [:changed, :mw]; rev = true)
    show(stdout, cmp; allrows = true, truncate = 40); println()
    save_analysis("reactance_fit_locations", cmp)

    elapsed = round((time() - t_start) / 60; digits = 1)
    lines = String[
        "# Reactance fit against NEMDE constraint unit factors",
        "",
        "Generated by `scripts/grid_validation/fit_reactances.jl` on $(today()). Same sample and network variant as layer 5 " *
            "(`$(v.name)`; $(nrow(wide)) constraints of $(join(Dates.format.(months, "yyyy-mm"), ", ")), $(length(resolved)) resolved). " *
            "Branch reactances are scaled by one multiplier per group: lines of 220 kV and above by region and voltage, lines below " *
            "220 kV by region, transformers by region (groups of fewer than $GROUP_MIN members skipped). A coordinate search over " *
            "$(passes) pass(es) tries multipliers $(join(TRIALS, ", ")) times the current value for each group, clamped to " *
            "$(MULT_RANGE[1]) to $(MULT_RANGE[2]), and keeps the best if the training objective improves by more than $MIN_GAIN. " *
            "The objective is the mean of `1 - r2` of the unit factors over the constraints resolved in the baseline (a constraint that " *
            "stops resolving counts as r2 = 0). Constraint families (`constraint_family`) go to the holdout when their hash modulo 5 is 0, " *
            "the rest train. $(reduced ? "Evaluation exceeded $(SLOW_S) s, so the search was reduced to one pass over groups of 220 kV and above and transformers. " : "")" *
            "$(n_eval) objective evaluations, $(elapsed) minutes in all.",
        "",
        "## Objective and R² by split",
        "",
        md_table(split_table; digits = 4)...,
        "",
        "## Fitted multipliers",
        "",
        "All groups; multiplier 1 means unchanged.",
        "",
        md_table(mult_table; digits = 3)...,
        "",
        "## Layer 5 classification, baseline against fitted network",
        "",
        "Kept constraints (resolved, R² >= $R2_KEEP, at least $N_PLACED_MIN placed units) are recomputed under each network.",
        "",
        md_table(class_table)...,
        "",
        "## Connection points not consistent in either network",
        "",
        md_table(cmp; digits = 2)...,
    ]
    write_report("reactance-fit.md", lines)
    println("total minutes ", elapsed)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main()
