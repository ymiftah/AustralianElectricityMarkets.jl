function _load_httpfs!(conn::DuckDB.DB)
    # DuckDB.jl rejects multi-statement strings, so INSTALL and LOAD run separately.
    DuckDB.execute(conn, "INSTALL httpfs;")
    DuckDB.execute(conn, "LOAD httpfs;")
    return
end

"""
    aem_connect(config::HiveConfiguration = HiveConfiguration())

Open a DuckDB connection wrapped in an `AEMDB`. Loads the `httpfs` extension
when `config` points at a remote filesystem (S3, GS).
"""
function aem_connect(config::HiveConfiguration = HiveConfiguration())
    db = DuckDB.DB()
    islocal(config) || _load_httpfs!(db)
    return AEMDB(; db, config)
end

"""
    close(db::AEMDB)

Close the DuckDB connection of `db`. Closing an already closed `db` does nothing.

# Returns
`nothing`.
"""
function Base.close(db::AEMDB)
    DBInterface.close!(db.db)
    return
end

"""
    local_tmp_dir() -> String

Shared scratch directory, under the system tempdir, for DuckDB's spill files
and the pipeline's own downloaded/extracted files.
"""
function local_tmp_dir()
    dir = joinpath(tempdir(), "aem_nemweb")
    mkpath(dir)
    return dir
end


"""
    new_duckdb_connection(filesystem::String = "file") -> DuckDB.DB

Open a DuckDB connection with a memory limit that spills to disk. Loads the `httpfs`
extension when `filesystem` is remote (`"s3"`/`"gs"`).
"""
function new_duckdb_connection(filesystem::String = "file")
    conn = DuckDB.DB()
    islocal(filesystem) || _load_httpfs!(conn)
    DuckDB.execute(conn, "SET memory_limit='4GB'")
    DuckDB.execute(conn, "SET temp_directory='$(local_tmp_dir())'")
    return conn
end
