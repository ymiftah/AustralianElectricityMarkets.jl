"""
    read_published_interval(db, settlement_date; intervention = 0)
    read_published_interval(db, steps::AbstractVector{DateTime}; intervention = 0)

Reads AEMO's published outcome for one dispatch interval, or for every interval of `steps` in one
query per table.

# Arguments
- `db`: an `AEMDB` connection.
- `settlement_date`: the `SETTLEMENTDATE` of the interval (`DateTime`).
- `steps`: the `SETTLEMENTDATE`s of consecutive intervals, stepping by 5 minutes, as a range or a vector.
- `intervention`: `0` for the pricing run, or `1` for the physical run where an interval has one
  (falling back to the pricing run). Applies to dispatch and interconnector flows; prices always
  come from the pricing run (run 0).

# Returns
A `NamedTuple` of `DataFrame`s: `dispatch` (`DUID`, `TOTALCLEARED`), `interconnectors`
(`INTERCONNECTORID`, `MWFLOW`, `MWLOSSES`), `prices` (`REGIONID`, `RRP`, `ROP`) and `fcas_prices`
(`SETTLEMENTDATE`, `REGIONID`, `BIDTYPE`, `RRP`, `ROP`). For `steps`, every table has a leading
`SETTLEMENTDATE` column, and the rows at each interval are those of the single-interval method.
"""
function read_published_interval(db, settlement_date::DateTime; intervention::Integer = 0)
    published = read_published_interval(db, settlement_date:Minute(5):settlement_date; intervention)
    return (;
        dispatch = select(published.dispatch, Not(:SETTLEMENTDATE)),
        interconnectors = select(published.interconnectors, Not(:SETTLEMENTDATE)),
        prices = select(published.prices, Not(:SETTLEMENTDATE)),
        fcas_prices = published.fcas_prices,
    )
end

function read_published_interval(db, steps::AbstractVector{DateTime}; intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    interval = (first(steps), last(steps) + Minute(5))
    dispatch = _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, DUID, TOTALCLEARED, archive_month
            FROM $(read_hive(db, :DISPATCHLOAD, interval))
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        )
        SELECT SETTLEMENTDATE, DUID, TRY_CAST(TOTALCLEARED AS DOUBLE) AS TOTALCLEARED
        FROM run
        QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, DUID ORDER BY archive_month DESC) = 1
        ORDER BY SETTLEMENTDATE, DUID
        """,
        [interval...],
    )
    interconnectors = _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, INTERCONNECTORID, MWFLOW, MWLOSSES, archive_month
            FROM $(read_hive(db, :DISPATCHINTERCONNECTORRES, interval))
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        )
        SELECT SETTLEMENTDATE, INTERCONNECTORID,
               TRY_CAST(MWFLOW AS DOUBLE) AS MWFLOW,
               TRY_CAST(MWLOSSES AS DOUBLE) AS MWLOSSES
        FROM run
        QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, INTERCONNECTORID ORDER BY archive_month DESC) = 1
        ORDER BY SETTLEMENTDATE, INTERCONNECTORID
        """,
        [interval...],
    )
    # Prices stay on the pricing run (run 0) whatever the intervention run.
    prices = select(read_prices(db, interval), :SETTLEMENTDATE, :REGIONID, :RRP, :ROP)
    fcas_prices = select(read_fcas_prices(db, interval), :SETTLEMENTDATE, :REGIONID, :BIDTYPE, :RRP, :ROP)
    return (; dispatch, interconnectors, prices, fcas_prices)
end
