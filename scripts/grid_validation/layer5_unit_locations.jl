# Layer 5: where each connection point sits on the grid, judged by the unit factors of NEMDE thermal constraints.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer5_unit_locations.jl
#
# The unit factor of a connection point in a constraint is the flow sensitivity at the unit's bus relative to the
# regional reference node. For every connection point this script fits the bus that best reproduces its factors over
# the constraints the grid explains well, and compares it with the bus `unit_bus_map` placed the unit on.
include(joinpath(@__DIR__, "layer3_constraints.jl"))

# Constraints entering the fit: grid R² of the unit factors and placed units.
const R2_KEEP = R2_MIN
const N_PLACED_MIN = 5
# A connection point needs a factor of at least this magnitude in one kept constraint.
const F_MIN = 0.01
const REL_OK = 0.25
const SPREAD_KM = 50.0
# Fewer constraints than this let some bus among thousands fit by chance.
const N_FACTORS_MIN = 4
# Constraints dispatched in the cached months of the year to MONTH, at most this many.
const N_SAMPLE = 20000

"Months of the year to MONTH whose DISPATCHCONSTRAINT archive is cached."
function sample_months()
    months = [MONTH - Month(k) for k in 0:11]
    return [m for m in months if isdir(joinpath(HIVE, "DISPATCHCONSTRAINT", "archive_month=$(Dates.format(m, "yyyy-mm-dd"))"))]
end

"Constraint id without its variant suffixes (`_R2`, `_R5`, `_T`, `_S`, `_SIP`), shared by the versions of one constraint."
constraint_family(g) = replace(g, r"(?:_(?:R\d*|T|S|SIP))+$" => "")

"Capacity of a unit in MW: the first of REGISTEREDCAPACITY and MAXCAPACITY that is present."
function unit_mw(u)
    for c in (:REGISTEREDCAPACITY, :MAXCAPACITY)
        hasproperty(u, c) && !ismissing(u[c]) && return Float64(u[c])
    end
    return 0.0
end

"Fit every connection point of `sens` (genconid => sensitivities) against all buses; one row per connection point."
function locate_units(inputs, placement, factors, sens)
    buses = inputs.buses
    idx = Dict(b => i for (i, b) in enumerate(buses.bus_id))
    sub_name = Dict(r.substation_id => coalesce(r.name, r.substation_id) for r in eachrow(inputs.substations))
    label(i) = string(get(sub_name, buses.substation_id[i], buses.bus_name[i]), " ", round(Int, buses.voltage_kv[i]), " kV")
    method_of = Dict(r.DUID => r.method for r in eachrow(placement))
    bus_id_of = Dict(zip(buses.bus_name, buses.bus_id))
    connection_of = Dict(r.DUID => idx[bus_id_of[r.connection_bus_name]] for r in eachrow(placement))
    by_cp = Dict{String, Vector{Any}}()
    for r in eachrow(inputs.units)
        ismissing(r.CONNECTIONPOINTID) || push!(get!(by_cp, String(r.CONNECTIONPOINTID), Any[]), r)
    end
    kept = filter(f -> haskey(sens, f.genconid), factors)
    big = Set(f.cpid for f in eachrow(kept) if abs(f.factor) >= F_MIN)
    pairs = Dict{String, Vector{Tuple{String, Float64}}}()
    for f in eachrow(kept)
        f.cpid in big && haskey(by_cp, f.cpid) && push!(get!(pairs, String(f.cpid), Tuple{String, Float64}[]), (f.genconid, f.factor))
    end
    rows = NamedTuple[]
    for (cp, ps) in pairs
        us = by_cp[cp]
        region = String(coalesce(first(us).REGIONID, ""))
        ps = filter(p -> haskey(sens[p[1]].rrn, region), ps)
        isempty(ps) && continue
        model(g) = sens[g].slope .* (sens[g].sens .- sens[g].sens[sens[g].rrn[region]])
        families = unique(constraint_family(g) for (g, _) in ps)
        # The variants of one constraint count once: their factors and model rows are averaged.
        groups = [[p for p in ps if constraint_family(p[1]) == fam] for fam in families]
        f = unit_sign(first(us)) .* [mean(x for (_, x) in grp) for grp in groups]
        M = reduce(vcat, [mean(model(g) for (g, _) in grp)' for grp in groups])
        err = vec(sqrt.(mean((f .- M) .^ 2; dims = 1)))
        scale = sqrt(mean(abs2, f))
        j = argmin(err)
        near = findall(<=(1.1 * err[j]), err)
        dist(a, b) = haversine_km(buses.lon[a], buses.lat[a], buses.lon[b], buses.lat[b])
        spread = maximum(dist(j, k) for k in near)
        duids = [String(u.DUID) for u in us]
        placed = findfirst(d -> haskey(inputs.bus_of, d), duids)
        i0 = isnothing(placed) ? nothing : idx[inputs.bus_of[duids[placed]]]
        e0 = isnothing(i0) ? NaN : err[i0]
        rel0 = e0 / scale
        ic = isnothing(placed) ? nothing : get(connection_of, duids[placed], nothing)
        class = if isnothing(i0)
            "unplaced"
        elseif rel0 <= REL_OK || e0 <= 1.25 * err[j]
            "consistent"
        elseif err[j] <= 0.5 * e0 && length(groups) >= N_FACTORS_MIN && spread <= SPREAD_KM
            "misplaced"
        else
            "ambiguous"
        end
        push!(
            rows, (;
                cpid = cp, duids = join(duids, " "), station = coalesce(first(us).STATIONNAME, ""), region,
                method = isnothing(placed) ? "fallback" : method_of[duids[placed]], mw = sum(unit_mw, us),
                placed_bus = isnothing(i0) ? "" : label(i0), n_constraints = length(groups), rel0, e0,
                connection_bus = isnothing(ic) ? "" : label(ic), rel_connection = isnothing(ic) ? NaN : err[ic] / scale,
                best_bus = label(j), best_bus_id = buses.bus_id[j], rel_best = err[j] / scale, e_best = err[j],
                distance_km = isnothing(i0) ? NaN : dist(i0, j), spread_km = spread, n_near_best = length(near), class,
            )
        )
    end
    return sort!(DataFrame(rows), :mw; rev = true)
end

function main()
    mms = DuckDB.DB()
    months = sample_months()
    wide = binding_constraints(mms; limit = N_SAMPLE, dispatched = true, months, outages = true)
    factors = constraint_factors(mms, wide.genconid)
    inputs = load_inputs()
    v = pec_variants(inputs)[2]
    sens = Dict{String, Any}()
    diag, _ = evaluate(inputs, wide, factors, v; sensitivities = sens)
    ok = Set(r.genconid for r in eachrow(diag) if r.status == "resolved" && r.r2 >= R2_KEEP && r.n >= N_PLACED_MIN)
    sens = Dict(g => s for (g, s) in sens if g in ok)
    @info "constraints kept" nrow(wide) length(sens)
    show(stdout, sort!(combine(groupby(diag, :status), nrow => :n), :n; rev = true); allrows = true)
    println()
    db = aem_connect(CONFIG)
    placement = AEM.unit_bus_map(db, inputs.units)
    res = locate_units(inputs, placement, factors, sens)
    save_analysis("layer5_unit_locations", res)
    mwsum(x) = round(Int, sum(x))
    summary = combine(groupby(res, :class), nrow => :connection_points, :mw => mwsum => :mw)
    sort!(summary, :connection_points; rev = true)
    by_method = combine(groupby(res, [:method, :class]), nrow => :connection_points, :mw => mwsum => :mw)
    sort!(by_method, [:method, :class])
    by_region = combine(
        groupby(res, :region), nrow => :connection_points,
        :class => (c -> count(==("consistent"), c)) => :consistent,
        :class => (c -> count(==("misplaced"), c)) => :misplaced,
        :class => (c -> count(==("ambiguous"), c)) => :ambiguous,
        :class => (c -> count(==("unplaced"), c)) => :unplaced,
    )
    by_region.share_consistent_pct = round.(100 .* by_region.consistent ./ by_region.connection_points; digits = 1)
    bad = filter(r -> r.class != "consistent", res)
    table = select(
        bad, :cpid, :duids, :station, :region, :method, :mw, :placed_bus, :n_constraints, :rel0, :connection_bus,
        :rel_connection, :best_bus, :rel_best, :distance_km, :spread_km, :class,
    )
    show(stdout, summary; allrows = true)
    println()
    lines = String[
        "# Layer 5: unit locations against NEMDE constraint unit factors",
        "",
        "Generated by `scripts/grid_validation/layer5_unit_locations.jl` on $(today()). Sample: the system-normal and outage " *
            "thermal constraints dispatched in $(join(Dates.format.(months, "yyyy-mm"), ", ")) ($(nrow(wide)), up to $N_SAMPLE; factors " *
            "of each constraint's latest version), evaluated on the grid in service on " *
            "$(PEC_SAMPLE_START) with Bundey to Buronga passive; $(length(sens)) constraints kept with R² >= $R2_KEEP " *
            "and at least $N_PLACED_MIN placed units. A connection point's model factor at bus `i` in constraint `g` is " *
            "`slope_g * (sens_g[i] - sens_g[regional reference node])`. For each connection point with a factor of at least $F_MIN " *
            "in a kept constraint, `rel0` is the RMS error of the placed bus over the RMS of the factors, and the best bus is the " *
            "grid bus of least RMS error. `consistent`: `rel0 <= $REL_OK` or the placed error is within 1.25 times the best. " *
            "`misplaced`: `rel0 > $REL_OK`, best error at most half the placed error, at least $N_FACTORS_MIN constraints and buses within 10% of " *
            "the best error spread over at most $(round(Int, SPREAD_KM)) km. `unplaced`: no placed bus (fallback). Otherwise `ambiguous`. " *
            "`mw` is the registered capacity of the connection point's units; `rel_connection` is the error at the bus of its " *
            "connection point (TNI), where AEMO's loss factor refers.",
        "",
        "## Summary",
        "",
        md_table(summary)...,
        "",
        "## By placement method",
        "",
        md_table(by_method)...,
        "",
        "## By region",
        "",
        md_table(by_region)...,
        "",
        "## Connection points not consistent with their placed bus",
        "",
        md_table(table; digits = 2)...,
    ]
    write_report("layer5-unit-locations.md", lines)
    return
end

(abspath(PROGRAM_FILE) == @__FILE__) && main()
