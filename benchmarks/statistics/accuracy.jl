# Error distributions, day comparisons, over-constrained interval flagging, and price-tail statistics.

function quantile_sorted(ordered, p)
    index = (length(ordered) - 1) * p
    lower = floor(Int, index)
    fraction = index - lower
    return ordered[lower + 1] * (1 - fraction) + ordered[min(lower + 2, length(ordered))] * fraction
end

"""
    distribution(values) -> Dict{String, Any}

The count, total, minimum, mean, maximum and percentiles of the finite values of `values`; `nothing`
entries are ignored.

# Returns
A `Dict` with `"n"`, `"total_s"`, `"min"`, `"mean"`, `"max"` and `"p5"` to `"p99"`; only `"n" => 0` when no value is finite.
"""
function distribution(values)
    ordered = sort!(Float64[v for v in values if !isnothing(v) && isfinite(v)])
    isempty(ordered) && return Dict{String, Any}("n" => 0)
    total = sum(ordered)
    out = Dict{String, Any}("n" => length(ordered), "total_s" => total, "min" => first(ordered), "mean" => total / length(ordered), "max" => last(ordered))
    for p in PERCENTILES
        out["p$p"] = quantile_sorted(ordered, p / 100)
    end
    return out
end

"""
    error_distribution(errors) -> Dict{String, Any}

The absolute-error distribution of signed `errors` (MAE, percentiles, maximum) with the signed bias, RMSE,
signed 5th and 95th percentiles and the share within 1 unit.

# Returns
A `Dict`; only `"n" => 0` for no errors.
"""
function error_distribution(errors)
    isempty(errors) && return Dict{String, Any}("n" => 0)
    out = distribution(abs.(errors))
    delete!(out, "total_s")
    out["mae"] = pop!(out, "mean")
    ordered = sort(errors)
    n = length(errors)
    out["bias"] = sum(errors) / n
    out["rmse"] = sqrt(sum(abs2, errors) / n)
    out["signed_p5"] = quantile_sorted(ordered, 0.05)
    out["signed_p95"] = quantile_sorted(ordered, 0.95)
    out["within_1_pct"] = 100 * count(e -> abs(e) <= 1, errors) / n
    return out
end

"""
    match_rates(pools) -> Vector{Row}

The share of the pooled errors of each metric within each of `MATCH_TOLERANCES` of AEMO's published value.

# Arguments
- `pools`: the signed errors by metric.

# Returns
One `Row` per metric of `METRICS` present in `pools`: `metric`, `unit`, `n`, one `within_<tolerance>_pct` per
tolerance, `mae` and `max`.
"""
function match_rates(pools)
    rows = Row[]
    for (metric, (_, _, _, unit)) in METRICS
        errors = get(pools, metric, Float64[])
        isempty(errors) && continue
        n = length(errors)
        shares = ["within_$(tolerance)_pct" => 100 * count(e -> abs(e) <= tolerance, errors) / n for tolerance in MATCH_TOLERANCES]
        push!(rows, Row(["metric" => metric; "unit" => unit; "n" => n; shares; "mae" => sum(abs, errors) / n; "max" => maximum(abs, errors)]))
    end
    return rows
end

expected_times(day) = Set(string(DateTime(Date(day)) + Hour(4) + Minute(5) * (k + 1)) for k in 0:287)

# The ISO AEST string of a timestamp, converting an offset or `Z` to UTC+10, or `nothing` when unparseable.
const NORMALIZED = Dict{String, Union{Nothing, String}}()
normalize_timestamp(value) = value isa AbstractString ? get!(() -> _normalize_timestamp(value), NORMALIZED, String(value)) : nothing

function _normalize_timestamp(value)
    text = replace(strip(value), ' ' => 'T')
    m = match(r"^(.*?)(Z|[+-]\d{2}:\d{2})$", text)
    try
        isnothing(m) && return string(DateTime(text))
        z = m.captures[2]
        offset = z == "Z" ? Minute(0) : Minute((z[1] == '-' ? -1 : 1) * (60 * parse(Int, z[2:3]) + parse(Int, z[5:6])))
        return string(DateTime(m.captures[1]) - offset + Hour(10))
    catch
        return nothing
    end
end

"""
    compare_day(folder, metric, warnings; flagged = Set{String}(), rows) -> (summary, errors, kept, by_entity, pairs)

Compares one day's solved and published values of `metric`: duplicate keys and rows outside the trading
day are counted and excluded, missing values are never filled. `kept` leaves out the intervals in
`flagged`, `by_entity` maps each entity to its errors, and `pairs` lists the paired
`(interval, published, solved)` of the energy price metric. `rows` are the comparison rows when already read, and
`expected_intervals` is the number of intervals the day was scheduled to run.

# Returns
The summary `Dict`, the errors, the kept errors, the per-entity errors and the energy price pairs.
"""
function compare_day(
        folder, metric, warnings;
        flagged = Set{String}(), rows = read_csv(joinpath(folder, "comparison_$(metric_spec(metric)[1]).csv"), warnings),
        expected_intervals = 288,
    )
    table, fieldname, dimensions, unit = metric_spec(metric)
    path = joinpath(folder, "comparison_$table.csv")
    valid = expected_times(basename(folder))
    unique = Dict{Tuple{String, String}, Tuple{Any, Any}}()
    order = Tuple{String, String}[]
    duplicates = Set{Tuple{String, String}}()
    groups = Dict{String, Dict{Symbol, Any}}()
    group!(name) = get!(() -> Dict{Symbol, Any}(:errors => Float64[], :rows => 0, :missing => 0, :times => Set{String}()), groups, name)
    metric == "energy_price" && foreach(group!, REGIONS)
    metric == "fcas_price" && foreach(r -> foreach(s -> group!("$r|$s"), SERVICES), REGIONS)
    counts = Dict(k => 0 for k in ("rows", "out_of_day_rows", "invalid_entity_rows", "missing_or_nonfinite", "missing_nonzero_published"))
    published_key, solved_key = fieldname * "_published", fieldname * "_solved"
    for row in rows
        counts["rows"] += 1
        timestamp = normalize_timestamp(field(row, "SETTLEMENTDATE"))
        if isnothing(timestamp) || !(timestamp in valid)
            counts["out_of_day_rows"] += 1
            continue
        end
        if any(k -> isempty(something(field(row, k), "")), dimensions)
            counts["invalid_entity_rows"] += 1
            continue
        end
        key = (timestamp, join((field(row, k) for k in dimensions), "|"))
        if haskey(unique, key)
            push!(duplicates, key)
        else
            unique[key] = (number(field(row, published_key)), number(field(row, solved_key)))
            push!(order, key)
        end
    end
    errors, kept, pairs = Float64[], Float64[], Tuple{String, Float64, Float64}[]
    worst = Tuple{Float64, String, String, Float64, Float64, Float64}[]
    for key in order
        timestamp, name = key
        published, solved = unique[key]
        item = group!(name)
        item[:rows] += 1
        key in duplicates && continue
        if isnothing(published) || isnothing(solved)
            item[:missing] += 1
            counts["missing_or_nonfinite"] += 1
            !isnothing(published) && published != 0 && (counts["missing_nonzero_published"] += 1)
            continue
        end
        e = solved - published
        push!(errors, e)
        timestamp in flagged || push!(kept, e)
        push!(item[:errors], e)
        push!(item[:times], timestamp)
        metric == "energy_price" && push!(pairs, (timestamp, published, solved))
        # Running top ten by (|error|, interval, entity).
        if length(worst) < 10 || abs(e) >= first(last(worst))
            candidate = (abs(e), timestamp, name, published, solved, e)
            insert!(worst, searchsortedfirst(worst, candidate; rev = true), candidate)
            length(worst) > 10 && pop!(worst)
        end
    end
    summary = Dict{String, Any}(
        counts..., "duplicate_keys" => length(duplicates), "file_present" => isfile(path), "unit" => unit,
        "errors" => error_distribution(errors),
        "groups" => Dict{String, Any}(
            name => merge(
                error_distribution(item[:errors]), Dict{String, Any}(
                    "rows" => item[:rows], "missing" => item[:missing], "paired_intervals" => length(item[:times]), "expected_intervals" => expected_intervals,
                ),
            ) for (name, item) in groups
        ),
        "worst" => [
            Row(["absolute_error" => w[1], "interval_aest" => w[2], "entity" => w[3], "published" => w[4], "solved" => w[5], "error" => w[6]])
                for w in worst
        ],
    )
    by_entity = Dict(name => item[:errors] for (name, item) in groups)
    return summary, errors, kept, by_entity, pairs
end

financial_year_start(t::DateTime) = Date(month(t) >= 7 ? year(t) : year(t) - 1, 7, 1)

"""
    over_constrained_intervals(folder, warnings) -> (rows, flagged)

The price rows of a day that share an interval with a generic-constraint violation and an energy ROP at or
above the Market Price Cap or at or below the floor, or an FCAS ROP at or above the cap, with the set of
those interval timestamps.
"""
function over_constrained_intervals(folder, warnings; read = f -> read_csv(joinpath(folder, f), warnings))
    violated = Dict{String, Set{String}}()
    isfile(joinpath(folder, "constraint_violations.csv")) || push!(warnings, "Missing constraint violations; no intervals flagged: $folder")
    for row in read("constraint_violations.csv")
        timestamp = normalize_timestamp(field(row, "DateTime"))
        field(row, "family") == VIOLATION_FAMILY && !isnothing(timestamp) && push!(get!(Set{String}, violated, timestamp), something(field(row, "name"), ""))
    end
    rows, flagged, missing_years = Row[], Set{String}(), Set{Date}()
    for (table, fcas) in (("comparison_prices.csv", false), ("comparison_fcas_prices.csv", true))
        for row in read(table)
            timestamp = normalize_timestamp(field(row, "SETTLEMENTDATE"))
            solved = number(field(row, "ROP_solved"))
            (isnothing(timestamp) || !haskey(violated, timestamp) || isnothing(solved)) && continue
            trigger = if !fcas && solved <= MARKET_FLOOR_PRICE
                "energy_low"
            else
                start = financial_year_start(DateTime(timestamp))
                cap = (i = findfirst(p -> first(p) == start, MARKET_PRICE_CAP_BY_FINANCIAL_YEAR); isnothing(i) ? nothing : last(MARKET_PRICE_CAP_BY_FINANCIAL_YEAR[i]))
                if isnothing(cap)
                    push!(missing_years, start)
                    continue
                end
                solved < cap && continue
                fcas ? "fcas_high" : "energy_high"
            end
            entity = something(field(row, "REGIONID"), "") * (fcas ? "|" * something(field(row, "BIDTYPE"), "") : "")
            push!(flagged, timestamp)
            push!(
                rows, Row(
                    [
                        "day" => basename(folder), "interval" => timestamp, "trigger" => trigger, "entity" => entity,
                        "published" => number(field(row, "ROP_published")), "solved" => solved,
                        "constraints" => join(sort!(collect(violated[timestamp])), ";"),
                    ]
                ),
            )
        end
    end
    for start in sort!(collect(missing_years))
        push!(warnings, "No market price cap for financial year starting $start; its intervals not flagged: $folder")
    end
    return rows, flagged
end

# The (region, dispatch type, schedule type) of each DUID registered on `day` in the cache's DUDETAILSUMMARY.
function unit_categories(hive, day)
    db = DuckDB.DB()
    try
        glob = joinpath(hive, "DUDETAILSUMMARY", "*", "*.parquet")
        result = DuckDB.execute(
            db, """
            SELECT DUID, arg_max(REGIONID, START_DATE), arg_max(DISPATCHTYPE, START_DATE), arg_max(SCHEDULE_TYPE, START_DATE)
            FROM read_parquet('$glob') WHERE START_DATE <= DATE '$day' GROUP BY DUID
            """,
        )
        return Dict(String(r[1]) => (String(something(r[2], "UNKNOWN")), String(something(r[3], "UNKNOWN")), String(something(r[4], "UNKNOWN"))) for r in result)
    finally
        DBInterface.close!(db)
    end
end

_block(timestamp) = (h = hour(DateTime(timestamp) - Minute(5)); b = 4 * div(h, 4); @sprintf("%02d:00-%02d:00", b, b + 4))

# The category labels of one entity of `metric`: `kind => label` pairs.
function _categories(metric, entity, units)
    if metric == "fcas_price"
        region, service = split(entity, "|")
        return ["service" => service, "region" => region, "direction" => startswith(service, "RAISE") ? "RAISE" : "LOWER"]
    elseif metric == "energy_price"
        return ["region" => entity]
    elseif metric in ("interconnector_flow_mw", "interconnector_losses_mw")
        return ["interconnector" => entity]
    elseif metric == "dispatch_mw" && !isnothing(units)
        region, dispatch, schedule = get(units, entity, ("UNKNOWN", "UNKNOWN", "UNKNOWN"))
        return ["region" => region, "dispatch type" => dispatch, "schedule type" => schedule, "dispatch / schedule type" => "$dispatch / $schedule"]
    end
    return Pair{String, String}[]
end

function signed_summary(v)
    isempty(v) && return Dict{String, Any}("n" => 0)
    ordered = sort(v)
    return Dict{String, Any}(
        "n" => length(v), "mean" => sum(v) / length(v), "median" => quantile_sorted(ordered, 0.5),
        "p5" => quantile_sorted(ordered, 0.05), "p95" => quantile_sorted(ordered, 0.95),
    )
end

# The energy price tail of paired (interval, published, solved) ROPs: signed errors, errors by published-price
# band and the interval prices (unweighted regional means) ranked by published price.
function price_tail(pairs)
    sums = Dict{String, Vector{Float64}}()
    for (t, p, s) in pairs
        acc = get!(() -> zeros(3), sums, t)
        acc[1] += p
        acc[2] += s
        acc[3] += 1
    end
    duration = sort!([(t, a[1] / a[3], a[2] / a[3]) for (t, a) in sums]; by = d -> (-d[2], d[1]))
    band(p) = p > 300 ? 1 : p >= 0 ? 2 : 3
    bands = Dict{String, Any}()
    for (i, name) in enumerate(PRICE_BANDS)
        errors = Float64[s - p for (_, p, s) in pairs if band(p) == i]
        bands[name] = error_distribution(errors)
        bands[name]["share_pct"] = 100 * length(errors) / max(length(pairs), 1)
    end
    tail = Dict{String, Any}(
        "weighting" => "unweighted mean of the regional ROPs paired in each interval; regional demand is not in the comparison files",
        "regional_signed" => signed_summary(Float64[s - p for (_, p, s) in pairs]),
        "interval_signed" => signed_summary(Float64[s - p for (_, p, s) in duration]), "bands" => bands,
    )
    return tail, duration
end
