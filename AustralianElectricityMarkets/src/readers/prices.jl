"""
    read_prices(db, date_range; intervention = 0)

Reads per-interval, per-region **energy** spot prices from `DISPATCHPRICE`: one row per
`(SETTLEMENTDATE, REGIONID)` with `RRP`, `ROP`, `APCFLAG`. `RRP` is the settlement price and `ROP`
the price before scaling, capping or manual override. `APCFLAG` is a sum of the adjustments AEMO made:
`1` administered price cap or floor, `2` VoLL override, `4` Market Price Cap or floor, `8` manual
override and `16` inter-regional price scaling. See [`read_fcas_prices`](@ref) for the FCAS markets and
[`read_administered_periods`](@ref) for the administered price periods.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: the dispatch intervals to read (half-open: `start <= t < stop`).
- `intervention`: `0` for the pricing run. `1` for the physical run where the interval has one, else the pricing run.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `RRP`, `ROP` and `APCFLAG`, sorted by
`SETTLEMENTDATE` and `REGIONID`.
"""
function read_prices(db, date_range; intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    source = read_hive(db, :DISPATCHPRICE, date_range)
    return _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, REGIONID, RRP, ROP, APCFLAG, archive_month
            FROM $source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        )
        SELECT SETTLEMENTDATE, REGIONID,
               TRY_CAST(RRP AS DOUBLE) AS RRP,
               TRY_CAST(ROP AS DOUBLE) AS ROP,
               TRY_CAST(APCFLAG AS INTEGER) AS APCFLAG
        FROM run
        QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, REGIONID ORDER BY archive_month DESC) = 1
        ORDER BY SETTLEMENTDATE, REGIONID
        """,
        [first(date_range), last(date_range)],
    )
end


# Every FCAS price column of DISPATCHPRICE as an empty relation. A union by name with it reads a column
# as NULL in months AEMO did not publish it (the 1-second markets before October 2023).
const _FCAS_PRICE_COLUMNS = "(SELECT " *
    join(("NULL AS $(m)$(c)" for m in string.(FCAS_BID_TYPES) for c in ("RRP", "ROP", "APCFLAG")), ", ") *
    " WHERE false)"


"""
    read_fcas_prices(db, date_range; intervention = 0)

Reads per-interval, per-region FCAS clearing prices from `DISPATCHPRICE`, long-format: one row per
`(SETTLEMENTDATE, REGIONID, BIDTYPE::BidType)` with `RRP`, `ROP`, `APCFLAG`. Summing
[`read_fcas_requirements`](@ref)'s `MARGINALVALUE` per `(REGIONID, BIDTYPE)` reproduces `ROP` for
that interval (not `RRP`, which may additionally be capped).

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: the dispatch intervals to read (half-open: `start <= t < stop`).
- `intervention`: `0` for the pricing run. `1` for the physical run where the interval has one, else the pricing run.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID`, `RRP`, `ROP`, `APCFLAG` and `BIDTYPE`, one row per
FCAS market in `FCAS_BID_TYPES`, sorted by `SETTLEMENTDATE`, `REGIONID` and `BIDTYPE`.
"""
function read_fcas_prices(db, date_range; intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    source = read_hive(db, :DISPATCHPRICE, date_range)
    prices = _query(
        db,
        """
        WITH run AS (
            SELECT * FROM (SELECT * FROM $source UNION ALL BY NAME SELECT * FROM $_FCAS_PRICE_COLUMNS)
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        ),
        wide AS (
            SELECT * EXCLUDE (RRP, ROP, APCFLAG) FROM run
            QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, REGIONID ORDER BY archive_month DESC) = 1
        )
        SELECT SETTLEMENTDATE, REGIONID,
               TRY_CAST(RRP AS DOUBLE) AS RRP,
               TRY_CAST(ROP AS DOUBLE) AS ROP,
               TRY_CAST(APCFLAG AS INTEGER) AS APCFLAG,
               BIDTYPE
        FROM wide
        UNPIVOT INCLUDE NULLS (
            (RRP, ROP, APCFLAG) FOR BIDTYPE IN (
                (RAISE1SECRRP, RAISE1SECROP, RAISE1SECAPCFLAG) AS RAISE1SEC,
                (LOWER1SECRRP, LOWER1SECROP, LOWER1SECAPCFLAG) AS LOWER1SEC,
                (RAISE6SECRRP, RAISE6SECROP, RAISE6SECAPCFLAG) AS RAISE6SEC,
                (LOWER6SECRRP, LOWER6SECROP, LOWER6SECAPCFLAG) AS LOWER6SEC,
                (RAISE60SECRRP, RAISE60SECROP, RAISE60SECAPCFLAG) AS RAISE60SEC,
                (LOWER60SECRRP, LOWER60SECROP, LOWER60SECAPCFLAG) AS LOWER60SEC,
                (RAISE5MINRRP, RAISE5MINROP, RAISE5MINAPCFLAG) AS RAISE5MIN,
                (LOWER5MINRRP, LOWER5MINROP, LOWER5MINAPCFLAG) AS LOWER5MIN,
                (RAISEREGRRP, RAISEREGROP, RAISEREGAPCFLAG) AS RAISEREG,
                (LOWERREGRRP, LOWERREGROP, LOWERREGAPCFLAG) AS LOWERREG
            )
        )
        ORDER BY SETTLEMENTDATE, REGIONID, BIDTYPE
        """,
        [first(date_range), last(date_range)],
    )
    return transform!(prices, :BIDTYPE => ByRow(BidType) => :BIDTYPE)
end


# The `<market>APCFLAG` columns of the FCAS markets, `1` in the lowest bit where the administered cap bound.
const _FCAS_ADMINISTERED = join(
    ("(COALESCE(TRY_CAST($(m)APCFLAG AS INTEGER), 0) & 1) = 1" for m in string.(FCAS_BID_TYPES)), " OR ",
)


"""
    read_administered_periods(db, date_range)

Reads the administered price periods of each region from the `APCFLAG` columns of `DISPATCHPRICE`: from the
first interval of a trading day at which the administered price cap or floor binds to the end of that day.
A period in the energy market also applies to the FCAS markets of its region. An administered interval
before that first binding price is not listed; no published price of it was changed.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: the dispatch intervals to read (half-open: `start <= t < stop`).

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `REGIONID` and the `Bool` columns `energy` and `fcas`, one row per
region and interval in a period, sorted by `SETTLEMENTDATE` and `REGIONID`.
"""
function read_administered_periods(db, date_range)
    # Trading days run from the interval ending 04:05 to the one ending 04:00.
    first_interval = Hour(4) + Minute(5)
    day_start = DateTime(Date(first(date_range) - first_interval)) + first_interval
    return _query(
        db,
        """
        WITH source AS (
            SELECT * FROM $(read_hive(db, :DISPATCHPRICE, (day_start, last(date_range))))
            UNION ALL BY NAME SELECT * FROM $_FCAS_PRICE_COLUMNS
        ),
        run AS (
            SELECT SETTLEMENTDATE, REGIONID,
                   (COALESCE(TRY_CAST(APCFLAG AS INTEGER), 0) & 1) = 1 AS energy_bound,
                   $_FCAS_ADMINISTERED AS fcas_bound
            FROM source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ? AND COALESCE(INTERVENTION, 0) = 0
            QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, REGIONID ORDER BY archive_month DESC) = 1
        ),
        period AS (
            SELECT SETTLEMENTDATE, REGIONID, bool_or(energy_bound) OVER day AS energy,
                   bool_or(energy_bound OR fcas_bound) OVER day AS fcas
            FROM run
            WINDOW day AS (
                PARTITION BY REGIONID, CAST(SETTLEMENTDATE - INTERVAL '4 hours 5 minutes' AS DATE) ORDER BY SETTLEMENTDATE
            )
        )
        SELECT * FROM period WHERE fcas AND SETTLEMENTDATE >= ? ORDER BY SETTLEMENTDATE, REGIONID
        """,
        [day_start, last(date_range), first(date_range)],
    )
end
