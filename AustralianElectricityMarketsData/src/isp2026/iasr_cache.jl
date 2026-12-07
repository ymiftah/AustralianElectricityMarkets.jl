# PLEXOS line of the ISP model => IASR flow path(s) of the transfer capability table. A line with several flow
# paths is limited by their sum. Marinus is a future project with no existing IASR flow path.
const _IASR_LINE_FLOW_PATHS = [
    "CQ-NQ" => ["CQ-NQ"],
    "CQ-GG" => ["CQ-GG"],
    "SQ-CQ" => ["SQ-CQ"],
    "CNSW-NNSW" => ["CNSW-NNSW"],
    "SNSW-CNSW" => ["SNSW-CNSW"],
    "CSA-NSA" => ["CSA-NSA"],
    "SESA-CSA" => ["SESA-CSA"],
    "MEL-WNV" => ["MEL-WNV"],
    "SEV-MEL" => ["SEV-MEL"],
    "NSW1-QLD1" => ["NNSW-SQ"],
    "N-Q-MNSP1" => ["NNSW-SQ (Terranora)"],
    "VIC1-NSW1" => ["WNV-SNSW"],
    "V-SA" => ["WNV-SESA"],
    "V-S-MNSP1" => ["WNV-CSA (Murraylink)"],
    "T-V-MNSP1" => ["TAS-SEV"],
    "EnergyConnect" => ["SNSW-CSA"],
    "CNSW-SNW" => ["CNSW-SNW-NTH", "CNSW-SNW-STH"],
    "Marinus" => String[],
]

"""
    iasr_line_flow_paths() -> DataFrame

The map from PLEXOS line names of the ISP model to IASR flow paths that [`populate_iasr`](@ref) stores as
`iasr.line_flow_paths`.

# Returns
- `DataFrame` with columns `plexos_line` and `flow_path`, one row per pair; a line without an existing IASR flow
  path (Marinus) has no row.
"""
function iasr_line_flow_paths()::DataFrame
    pairs = [(line, path) for (line, paths) in _IASR_LINE_FLOW_PATHS for path in paths]
    return DataFrame(plexos_line = first.(pairs), flow_path = last.(pairs))
end

# Whether the ISP cache database at `path` has the IASR schema.
function _has_iasr_schema(path::AbstractString)::Bool
    db = DuckDB.DB(path; readonly = true)
    try
        found = DataFrame(
            DuckDB.execute(db, "SELECT count(*) AS n FROM information_schema.schemata WHERE schema_name = '$(ISP_IASR_SCHEMA)'")
        )
        return only(found.n) > 0
    finally
        DBInterface.close!(db)
    end
end

"""
    populate_iasr(config::HiveConfiguration, workbook_path::AbstractString; force_new = false) -> String

Read the four tables of the 2026 IASR workbook at `workbook_path` and store them in the ISP cache database as the
schema `iasr`: `transfer_capability`, `loss_equations`, `flow_paths`, `reference_nodes` (see
[`read_iasr_transfer_capability`](@ref) and its siblings) and `line_flow_paths`, the map from PLEXOS line names
to IASR flow paths ([`iasr_line_flow_paths`](@ref)). A row of `cache_meta.iasr_source` records the workbook file
name, its SHA-256 and the load time. The schema is written in one transaction, so a failure leaves the database
unchanged. Rebuilding the cache with [`build_isp_cache`](@ref)`(...; force_new = true)` drops the schema.

Idempotent: when the cache already holds the schema the call returns without reading the workbook, unless
`force_new` is `true`, which replaces the schema.

# Arguments
- `config`: cache configuration; the ISP cache must exist (see [`populate_isp`](@ref)).
- `workbook_path`: path of the IASR workbook (`.xlsm`).
- `force_new`: replace an existing `iasr` schema.

# Returns
- `String`: path of the ISP cache database.
"""
function populate_iasr(config::HiveConfiguration, workbook_path::AbstractString; force_new::Bool = false)::String
    target = isp_cache_path(config)
    isfile(target) || throw(ArgumentError("ISP cache not found at $target; run populate_isp first."))
    _checked_isp_cache(target)
    !force_new && _has_iasr_schema(target) && return target
    tables = (
        transfer_capability = read_iasr_transfer_capability(workbook_path),
        loss_equations = read_iasr_loss_equations(workbook_path),
        flow_paths = read_iasr_flow_paths(workbook_path),
        reference_nodes = read_iasr_reference_nodes(workbook_path),
        line_flow_paths = iasr_line_flow_paths(),
    )
    sha = open(io -> bytes2hex(sha256(io)), workbook_path)
    db = DuckDB.DB(target)
    try
        DuckDB.execute(db, "BEGIN TRANSACTION")
        try
            DuckDB.execute(db, "DROP SCHEMA IF EXISTS $(ISP_IASR_SCHEMA) CASCADE")
            DuckDB.execute(db, "CREATE SCHEMA $(ISP_IASR_SCHEMA)")
            for (name, frame) in pairs(tables)
                DuckDB.register_data_frame(db, frame, "_iasr_stage")
                DuckDB.execute(db, "CREATE TABLE $(ISP_IASR_SCHEMA).$name AS SELECT * FROM _iasr_stage")
                DuckDB.unregister_table(db, "_iasr_stage")
            end
            DuckDB.execute(
                db, "CREATE TABLE IF NOT EXISTS cache_meta.iasr_source (workbook VARCHAR, sha256 VARCHAR, loaded_at TIMESTAMP)"
            )
            DuckDB.execute(db, "DELETE FROM cache_meta.iasr_source")
            DuckDB.execute(db, "INSERT INTO cache_meta.iasr_source VALUES (?, ?, now())", [basename(workbook_path), sha])
            DuckDB.execute(db, "COMMIT")
        catch
            DuckDB.execute(db, "ROLLBACK")
            rethrow()
        end
    finally
        DBInterface.close!(db)
    end
    return target
end
