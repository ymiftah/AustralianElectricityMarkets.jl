"""
    read_mnsp_offers(db, date_range)

Reads the MNSP link offers named by `DISPATCH_MNSPBIDTRK` (dispatch run 1) for each interval of
`date_range`, joined to their `MNSP_DAYOFFER` price bands and `MNSP_BIDOFFERPERIOD` availability.
Intervals before 1 October 2021 are not supported.

# Arguments
- `db`: The database connection.
- `date_range`: Interval-ending timestamps; intervals `t` with `first(date_range) <= t < last(date_range)` are returned.

# Returns
A `DataFrame` with one row per `(INTERVAL_DATETIME, LINKID)`: `PARTICIPANTID`, `MAXAVAIL`,
`FIXEDLOAD` (`missing` when no fixed load), `RAMPUPRATE`, `BANDAVAIL1`-`BANDAVAIL10` and
`PRICEBAND1`-`PRICEBAND10`.

# Example
```julia
db = aem_connect()
offers = read_mnsp_offers(db, DateTime(2026, 6, 15, 12):Minute(5):DateTime(2026, 6, 15, 13))
```
"""
function read_mnsp_offers(db, date_range)
    # Interval t ending at `t` belongs to the trading day starting 04:00 of CAST(t - 5 min - 4 h); its
    # period is the number of five-minute steps since that 04:00.
    bid_window = (first(date_range) - Day(1), last(date_range) + Day(1))
    return _query(
        db,
        """
        WITH trk AS (
            SELECT SETTLEMENTDATE AS INTERVAL_DATETIME, LINKID, PARTICIPANTID, OFFERSETTLEMENTDATE,
                   OFFEREFFECTIVEDATE, OFFERVERSIONNO,
                   CAST(SETTLEMENTDATE - INTERVAL 5 MINUTE - INTERVAL 4 HOUR AS DATE) AS TRADINGDATE
            FROM $(read_hive(db, :DISPATCH_MNSPBIDTRK, date_range))
            WHERE RUNNO = 1 AND SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
        )
        SELECT trk.INTERVAL_DATETIME, trk.LINKID, trk.PARTICIPANTID, p.MAXAVAIL, p.FIXEDLOAD, p.RAMPUPRATE,
               o.PRICEBAND1, o.PRICEBAND2, o.PRICEBAND3, o.PRICEBAND4, o.PRICEBAND5,
               o.PRICEBAND6, o.PRICEBAND7, o.PRICEBAND8, o.PRICEBAND9, o.PRICEBAND10,
               p.BANDAVAIL1, p.BANDAVAIL2, p.BANDAVAIL3, p.BANDAVAIL4, p.BANDAVAIL5,
               p.BANDAVAIL6, p.BANDAVAIL7, p.BANDAVAIL8, p.BANDAVAIL9, p.BANDAVAIL10
        FROM trk
        INNER JOIN $(read_hive(db, :MNSP_DAYOFFER)) AS o
            ON o.SETTLEMENTDATE = trk.OFFERSETTLEMENTDATE AND o.LINKID = trk.LINKID
           AND o.PARTICIPANTID = trk.PARTICIPANTID AND o.OFFERDATE = trk.OFFEREFFECTIVEDATE
           AND o.VERSIONNO = trk.OFFERVERSIONNO
        INNER JOIN $(read_hive(db, :MNSP_BIDOFFERPERIOD, bid_window)) AS p
            ON p.TRADINGDATE = trk.TRADINGDATE AND p.LINKID = trk.LINKID
           AND p.OFFERDATETIME = trk.OFFEREFFECTIVEDATE
           AND p.PERIODID = date_diff('minute', CAST(trk.TRADINGDATE AS TIMESTAMP) + INTERVAL 4 HOUR, trk.INTERVAL_DATETIME) / 5
        ORDER BY trk.INTERVAL_DATETIME, trk.LINKID
        """,
        [first(date_range), last(date_range)],
    )
end


"""
    read_mnsp_links(db; as_of)

Reads the latest `MNSP_INTERCONNECTOR` version of each `LINKID` effective on or before `as_of`.
The result includes links that no longer offer; [`read_mnsp_offers`](@ref) names those that do.

# Arguments
- `db`: The database connection.
- `as_of`: A `Date` or `DateTime`.

# Returns
A `DataFrame` with one row per link: `LINKID`, `INTERCONNECTORID`, `FROMREGION`, `TOREGION`,
`FROM_REGION_TLF`, `TO_REGION_TLF`, `LHSFACTOR` and `MAXCAPACITY`. A link's flow runs from
`FROMREGION` to `TOREGION`.

# Example
```julia
db = aem_connect()
links = read_mnsp_links(db; as_of = DateTime(2026, 6, 15))
```
"""
function read_mnsp_links(db; as_of::Union{Date, DateTime})
    return _query(
        db,
        """
        SELECT LINKID, INTERCONNECTORID, FROMREGION, TOREGION, FROM_REGION_TLF, TO_REGION_TLF,
               LHSFACTOR, MAXCAPACITY
        FROM $(read_hive(db, :MNSP_INTERCONNECTOR))
        WHERE EFFECTIVEDATE <= ?
        QUALIFY row_number() OVER (PARTITION BY LINKID ORDER BY EFFECTIVEDATE DESC, VERSIONNO DESC) = 1
        ORDER BY INTERCONNECTORID, LINKID
        """,
        [as_of],
    )
end
