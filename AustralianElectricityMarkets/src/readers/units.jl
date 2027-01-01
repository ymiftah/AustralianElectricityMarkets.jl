"""
    registered_duids(db, duids, date_range) -> Set{String}

The DUIDs of `duids` that `DUDETAILSUMMARY` (the archive of `date_range`) registers at some dispatch interval
of the half-open `date_range`, whose last interval is `last(date_range) - Minute(5)`.
"""
function registered_duids(db::AEMDB, duids, date_range)
    isempty(duids) && return Set{String}()
    as_of, through = DateTime(first(date_range)), DateTime(last(date_range)) - Minute(5)
    summary = _read_hive_snapshot(db, :DUDETAILSUMMARY, as_of, through)
    wanted = DataFrame(DUID = unique(String.(duids)))
    registered = _with_registered(db, wanted, "wanted_duids") do
        return _query(
            db,
            """
            SELECT DISTINCT DUID FROM $summary
            WHERE DUID IN (SELECT DUID FROM wanted_duids)
              AND START_DATE < ? AND (END_DATE IS NULL OR END_DATE >= ?)
            """,
            [through, as_of],
        )
    end
    return Set{String}(registered.DUID)
end


"""
    read_units(db, date_range)

Reads the commissioned units registered at any dispatch interval of `date_range`, one row per
`DUID` including scheduled loads. Each unit takes its earliest overlapping `DUDETAILSUMMARY` row
and the `DUDETAIL` version in force at the later of `first(date_range)` and that row's
`START_DATE`; units without a `GENUNITS` row have `missing` `CO2E_ENERGY_SOURCE` and
`CO2E_EMISSIONS_FACTOR`.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps; the last interval is
  `last(date_range) - Minute(5)`.

# Returns
A `DataFrame` with one row per commissioned `DUID`, including `CO2E_ENERGY_SOURCE`,
`CO2E_EMISSIONS_FACTOR`, `REGISTERED_FROM`, `REGISTERED_UNTIL` (`2999-12-31` while open), and
`CHANGES_IN_RANGE` (`true` when `REGIONID`, `DISPATCHTYPE`, or `SCHEDULE_TYPE` changes within the
range). Warns about units that change within the range and registered units omitted for lacking a
matching `DUDETAIL` or `COMMISSIONED` `STATIONOPERATINGSTATUS` row.

# Example
```julia
db = aem_connect()
units = read_units(db, DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2))
```
"""
function read_units(db, date_range)
    as_of, through = DateTime(first(date_range)), DateTime(last(date_range)) - Minute(5)
    # Every table is read from its archive of the range, never from one published after it.
    snapshot(table) = _read_hive_snapshot(db, table, as_of, through)
    dudetail = snapshot(:DUDETAIL)
    summary = snapshot(:DUDETAILSUMMARY)
    op_status_source = snapshot(:STATIONOPERATINGSTATUS)
    genunits_source = snapshot(:GENUNITS)
    dualloc_source = snapshot(:DUALLOC)
    units = _query(
        db,
        """
        WITH dudetail AS (
            SELECT * EXCLUDE (archive_month) FROM $dudetail
        ),
        -- The earliest registration row overlapping the range, with the span and changes over all of them.
        summary AS (
            SELECT * EXCLUDE (archive_month),
                   CAST(min(START_DATE) OVER (PARTITION BY DUID) AS TIMESTAMP) AS REGISTERED_FROM,
                   CAST(max(coalesce(END_DATE, TIMESTAMP '2999-12-31 00:00:00')) OVER (PARTITION BY DUID) AS TIMESTAMP) AS REGISTERED_UNTIL,
                   (
                       coalesce(min(REGIONID) OVER (PARTITION BY DUID) <> max(REGIONID) OVER (PARTITION BY DUID), false)
                       OR coalesce(min(DISPATCHTYPE) OVER (PARTITION BY DUID) <> max(DISPATCHTYPE) OVER (PARTITION BY DUID), false)
                       OR coalesce(min(SCHEDULE_TYPE) OVER (PARTITION BY DUID) <> max(SCHEDULE_TYPE) OVER (PARTITION BY DUID), false)
                   ) AS CHANGES_IN_RANGE
            FROM $summary
            WHERE START_DATE < ? AND (END_DATE IS NULL OR END_DATE >= ?)
            QUALIFY row_number() OVER (PARTITION BY DUID ORDER BY START_DATE ASC) = 1
        ),
        station_status AS (SELECT * FROM $op_status_source),
        commissioned_max AS (
            SELECT STATIONID, max(EFFECTIVEDATE) AS EFFECTIVEDATE, max(archive_month) AS archive_month
            FROM station_status
            WHERE STATUS = 'COMMISSIONED'
            GROUP BY STATIONID
        ),
        station_names AS (
            SELECT STATIONID, STATIONNAME, POSTCODE
            FROM $(snapshot(:STATION))
            QUALIFY row_number() OVER (PARTITION BY STATIONID ORDER BY archive_month DESC) = 1
        ),
        op_status AS (
            SELECT DISTINCT o.STATIONID, o.STATUS, s.STATIONNAME, s.POSTCODE
            FROM station_status o
            INNER JOIN commissioned_max m
              ON o.STATIONID = m.STATIONID AND o.EFFECTIVEDATE = m.EFFECTIVEDATE AND o.archive_month = m.archive_month
            LEFT JOIN station_names s ON o.STATIONID = s.STATIONID
        ),
        genunits_raw AS (
            SELECT GENSETID, first(CO2E_ENERGY_SOURCE) AS CO2E_ENERGY_SOURCE, first(CO2E_EMISSIONS_FACTOR) AS CO2E_EMISSIONS_FACTOR
            FROM $genunits_source
            GROUP BY GENSETID
        ),
        dualloc AS (
            SELECT DISTINCT GENSETID, DUID
            FROM $dualloc_source
        ),
        -- One row per DUID: DUALLOC lists legacy GENSETID-named DUIDs and multi-genset DUIDs.
        genunits AS (
            SELECT d.DUID, first(g.CO2E_ENERGY_SOURCE ORDER BY g.GENSETID) AS CO2E_ENERGY_SOURCE,
                   first(g.CO2E_EMISSIONS_FACTOR ORDER BY g.GENSETID) AS CO2E_EMISSIONS_FACTOR
            FROM genunits_raw g
            INNER JOIN dualloc d ON g.GENSETID = d.GENSETID
            GROUP BY d.DUID
        )
        SELECT dudetail.*, summary.* EXCLUDE (DUID), op_status.* EXCLUDE (STATIONID),
               genunits.CO2E_ENERGY_SOURCE, genunits.CO2E_EMISSIONS_FACTOR
        FROM dudetail
        LEFT JOIN genunits ON dudetail.DUID = genunits.DUID
        -- The DUDETAIL version in force at the later of the range start and the registration start.
        INNER JOIN summary ON dudetail.DUID = summary.DUID
            AND dudetail.EFFECTIVEDATE <= greatest(CAST(? AS TIMESTAMP), summary.START_DATE)
        INNER JOIN op_status ON summary.STATIONID = op_status.STATIONID
        WHERE op_status.STATUS = 'COMMISSIONED'
        QUALIFY row_number() OVER (PARTITION BY dudetail.DUID ORDER BY dudetail.EFFECTIVEDATE DESC, dudetail.VERSIONNO DESC) = 1
        ORDER BY dudetail.DUID
        """,
        [through, as_of, as_of],
    )
    changed = subset(units, :CHANGES_IN_RANGE).DUID
    isempty(changed) ||
        @warn "read_units: $(length(changed)) unit(s) change REGIONID/DISPATCHTYPE/SCHEDULE_TYPE inside [$as_of, $through]; the earliest registration row overlapping the range is used throughout" first_changed = first(changed, 5)
    registered = _query(
        db,
        """
        SELECT DISTINCT DUID FROM $summary
        WHERE START_DATE < ? AND (END_DATE IS NULL OR END_DATE >= ?)
        """,
        [through, as_of],
    )
    dropped = setdiff(registered.DUID, units.DUID)
    isempty(dropped) ||
        @warn "read_units: $(length(dropped)) unit(s) registered in [$as_of, $through] lack a matching DUDETAIL or COMMISSIONED STATIONOPERATINGSTATUS row and were omitted" first_dropped = first(dropped, 5)
    return units
end

"""
    _read_first_bidirectional_units(db) -> DataFrame

Reads the first bidirectional unit registered at each station and the storage data of its first `DUDETAIL` version, from
every cached archive of `DUDETAILSUMMARY` and `DUDETAIL`.

# Arguments
- `db`: an `AEMDB` connection.

# Returns
A `DataFrame` with one row per `STATIONID`: `STATIONID`, `DUID`, `MAXSTORAGECAPACITY`, `STORAGEIMPORTEFFICIENCYFACTOR` and
`STORAGEEXPORTEFFICIENCYFACTOR`.
"""
function _read_first_bidirectional_units(db)
    return _query(
        db,
        """
        SELECT s.STATIONID, d.DUID, d.MAXSTORAGECAPACITY, d.STORAGEIMPORTEFFICIENCYFACTOR, d.STORAGEEXPORTEFFICIENCYFACTOR
        FROM $(read_hive(db, :DUDETAIL)) AS d
        INNER JOIN (
            SELECT DISTINCT DUID, STATIONID FROM $(read_hive(db, :DUDETAILSUMMARY)) WHERE DISPATCHTYPE = 'BIDIRECTIONAL'
        ) AS s ON s.DUID = d.DUID
        QUALIFY row_number() OVER (PARTITION BY s.STATIONID ORDER BY d.EFFECTIVEDATE, d.VERSIONNO, d.archive_month DESC) = 1
        """,
    )
end
