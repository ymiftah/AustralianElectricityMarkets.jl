# ── In-service dates of grid lines ───────────────────────────────────────────────────────────
#
# The grid is one snapshot, so a line that entered service after a date a user replays would otherwise be
# in the network for it. The reviewed `line_in_service.csv` dates the lines that entered service recently; the
# build writes the date to `NETWORK_LINE.in_service_from`, NULL for a line always in service.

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
