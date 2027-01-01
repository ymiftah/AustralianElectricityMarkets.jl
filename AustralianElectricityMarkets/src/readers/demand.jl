# The regional semi-scheduled UIGF columns of DISPATCHREGIONSUM as an empty relation. A union by name with
# it reads them as NULL in months AEMO did not publish them.
const _REGIONAL_UIGF_COLUMNS = "(SELECT NULL AS SS_SOLAR_UIGF, NULL AS SS_WIND_UIGF WHERE false)"


"""
    read_demand(db, date_range; resolution::Dates.Period = Dates.Minute(5), intervention::Integer = 0)

Reads regional demand aggregated at `resolution`, over the aggregate timestamps in
`[first(date_range), last(date_range))`.

# Arguments
- `db`: The database connection.
- `date_range`: Range of aggregate timestamps, with an inclusive start and exclusive end.
- `resolution::Dates.Period`: The time resolution to which timestamps are rounded up. Defaults to 5 minutes.
- `intervention::Integer`: `0` for the pricing run. `1` for the physical run where the interval has
  one, else the pricing run. Each of `DISPATCHREGIONSUM` and `DISPATCHLOAD` decides its run per
  interval.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `TOTALDEMAND`, `LOSSDEMAND`, `SS_SOLAR_UIGF` and
`SS_WIND_UIGF`, aggregated by the specified resolution. The last two are the regional semi-scheduled
solar and wind UIGF, `missing` where the cache has none. `LOSSDEMAND` is `INITIALSUPPLY + DEMANDFORECAST` plus the initial charging
load of the region's `BIDIRECTIONAL` units (`DISPATCHLOAD.INITIALMW` where negative), with unit
type and region resolved as of the interval.

# Example
```julia
db = aem_connect()
demand = read_demand(db, DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2); resolution = Hour(1))
```
"""
function read_demand(db, date_range; resolution::Dates.Period = Dates.Minute(5), intervention::Integer = 0)
    return read_demand_with_conditions(db, date_range; resolution, intervention)
end

"""
    read_demand_with_conditions(db, date_range; resolution = Minute(5), intervention = 0, conditions = nothing)

Like [`read_demand`](@ref), optionally reusing in-range `DISPATCHLOAD` rows (`conditions`) to
compute bidirectional unit initial charging without re-reading `DISPATCHLOAD` at five-minute
resolution.
"""
function read_demand_with_conditions(
        db::AEMDB, date_range;
        resolution::Dates.Period = Dates.Minute(5), intervention::Integer = 0,
        conditions::Union{Nothing, AbstractDataFrame} = nothing,
    )
    run_filter = _intervention_filter(intervention)
    start_date, end_date = DateTime(first(date_range)), DateTime(last(date_range))
    # Each rounded-up timestamp includes the raw bin ending at it, even before the requested start.
    lower = ceil(start_date, resolution) - resolution
    upper = ceil(end_date, resolution) - resolution
    window = (lower, end_date)
    summary = _read_hive_snapshot(db, :DUDETAILSUMMARY, start_date, max(start_date, end_date - Minute(5)))
    bucket = _ceil_timestamp_sql("r.SETTLEMENTDATE", resolution)
    run_query = function (initial_mw_cte::String, extra_params::Vector{Any})
        return _query(
            db,
            """
            WITH bdu AS (
                SELECT DUID, REGIONID, START_DATE, END_DATE
                FROM $summary
                WHERE DISPATCHTYPE = 'BIDIRECTIONAL'
            ),
            $initial_mw_cte,
            charging AS (
                SELECT d.SETTLEMENTDATE, bdu.REGIONID, sum(least(d.INITIALMW, 0.0)) AS INITIALCHARGE
                FROM initial_mw d
                JOIN bdu ON d.DUID = bdu.DUID
                    AND bdu.START_DATE < d.SETTLEMENTDATE
                    AND (bdu.END_DATE IS NULL OR bdu.END_DATE >= d.SETTLEMENTDATE)
                GROUP BY ALL
            ),
            demand_run_raw AS (
                SELECT SETTLEMENTDATE, REGIONID, TOTALDEMAND, INITIALSUPPLY, DEMANDFORECAST,
                       SS_SOLAR_UIGF, SS_WIND_UIGF, archive_month
                FROM (
                    SELECT * FROM $(read_hive(db, :DISPATCHREGIONSUM, window))
                    UNION ALL BY NAME SELECT * FROM $_REGIONAL_UIGF_COLUMNS
                )
                WHERE SETTLEMENTDATE > ? AND SETTLEMENTDATE <= ?
                $run_filter
            ),
            demand_run AS (
                SELECT SETTLEMENTDATE, REGIONID, TOTALDEMAND, INITIALSUPPLY, DEMANDFORECAST,
                       SS_SOLAR_UIGF, SS_WIND_UIGF
                FROM demand_run_raw
                QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, REGIONID ORDER BY archive_month DESC) = 1
            ),
            raw_demand AS (
                SELECT $bucket AS SETTLEMENTDATE, r.REGIONID, r.TOTALDEMAND, r.SS_SOLAR_UIGF, r.SS_WIND_UIGF,
                       r.INITIALSUPPLY + r.DEMANDFORECAST + COALESCE(c.INITIALCHARGE, 0.0) AS LOSSDEMAND
                FROM demand_run r
                LEFT JOIN charging c ON c.SETTLEMENTDATE = r.SETTLEMENTDATE AND c.REGIONID = r.REGIONID
                WHERE r.SETTLEMENTDATE IS NOT NULL AND r.REGIONID IS NOT NULL
            )
            SELECT SETTLEMENTDATE, REGIONID, avg(TOTALDEMAND) AS TOTALDEMAND,
                   COALESCE(avg(LOSSDEMAND) FILTER (WHERE TOTALDEMAND IS NOT NULL), 'NaN'::DOUBLE) AS LOSSDEMAND,
                   avg(SS_SOLAR_UIGF) AS SS_SOLAR_UIGF,
                   avg(SS_WIND_UIGF) AS SS_WIND_UIGF
            FROM raw_demand
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            GROUP BY SETTLEMENTDATE, REGIONID
            HAVING count(TOTALDEMAND) > 0
            ORDER BY SETTLEMENTDATE, REGIONID
            """,
            [extra_params; lower; upper; start_date; end_date],
        )
    end
    if !isnothing(conditions) && resolution == Minute(5) &&
            start_date == ceil(start_date, resolution) && end_date == ceil(end_date, resolution)
        cond_view = select(conditions, :DUID, :SETTLEMENTDATE, :INITIALMW; copycols = !(conditions isa DataFrame))
        return _with_registered(db, cond_view, "nemde_demand_conditions") do
            return run_query(
                "initial_mw AS (SELECT DUID, SETTLEMENTDATE, INITIALMW FROM nemde_demand_conditions)",
                Any[],
            )
        end
    end
    load_cte = """
    load_run AS (
        SELECT DUID, SETTLEMENTDATE, INITIALMW, archive_month
        FROM $(read_hive(db, :DISPATCHLOAD, window))
        WHERE SETTLEMENTDATE > ? AND SETTLEMENTDATE <= ?
        $run_filter
    ),
    initial_mw AS (
        SELECT DUID, SETTLEMENTDATE, INITIALMW
        FROM load_run
        QUALIFY row_number() OVER (PARTITION BY DUID, SETTLEMENTDATE ORDER BY archive_month DESC) = 1
    )"""
    return run_query(load_cte, Any[lower, upper])
end
