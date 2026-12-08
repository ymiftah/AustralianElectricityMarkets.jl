# ── In-service dates of grid lines ───────────────────────────────────────────────────────────
#
# The grid is one snapshot, so a line that entered service after a date a user replays would otherwise be
# in the network for it. The reviewed `line_in_service.csv` dates the lines that entered service recently; the
# build writes the date to `NETWORK_LINE.in_service_from`, NULL for a line always in service. The reviewed
# `transformer_open.csv` and `line_open.csv` likewise remove the transformers and lines that run normally open, and the
# reviewed `bus_split.csv` splits a bus that OSM merges into one substation but AEMO lists as two separate buses.

"Reviewed in-service dates of grid lines: `grid_from`, `grid_to`, `voltage_kv`, `in_service_from` and a cited `note`."
const _LINE_IN_SERVICE_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "line_in_service.csv")

"""
    _apply_line_in_service!(con, path = _LINE_IN_SERVICE_CSV) -> Int

Set `NETWORK_LINE.in_service_from` from the reviewed CSV `path`: every grid line between the two substations
`grid_from` and `grid_to` (either direction) at `voltage_kv` takes the row's date, and every other line gets NULL.
Rows with no such line are skipped; two metrics of `NETWORK_BUILD_REPORT` count the lines dated and the rows skipped.
A repeat call recomputes the column and replaces the metrics.

# Arguments
- `con`: open DuckDB database holding `NETWORK_LINE`, `NETWORK_BUS` and `NETWORK_BUILD_REPORT`.
- `path`: CSV of reviewed dates; nothing is dated when the file is absent.

# Returns
- `Int`: the number of lines dated.
"""
function _apply_line_in_service!(con::DuckDB.DB, path::AbstractString = _LINE_IN_SERVICE_CSV)::Int
    DuckDB.execute(con, "UPDATE NETWORK_LINE SET in_service_from = NULL")
    count_dated() = only(DataFrame(DuckDB.execute(con, "SELECT count(*) AS n FROM NETWORK_LINE WHERE in_service_from IS NOT NULL")).n)
    skipped = 0
    if isfile(path)
        quoted = replace(path, "'" => "''")
        rows = DataFrame(
            DuckDB.execute(
                con,
                "SELECT grid_from::VARCHAR AS a, grid_to::VARCHAR AS b, voltage_kv::DOUBLE AS kv, " *
                    "in_service_from::VARCHAR AS d FROM read_csv('$(quoted)', header = true, all_varchar = true)",
            ),
        )
        for r in eachrow(rows)
            before = count_dated()
            DuckDB.execute(
                con,
                """UPDATE NETWORK_LINE SET in_service_from = CAST(? AS DATE) WHERE voltage_kv = ? AND line_id IN (
                SELECT l.line_id FROM NETWORK_LINE l
                JOIN NETWORK_BUS f ON f.bus_id = l.from_bus JOIN NETWORK_BUS t ON t.bus_id = l.to_bus
                WHERE (f.substation_id = ? AND t.substation_id = ?) OR (f.substation_id = ? AND t.substation_id = ?))""",
                [r.d, r.kv, r.a, r.b, r.b, r.a],
            )
            count_dated() > before || (skipped += 1)
        end
    end
    dated = count_dated()
    DuckDB.execute(con, "DELETE FROM NETWORK_BUILD_REPORT WHERE metric IN ('lines_with_in_service_date', 'in_service_rows_skipped')")
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('lines_with_in_service_date', ?, 'grid lines dated by the reviewed line_in_service.csv')", [Float64(dated)],
    )
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('in_service_rows_skipped', ?, 'reviewed in-service rows with no grid line between the substations at the voltage')", [Float64(skipped)],
    )
    return dated
end

"Reviewed normally open transformers: `grid_substation`, `primary_kv`, `secondary_kv` and a cited `note`."
const _TRANSFORMER_OPEN_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "transformer_open.csv")

"""
    _apply_transformer_open!(con, path = _TRANSFORMER_OPEN_CSV) -> Int

Delete from `NETWORK_TRANSFORMER` the transformers of the reviewed CSV `path`: those whose two buses both belong to the
substation `grid_substation` and whose `primary_kv` and `secondary_kv` match the row. A row counts as open when the
substation has buses at both voltages and no transformer between them remains, and as skipped otherwise. Two metrics of
`NETWORK_BUILD_REPORT` count the rows open and skipped. A repeat call deletes nothing more, returns the same count and
replaces the metrics.

# Arguments
- `con`: open DuckDB database holding `NETWORK_TRANSFORMER`, `NETWORK_BUS` and `NETWORK_BUILD_REPORT`.
- `path`: CSV of reviewed rows; nothing is opened when the file is absent.

# Returns
- `Int`: the number of rows whose transformer tie is open.
"""
function _apply_transformer_open!(con::DuckDB.DB, path::AbstractString = _TRANSFORMER_OPEN_CSV)::Int
    opened = 0
    skipped = 0
    if isfile(path)
        quoted = replace(path, "'" => "''")
        rows = DataFrame(
            DuckDB.execute(
                con,
                "SELECT grid_substation::VARCHAR AS s, primary_kv::DOUBLE AS p, secondary_kv::DOUBLE AS q " *
                    "FROM read_csv('$(quoted)', header = true, all_varchar = true)",
            ),
        )
        for r in eachrow(rows)
            DuckDB.execute(
                con,
                """DELETE FROM NETWORK_TRANSFORMER WHERE primary_kv = ? AND secondary_kv = ? AND transformer_id IN (
                SELECT x.transformer_id FROM NETWORK_TRANSFORMER x
                JOIN NETWORK_BUS f ON f.bus_id = x.from_bus JOIN NETWORK_BUS t ON t.bus_id = x.to_bus
                WHERE f.substation_id = ? AND t.substation_id = ?)""",
                [r.p, r.q, r.s, r.s],
            )
            buses = only(
                DataFrame(
                    DuckDB.execute(
                        con, "SELECT count(DISTINCT voltage_kv) AS n FROM NETWORK_BUS WHERE substation_id = ? AND voltage_kv IN (?, ?)", [r.s, r.p, r.q],
                    ),
                ).n,
            )
            left = only(
                DataFrame(
                    DuckDB.execute(
                        con,
                        """SELECT count(*) AS n FROM NETWORK_TRANSFORMER x
                        JOIN NETWORK_BUS f ON f.bus_id = x.from_bus JOIN NETWORK_BUS t ON t.bus_id = x.to_bus
                        WHERE x.primary_kv = ? AND x.secondary_kv = ? AND f.substation_id = ? AND t.substation_id = ?""",
                        [r.p, r.q, r.s, r.s],
                    ),
                ).n,
            )
            buses == 2 && left == 0 ? (opened += 1) : (skipped += 1)
        end
    end
    DuckDB.execute(con, "DELETE FROM NETWORK_BUILD_REPORT WHERE metric IN ('transformers_open', 'transformer_open_rows_skipped')")
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('transformers_open', ?, 'substation voltage ties opened by the reviewed transformer_open.csv')", [Float64(opened)],
    )
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('transformer_open_rows_skipped', ?, 'reviewed transformer_open rows whose substation lacks a bus at one of the voltages')", [Float64(skipped)],
    )
    return opened
end

"Reviewed bus splits: `grid_substation`, `voltage_kv`, `secondary_kv`, `grid_to` (the substation the line runs to) and a cited `note`."
const _BUS_SPLIT_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "bus_split.csv")

"""
    _apply_bus_split!(con, path = _BUS_SPLIT_CSV) -> Int

Split a bus of `NETWORK_BUS` per the reviewed CSV `path`, for a substation that OSM draws as one but AEMO lists as two
separate buses. For each row, the bus of `grid_substation` at `voltage_kv` gets a twin named `<bus_name>_split`; the
transformers between `voltage_kv` and `secondary_kv` in that substation move to the twin, and a copy of the single grid
line between `grid_substation` and `grid_to` at `voltage_kv` is added from the bus of `grid_to` to the twin, as one
circuit with per-circuit impedance and rating. A row is skipped, and counted in `NETWORK_BUILD_REPORT`, unless both
buses are unique, a matching transformer exists and exactly one line joins the substations. A repeat call changes
nothing, returns the same count and replaces the metrics.

# Arguments
- `con`: open DuckDB database holding `NETWORK_BUS`, `NETWORK_LINE`, `NETWORK_TRANSFORMER` and `NETWORK_BUILD_REPORT`.
- `path`: CSV of reviewed rows; nothing is split when the file is absent.

# Returns
- `Int`: the number of rows whose bus is split.
"""
function _apply_bus_split!(con::DuckDB.DB, path::AbstractString = _BUS_SPLIT_CSV)::Int
    query(sql, params = []) = DataFrame(DuckDB.execute(con, sql, params))
    applied = 0
    skipped = 0
    if isfile(path)
        quoted = replace(path, "'" => "''")
        rows = query(
            "SELECT grid_substation::VARCHAR AS s, voltage_kv::DOUBLE AS p, secondary_kv::DOUBLE AS q, grid_to::VARCHAR AS t " *
                "FROM read_csv('$(quoted)', header = true, all_varchar = true)",
        )
        bus_of = "SELECT bus_id, bus_name FROM NETWORK_BUS WHERE substation_id = ? AND voltage_kv = ? AND NOT ends_with(bus_name, '_split')"
        for r in eachrow(rows)
            b = query(bus_of, [r.s, r.p])
            t = query(bus_of, [r.t, r.p])
            if nrow(b) != 1 || nrow(t) != 1
                skipped += 1
                continue
            end
            bus, tbus = only(b.bus_id), only(t.bus_id)
            split_name = only(b.bus_name) * "_split"
            if only(query("SELECT count(*) AS n FROM NETWORK_BUS WHERE bus_name = ?", [split_name]).n) > 0
                applied += 1
                continue
            end
            transformers = query(
                """SELECT x.transformer_id FROM NETWORK_TRANSFORMER x
                WHERE x.primary_kv = ? AND x.secondary_kv = ? AND (
                    (x.from_bus = ? AND x.to_bus IN (SELECT bus_id FROM NETWORK_BUS WHERE substation_id = ? AND voltage_kv = ?)) OR
                    (x.to_bus = ? AND x.from_bus IN (SELECT bus_id FROM NETWORK_BUS WHERE substation_id = ? AND voltage_kv = ?)))""",
                [r.p, r.q, bus, r.s, r.q, bus, r.s, r.q],
            )
            lines = query(
                """SELECT l.line_id FROM NETWORK_LINE l
                JOIN NETWORK_BUS f ON f.bus_id = l.from_bus JOIN NETWORK_BUS e ON e.bus_id = l.to_bus
                WHERE l.voltage_kv = ? AND ((f.substation_id = ? AND e.substation_id = ?) OR (f.substation_id = ? AND e.substation_id = ?))""",
                [r.p, r.s, r.t, r.t, r.s],
            )
            if nrow(transformers) == 0 || nrow(lines) != 1
                skipped += 1
                continue
            end
            new_bus = only(query("SELECT max(bus_id) + 1 AS n FROM NETWORK_BUS").n)
            new_line = "L" * string(only(query("SELECT max(try_cast(substr(line_id, 2) AS BIGINT)) + 1 AS n FROM NETWORK_LINE").n))
            DuckDB.execute(
                con, "INSERT INTO NETWORK_BUS SELECT * REPLACE (CAST(? AS INTEGER) AS bus_id, ? AS bus_name) FROM NETWORK_BUS WHERE bus_id = ?",
                [new_bus, split_name, bus],
            )
            for id in transformers.transformer_id
                DuckDB.execute(
                    con,
                    "UPDATE NETWORK_TRANSFORMER SET from_bus = CASE WHEN from_bus = ? THEN ? ELSE from_bus END, " *
                        "to_bus = CASE WHEN to_bus = ? THEN ? ELSE to_bus END WHERE transformer_id = ?",
                    [bus, new_bus, bus, new_bus, id],
                )
            end
            DuckDB.execute(
                con,
                """INSERT INTO NETWORK_LINE SELECT * REPLACE (
                ? AS line_id, coalesce(name, line_id) || ' (split)' AS name, CAST(? AS INTEGER) AS from_bus, CAST(? AS INTEGER) AS to_bus,
                1 AS circuits, r_pu * circuits AS r_pu, x_pu * circuits AS x_pu, b_pu / circuits AS b_pu,
                rating_mva / circuits AS rating_mva, 'AEMO' AS circuits_source) FROM NETWORK_LINE WHERE line_id = ?""",
                [new_line, tbus, new_bus, only(lines.line_id)],
            )
            applied += 1
        end
    end
    DuckDB.execute(con, "DELETE FROM NETWORK_BUILD_REPORT WHERE metric IN ('bus_splits', 'bus_split_rows_skipped')")
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('bus_splits', ?, 'substation buses split by the reviewed bus_split.csv')", [Float64(applied)],
    )
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('bus_split_rows_skipped', ?, 'reviewed bus_split rows without a unique bus pair, a transformer or a single line')", [Float64(skipped)],
    )
    return applied
end

"Reviewed normally open lines: `grid_from`, `grid_to`, `voltage_kv` and a cited `note`."
const _LINE_OPEN_CSV = joinpath(@__DIR__, "..", "..", "data", "grid", "line_open.csv")

"""
    _apply_line_open!(con, path = _LINE_OPEN_CSV) -> Int

Delete from `NETWORK_LINE` the lines of the reviewed CSV `path`: every line between the substations `grid_from` and
`grid_to` (either direction) at `voltage_kv`. A row counts as open when both substations have a bus at the voltage
and no line between them remains, and as skipped otherwise. Two metrics of `NETWORK_BUILD_REPORT` count the rows open
and skipped. A repeat call deletes nothing more, returns the same count and replaces the metrics.

# Arguments
- `con`: open DuckDB database holding `NETWORK_LINE`, `NETWORK_BUS` and `NETWORK_BUILD_REPORT`.
- `path`: CSV of reviewed rows; nothing is opened when the file is absent.

# Returns
- `Int`: the number of rows whose line is open.
"""
function _apply_line_open!(con::DuckDB.DB, path::AbstractString = _LINE_OPEN_CSV)::Int
    query(sql, params = []) = DataFrame(DuckDB.execute(con, sql, params))
    between = """FROM NETWORK_LINE l JOIN NETWORK_BUS f ON f.bus_id = l.from_bus JOIN NETWORK_BUS t ON t.bus_id = l.to_bus
    WHERE l.voltage_kv = ? AND ((f.substation_id = ? AND t.substation_id = ?) OR (f.substation_id = ? AND t.substation_id = ?))"""
    opened = 0
    skipped = 0
    if isfile(path)
        quoted = replace(path, "'" => "''")
        rows = query(
            "SELECT grid_from::VARCHAR AS a, grid_to::VARCHAR AS b, voltage_kv::DOUBLE AS kv " *
                "FROM read_csv('$(quoted)', header = true, all_varchar = true)",
        )
        for r in eachrow(rows)
            params = [r.kv, r.a, r.b, r.b, r.a]
            DuckDB.execute(con, "DELETE FROM NETWORK_LINE WHERE line_id IN (SELECT l.line_id $(between))", params)
            ends = only(query("SELECT count(DISTINCT substation_id) AS n FROM NETWORK_BUS WHERE voltage_kv = ? AND substation_id IN (?, ?)", [r.kv, r.a, r.b]).n)
            left = only(query("SELECT count(*) AS n $(between)", params).n)
            ends == 2 && left == 0 ? (opened += 1) : (skipped += 1)
        end
    end
    DuckDB.execute(con, "DELETE FROM NETWORK_BUILD_REPORT WHERE metric IN ('lines_open', 'line_open_rows_skipped')")
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('lines_open', ?, 'substation pairs whose lines the reviewed line_open.csv opened')", [Float64(opened)],
    )
    DuckDB.execute(
        con, "INSERT INTO NETWORK_BUILD_REPORT VALUES ('line_open_rows_skipped', ?, 'reviewed line_open rows whose substations lack a bus at the voltage')", [Float64(skipped)],
    )
    return opened
end
