# The two-curve sample of the batch runner: whole trading days spread across the demand and price load duration
# curves, then intervals drawn from those days across the same two curves. Included by `BatchRunSupport`.

_source(hive, table) = "read_parquet('$hive/$table/*/*.parquet', hive_partitioning = true, union_by_name = true)"

# The NEM-average price (mean of the five regional RRP values) and the system demand (sum of TOTALDEMAND) of each
# complete interval in `first_day - 1 day 04:05` through `last_day 04:00`, with the trading day of each.
function _interval_load_price_sql(hive, first_day::Date, last_day::Date)
    return "SELECT p.SETTLEMENTDATE AS interval, AVG(p.RRP) AS price, SUM(d.TOTALDEMAND) AS demand_mw " *
        "FROM $(_source(hive, "DISPATCHPRICE")) p JOIN $(_source(hive, "DISPATCHREGIONSUM")) d " *
        "ON p.SETTLEMENTDATE = d.SETTLEMENTDATE AND p.REGIONID = d.REGIONID AND p.INTERVENTION = d.INTERVENTION " *
        "WHERE p.INTERVENTION = 0 AND p.SETTLEMENTDATE >= TIMESTAMP '$(first_day - Day(1)) 04:05:00' " *
        "AND p.SETTLEMENTDATE <= TIMESTAMP '$last_day 04:00:00' " *
        "GROUP BY p.SETTLEMENTDATE HAVING COUNT(DISTINCT p.REGIONID) = 5"
end

"""
    daily_load_price_summary(hive, first_day, last_day) -> DataFrame

Summarises each complete trading day of `first_day` to `last_day`: the mean system demand, and the mean, minimum
and maximum of the NEM-average price. Only days with all 288 intervals are returned.

# Arguments
- `hive`: the local market cache folder holding `DISPATCHPRICE` and `DISPATCHREGIONSUM`.
- `first_day`, `last_day`: the first and last trading day, inclusive.

# Returns
A `DataFrame` with columns `trading_day`, `mean_mw`, `mean_price`, `min_price` and `max_price`, sorted by day.
"""
function daily_load_price_summary(hive::AbstractString, first_day::Date, last_day::Date)
    db = DuckDB.DB()
    try
        # The trading day of an interval-ending stamp: the day ends at 04:00, so 00:05 to 04:00 belong to the previous date.
        query = "SELECT CAST(interval - INTERVAL 4 HOUR - INTERVAL 5 MINUTE AS DATE) AS trading_day, COUNT(*) AS n, " *
            "AVG(demand_mw) AS mean_mw, " *
            "AVG(price) AS mean_price, MIN(price) AS min_price, MAX(price) AS max_price " *
            "FROM ($(_interval_load_price_sql(hive, first_day, last_day))) GROUP BY 1 HAVING COUNT(*) = 288 ORDER BY 1"
        table = DataFrame(DuckDB.execute(db, query))
        return select(table, :trading_day, :mean_mw, :mean_price, :min_price, :max_price)
    finally
        DBInterface.close!(db)
    end
end

# Percentile ranks in [0, 1] of `x`, so that a few extreme values cannot dominate the spread.
function _percentile_ranks(x)
    return (invperm(sortperm(x)) .- 1) ./ max(length(x) - 1, 1)
end

# Farthest-point (max-min) selection of `n` rows of `points`, starting from a row drawn at random from `seed`.
function _maxmin_indices(points::AbstractMatrix, n::Integer, seed::Integer)
    chosen = [rand(Xoshiro(seed), 1:size(points, 1))]
    nearest = [sqrt(sum(abs2, points[i, :] .- points[chosen[1], :])) for i in 1:size(points, 1)]
    while length(chosen) < n
        nearest[chosen[end]] = -1.0
        k = argmax(nearest)
        push!(chosen, k)
        for i in eachindex(nearest)
            d = sqrt(sum(abs2, points[i, :] .- points[k, :]))
            d < nearest[i] && (nearest[i] = d)
        end
    end
    return chosen
end

"""
    ldc_day_sample(daily::DataFrame, n_days::Integer, seed::Integer) -> DataFrame

Draws `n_days` whole trading days that spread across the demand and price load duration curves. The mean demand and
mean price of each day become percentile ranks, and days are chosen by max-min selection in that two-dimensional
space, starting from a day drawn at random from `seed`.

# Arguments
- `daily`: the output of [`daily_load_price_summary`](@ref).
- `n_days`: the number of days, at most the number of complete days.
- `seed`: the seed of the first draw.

# Returns
The drawn rows of `daily`, sorted by trading day, with `pick` (the order chosen), `demand_rank` and `price_rank`.
"""
function ldc_day_sample(daily::DataFrame, n_days::Integer, seed::Integer)
    0 < n_days <= nrow(daily) || throw(ArgumentError("--sample-days must be between 1 and $(nrow(daily)), got $n_days"))
    demand_rank = _percentile_ranks(daily.mean_mw)
    price_rank = _percentile_ranks(daily.mean_price)
    chosen = _maxmin_indices(hcat(demand_rank, price_rank), n_days, seed)
    drawn = daily[chosen, :]
    drawn.pick = 1:n_days
    drawn.demand_rank = demand_rank[chosen]
    drawn.price_rank = price_rank[chosen]
    return sort(drawn, :trading_day)
end

"""
    interval_load_price(hive, days) -> DataFrame

The interval-ending stamp, system demand and NEM-average price of each complete interval of the trading `days`,
sorted by interval.

# Arguments
- `hive`: the local market cache folder.
- `days`: trading days, as `Date`s.

# Returns
A `DataFrame` with columns `interval`, `demand_mw` and `price`.
"""
function interval_load_price(hive::AbstractString, days)
    db = DuckDB.DB()
    try
        first_day, last_day = extrema(days)
        in_days = join(("DATE '$d'" for d in days), ", ")
        query = "SELECT * FROM ($(_interval_load_price_sql(hive, first_day, last_day))) " *
            "WHERE CAST(interval - INTERVAL 4 HOUR - INTERVAL 5 MINUTE AS DATE) IN ($in_days) ORDER BY interval"
        return DataFrame(DuckDB.execute(db, query))
    finally
        DBInterface.close!(db)
    end
end

"""
    ldc_interval_sample(pool::DataFrame, n::Integer, seed::Integer) -> DataFrame

Draws `n` intervals from `pool` spread across its demand and price load duration curves, by the same max-min
selection as [`ldc_day_sample`](@ref) on percentile ranks over the pool.

# Arguments
- `pool`: the output of [`interval_load_price`](@ref).
- `n`: the number of intervals, at most the pool size.
- `seed`: the seed of the first draw.

# Returns
The drawn rows, sorted by interval, with `pick`, `demand_rank` and `price_rank`.
"""
function ldc_interval_sample(pool::DataFrame, n::Integer, seed::Integer)
    0 < n <= nrow(pool) || throw(ArgumentError("--sample must be between 1 and $(nrow(pool)) for the sampled days, got $n"))
    demand_rank = _percentile_ranks(pool.demand_mw)
    price_rank = _percentile_ranks(pool.price)
    chosen = _maxmin_indices(hcat(demand_rank, price_rank), n, seed)
    drawn = pool[chosen, :]
    drawn.pick = 1:n
    drawn.demand_rank = demand_rank[chosen]
    drawn.price_rank = price_rank[chosen]
    return sort(drawn, :interval)
end

"""
    two_curve_sample(hive, first_day, last_day; days, intervals, seed) -> NamedTuple

Draws `days` whole trading days of `first_day` to `last_day` by [`ldc_day_sample`](@ref), then `intervals` intervals
of those days by [`ldc_interval_sample`](@ref).

# Arguments
- `hive`: the local market cache folder.
- `first_day`, `last_day`: the period, inclusive.
- `days`: the number of trading days.
- `intervals`: the number of intervals drawn from those days.
- `seed`: the seed of both draws.

# Returns
A `NamedTuple` of `days` (the drawn days, see [`ldc_day_sample`](@ref)), `intervals` (the drawn intervals, see
[`ldc_interval_sample`](@ref)) and `stamps`, the sorted `Vector{DateTime}` of the drawn intervals.
"""
function two_curve_sample(hive::AbstractString, first_day::Date, last_day::Date; days::Integer, intervals::Integer, seed::Integer)
    daily = daily_load_price_summary(hive, first_day, last_day)
    drawn_days = ldc_day_sample(daily, days, seed)
    pool = interval_load_price(hive, drawn_days.trading_day)
    drawn = ldc_interval_sample(pool, intervals, seed)
    return (days = drawn_days, intervals = drawn, stamps = sort(collect(drawn.interval)))
end
