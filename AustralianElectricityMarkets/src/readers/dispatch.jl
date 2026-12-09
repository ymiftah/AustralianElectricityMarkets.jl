"""
    read_dispatch_limits(db, date_range; intervention = 0, resolution = Minute(5)) -> DataFrame

Reads per-unit `INITIALMW`, `RAMPUPRATE`, `RAMPDOWNRATE`, and `AVAILABILITY` from `DISPATCHLOAD`
over `date_range`. For `resolution` coarser than five minutes, rows are ceiled onto `resolution`
using the first `INITIALMW` and minimum ramp rates and `AVAILABILITY` of each bucket without
checking five-minute coverage.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).
- `resolution`: `Dates.Period` to aggregate onto; defaults to five minutes.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `DUID`, `INITIALMW`, `RAMPUPRATE`, `RAMPDOWNRATE`, and
`AVAILABILITY`. Throws an `ArgumentError` when `DISPATCHLOAD` has no cached partition for the
range.
"""
function read_dispatch_limits(db, date_range; intervention::Integer = 0, resolution::Dates.Period = Minute(5))
    run_filter = _intervention_filter(intervention)
    start_date, end_date = first(date_range), last(date_range)
    # A row ceiled into the range has its raw stamp in [start - resolution, end).
    source = read_hive(db, :DISPATCHLOAD, (start_date - resolution, end_date))
    bucket = _ceil_timestamp_sql("SETTLEMENTDATE", resolution)
    return _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, DUID, INITIALMW, RAMPUPRATE, RAMPDOWNRATE, AVAILABILITY, archive_month
            FROM $source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        ),
        limits AS (
            SELECT SETTLEMENTDATE, DUID,
                   TRY_CAST(INITIALMW AS DOUBLE) AS INITIALMW,
                   TRY_CAST(RAMPUPRATE AS DOUBLE) AS RAMPUPRATE,
                   TRY_CAST(RAMPDOWNRATE AS DOUBLE) AS RAMPDOWNRATE,
                   TRY_CAST(AVAILABILITY AS DOUBLE) AS AVAILABILITY
            FROM run
            QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, DUID ORDER BY archive_month DESC) = 1
        ),
        buckets AS (
            SELECT $bucket AS SETTLEMENTDATE, DUID,
                   first(INITIALMW ORDER BY SETTLEMENTDATE) AS INITIALMW,
                   min(RAMPUPRATE) AS RAMPUPRATE,
                   min(RAMPDOWNRATE) AS RAMPDOWNRATE,
                   min(AVAILABILITY) AS AVAILABILITY
            FROM limits
            GROUP BY ALL
        )
        SELECT * FROM buckets
        WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
        ORDER BY DUID, SETTLEMENTDATE
        """,
        [start_date - resolution, end_date, start_date, end_date],
    )
end


"""
    read_uigf(db, date_range; resolution = Minute(5), intervention = 0) -> DataFrame

Reads `DISPATCHLOAD.UIGF` for units registered as `SEMI-SCHEDULED` in `DUDETAILSUMMARY` over
`date_range`. Rows are ceiled onto `resolution` and averaged within each bucket.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `resolution`: `Dates.Period` to aggregate onto; defaults to five minutes.
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `DUID`, and `UIGF` (MW). Throws an `ArgumentError` when
`DISPATCHLOAD` has no cached partition for the range or `DUDETAILSUMMARY` is not cached.

# Example
```julia
uigf = read_uigf(db, Date(2025, 1, 1):Date(2025, 1, 2); resolution = Minute(30))
```
"""
function read_uigf(db, date_range; resolution::Dates.Period = Minute(5), intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    start_date, end_date = DateTime(first(date_range)), DateTime(last(date_range))
    # A row ceiled into the range has its raw stamp in [start - resolution, end).
    source = read_hive(db, :DISPATCHLOAD, (start_date - resolution, end_date))
    summary = _read_hive_snapshot(db, :DUDETAILSUMMARY, start_date, max(start_date, end_date - Minute(5)))
    bucket = _ceil_timestamp_sql("SETTLEMENTDATE", resolution)
    return _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, DUID, UIGF, archive_month
            FROM $source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        ),
        semi_scheduled AS (
            SELECT SETTLEMENTDATE, DUID, TRY_CAST(UIGF AS DOUBLE) AS UIGF
            FROM run AS src
            WHERE UIGF IS NOT NULL AND EXISTS (
                SELECT 1 FROM $summary AS dus
                WHERE dus.DUID = src.DUID AND dus.SCHEDULE_TYPE = 'SEMI-SCHEDULED'
                  AND dus.START_DATE <= src.SETTLEMENTDATE
                  AND (dus.END_DATE IS NULL OR dus.END_DATE > src.SETTLEMENTDATE)
            )
            QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, DUID ORDER BY archive_month DESC) = 1
        ),
        buckets AS (
            SELECT $bucket AS SETTLEMENTDATE, DUID, avg(UIGF) AS UIGF
            FROM semi_scheduled
            WHERE UIGF IS NOT NULL
            GROUP BY ALL
        )
        SELECT * FROM buckets
        WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
        ORDER BY DUID, SETTLEMENTDATE
        """,
        [start_date - resolution, end_date, start_date, end_date],
    )
end

"""
    read_unit_conditions(db, date_range; intervention = 0) -> DataFrame

Reads per-unit metered state, dispatch limits, fast-start status, and regulation enablement and
availability from `DISPATCHLOAD` over `date_range`. Ramp rates are returned as published in MW/h.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of five-minute interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
A `DataFrame` sorted by `DUID` and `SETTLEMENTDATE` with `INITIALMW`, `TOTALCLEARED`,
`AVAILABILITY`, `RAMPUPRATE`, `RAMPDOWNRATE`, `UIGF`, `DISPATCHMODE`, `DISPATCHMODETIME`,
`AGCSTATUS`, `RAISEREGENABLEMENTMIN`, `RAISEREGENABLEMENTMAX`, `LOWERREGENABLEMENTMIN`,
`LOWERREGENABLEMENTMAX`, `RAISEREGAVAILABILITY`, and `LOWERREGAVAILABILITY`. Throws an
`ArgumentError` when `DISPATCHLOAD` has no cached partition for the range.
"""
function read_unit_conditions(db, date_range; intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    source = read_hive(db, :DISPATCHLOAD, date_range)
    return _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, DUID, INITIALMW, TOTALCLEARED, AVAILABILITY,
                   RAMPUPRATE, RAMPDOWNRATE, UIGF, DISPATCHMODE, DISPATCHMODETIME, AGCSTATUS,
                   RAISEREGENABLEMENTMIN, RAISEREGENABLEMENTMAX, LOWERREGENABLEMENTMIN, LOWERREGENABLEMENTMAX,
                   RAISEREGAVAILABILITY, LOWERREGAVAILABILITY, archive_month
            FROM $source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        )
        SELECT SETTLEMENTDATE, DUID,
               TRY_CAST(INITIALMW AS DOUBLE) AS INITIALMW,
               TRY_CAST(TOTALCLEARED AS DOUBLE) AS TOTALCLEARED,
               TRY_CAST(AVAILABILITY AS DOUBLE) AS AVAILABILITY,
               TRY_CAST(RAMPUPRATE AS DOUBLE) AS RAMPUPRATE,
               TRY_CAST(RAMPDOWNRATE AS DOUBLE) AS RAMPDOWNRATE,
               TRY_CAST(UIGF AS DOUBLE) AS UIGF,
               TRY_CAST(DISPATCHMODE AS DOUBLE) AS DISPATCHMODE,
               TRY_CAST(DISPATCHMODETIME AS DOUBLE) AS DISPATCHMODETIME,
               TRY_CAST(AGCSTATUS AS DOUBLE) AS AGCSTATUS,
               TRY_CAST(RAISEREGENABLEMENTMIN AS DOUBLE) AS RAISEREGENABLEMENTMIN,
               TRY_CAST(RAISEREGENABLEMENTMAX AS DOUBLE) AS RAISEREGENABLEMENTMAX,
               TRY_CAST(LOWERREGENABLEMENTMIN AS DOUBLE) AS LOWERREGENABLEMENTMIN,
               TRY_CAST(LOWERREGENABLEMENTMAX AS DOUBLE) AS LOWERREGENABLEMENTMAX,
               TRY_CAST(RAISEREGAVAILABILITY AS DOUBLE) AS RAISEREGAVAILABILITY,
               TRY_CAST(LOWERREGAVAILABILITY AS DOUBLE) AS LOWERREGAVAILABILITY
        FROM run
        QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, DUID ORDER BY archive_month DESC) = 1
        ORDER BY DUID, SETTLEMENTDATE
        """,
        [first(date_range), last(date_range)],
    )
end
