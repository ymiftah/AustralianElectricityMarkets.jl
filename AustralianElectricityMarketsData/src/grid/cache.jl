# ── Grid cache database ──────────────────────────────────────────────────────

const _GRID_CACHE_LAYOUT = 1
const _GA_LAYERS = (0, 1, 2)

"""
    grid_cache(config::HiveConfiguration; snapshot = nothing, read_only = true) -> AEMDB

Open the grid cache database that [`build_grid_cache`](@ref) creates.

# Arguments
- `config`: cache configuration.
- `snapshot`: snapshot date; the latest built snapshot when `nothing`.
- `read_only`: open without write access.

# Returns
- `AEMDB` wrapping the open database.
"""
function grid_cache(
        config::HiveConfiguration; snapshot::Union{Nothing, Date} = nothing, read_only::Bool = true,
    )::AEMDB
    path = grid_cache_path(config; snapshot)
    isfile(path) || throw(
        ArgumentError("grid cache not found at $path; run populate_grid first.")
    )
    db = DuckDB.DB(path; readonly = read_only)
    return AEMDB(; db, config)
end

"""
    populate_grid(config::HiveConfiguration; states = NEM_STATES, force_new = false,
        fetch = (overpass = _download_overpass, ga = _download_ga_layer,
                 facilities = _download_facilities, postcodes = _download_postcodes)) -> String

Download the OpenStreetMap, Geoscience Australia, OpenElectricity and ABS postcode inputs into
`<hive_location>/GRID/<snapshot>/raw/` and build the grid cache from them. The snapshot is the
date of the first Overpass answer's `timestamp_osm_base`. Geoscience Australia, OpenElectricity
and the postcode areas are optional: a failed download is logged and the build continues without it.

# Arguments
- `config`: cache configuration; must use the local filesystem.
- `states`: NEM states to query, the first one first.
- `force_new`: download and rebuild even when the snapshot database exists.
- `fetch`: downloaders, `overpass(state, dest)`, `ga(layer, dest)`, `facilities(dest)` and
  `postcodes(dest)`, the last optional;
  injectable for tests.

# Returns
- `String`: path of the built database.
"""
function populate_grid(
        config::HiveConfiguration;
        states = NEM_STATES,
        force_new::Bool = false,
        fetch = (
            overpass = _download_overpass, ga = _download_ga_layer,
            facilities = _download_facilities, postcodes = _download_postcodes,
        ),
    )::String
    root = AustralianElectricityMarketsCache.grid_root(config)
    mkpath(root)
    staging = mktempdir(root; prefix = "staging-")
    try
        osm_paths = Dict{String, String}()
        for state in states
            osm_paths[String(state)] = fetch.overpass(String(state), joinpath(staging, "osm_$(state).json"))
        end
        isempty(osm_paths) && throw(ArgumentError("states must not be empty"))
        snapshot = Date(_osm_timestamp(osm_paths[String(first(states))]))
        target = grid_cache_path(config; snapshot)
        if isfile(target) && !force_new
            return _checked_grid_cache(target)
        end
        try
            for layer in _GA_LAYERS
                fetch.ga(layer, joinpath(staging, "ga_$(layer).geojson"))
            end
        catch err
            err isa InterruptException && rethrow()
            @warn "Geoscience Australia layers unavailable; building without them" exception = err
            for layer in _GA_LAYERS
                rm(joinpath(staging, "ga_$(layer).geojson"); force = true)
            end
        end
        try
            fetch.facilities(joinpath(staging, "facilities_nem.parquet"))
        catch err
            err isa InterruptException && rethrow()
            @warn "OpenElectricity facilities unavailable; building without them" exception = err
            rm(joinpath(staging, "facilities_nem.parquet"); force = true)
        end
        if hasproperty(fetch, :postcodes)
            try
                fetch.postcodes(joinpath(staging, "postcodes.geojson"))
            catch err
                err isa InterruptException && rethrow()
                @warn "ABS postcode areas unavailable; building without them" exception = err
                rm(joinpath(staging, "postcodes.geojson"); force = true)
            end
        end
        raw_dir = joinpath(dirname(target), "raw")
        mkpath(dirname(target))
        rm(raw_dir; recursive = true, force = true)
        mv(staging, raw_dir)
        return build_grid_cache(config, raw_dir; snapshot, force_new = true)
    finally
        rm(staging; recursive = true, force = true)
    end
end

"""
    _osm_timestamp(path::AbstractString)::DateTime

`osm3s.timestamp_osm_base` of an Overpass answer.

# Arguments
- `path`: Overpass JSON file.

# Returns
- `DateTime`: the OpenStreetMap data timestamp.
"""
function _osm_timestamp(path::AbstractString)::DateTime
    document = JSON3.read(read(path))
    stamp = String(document.osm3s.timestamp_osm_base)
    return DateTime(rstrip(stamp, 'Z'), dateformat"yyyy-mm-ddTHH:MM:SS")
end

"""
    build_grid_cache(config::HiveConfiguration, raw_dir::AbstractString; snapshot::Date,
        min_voltage_kv = 66.0, force_new = false) -> String

Build the grid cache database of `snapshot` from the raw downloads in `raw_dir`
(`osm_<STATE>.json`, `ga_<layer>.geojson`, `facilities_nem.parquet`, `postcodes.geojson`): write
the raw tables, then the network, load participation and postcode tables. The database is built
beside its target and renamed into place.

# Arguments
- `config`: cache configuration; must use the local filesystem.
- `raw_dir`: directory holding the raw downloads; GA, facility and postcode files may be absent.
- `snapshot`: snapshot date naming the database.
- `min_voltage_kv`: lines below this voltage are left out of the network.
- `force_new`: rebuild even when the database exists.

# Returns
- `String`: path of the database.
"""
function build_grid_cache(
        config::HiveConfiguration, raw_dir::AbstractString;
        snapshot::Date, min_voltage_kv::Real = 66.0, force_new::Bool = false,
    )::String
    target = grid_cache_path(config; snapshot)
    mkpath(dirname(target))
    isfile(target) && !force_new && return _checked_grid_cache(target)
    isdir(raw_dir) || throw(ArgumentError("raw directory not found at $(raw_dir)"))
    building = target * ".building-" * string(time_ns())
    try
        _write_grid_cache(building, raw_dir; min_voltage_kv = Float64(min_voltage_kv))
        Base.Filesystem.rename(building, target)
    catch
        _remove_quietly(building)
        rethrow()
    end
    return target
end

"""
    _checked_grid_cache(target::AbstractString)::String

Return `target` after checking that it holds every table of `GRID_TABLES`.
"""
function _checked_grid_cache(target::AbstractString)::String
    db = DuckDB.DB(target; readonly = true)
    try
        conn = DuckDB.connect(db)
        try
            _validate_grid_tables(conn, target)
        finally
            DuckDB.disconnect(conn)
        end
    finally
        DBInterface.close!(db)
    end
    return String(target)
end

"""
    _validate_grid_tables(conn, path)

Throw an `ErrorException` naming the tables of `GRID_TABLES` missing from the database.
"""
function _validate_grid_tables(conn, path::AbstractString)
    result = DataFrame(
        DuckDB.execute(
            conn, "SELECT upper(table_name) AS name FROM information_schema.tables WHERE table_schema = 'main'"
        )
    )
    present = Set(String.(result.name))
    absent = String[t for t in AustralianElectricityMarketsCache.GRID_TABLES if !(t in present)]
    isempty(absent) || error("grid cache at $(path) lacks tables: $(join(absent, ", "))")
    return nothing
end

"""
    _write_grid_frame!(conn, frame::DataFrame, table::AbstractString)

Create `table` from `frame`, keeping list columns as DuckDB lists.
"""
function _write_grid_frame!(conn, frame::DataFrame, table::AbstractString)
    # DuckDB.jl cannot register list columns: ship them as '[a,b]' text and cast in SQL.
    staged = DataFrame()
    selects = String[]
    for name in names(frame)
        column = frame[!, name]
        if eltype(column) <: AbstractVector
            sql_type = eltype(eltype(column)) <: Integer ? "BIGINT[]" : "DOUBLE[]"
            staged[!, name] = String["[" * join(v, ",") * "]" for v in column]
            push!(selects, "CAST(\"$(name)\" AS $(sql_type)) AS \"$(name)\"")
        else
            staged[!, name] = column
            push!(selects, "\"$(name)\"")
        end
    end
    DuckDB.register_data_frame(conn, staged, "_grid_stage")
    try
        DuckDB.execute(conn, "CREATE TABLE $(table) AS SELECT $(join(selects, ", ")) FROM _grid_stage")
    finally
        DuckDB.unregister_table(conn, "_grid_stage")
    end
    return nothing
end

"""
    _write_oe_facility!(conn, raw_dir::AbstractString)

Create `OE_FACILITY` from `facilities_nem.parquet` (`code`, `facility_code`, `name`,
`fueltech_id`, `status_id`, `capacity_registered`, `longitude`, `latitude`), keeping the rows
with coordinates. The table is empty when the file is absent or lacks one of those columns.
"""
function _write_oe_facility!(conn, raw_dir::AbstractString)
    path = joinpath(raw_dir, "facilities_nem.parquet")
    required = (
        "code", "facility_code", "name", "fueltech_id", "status_id", "capacity_registered",
        "longitude", "latitude",
    )
    usable = false
    if isfile(path)
        quoted = replace(path, "'" => "''")
        described = DataFrame(DuckDB.execute(conn, "DESCRIBE SELECT * FROM read_parquet('$(quoted)')"))
        usable = all(c -> c in String.(described.column_name), required)
        usable || @warn "facilities_nem.parquet lacks expected columns; OE_FACILITY left empty"
    end
    if usable
        DuckDB.execute(
            conn,
            """
            CREATE TABLE OE_FACILITY AS
            SELECT facility_code::VARCHAR AS facility_code, code::VARCHAR AS unit_code,
                   name::VARCHAR AS facility_name, fueltech_id::VARCHAR AS fueltech,
                   status_id::VARCHAR AS status, capacity_registered::DOUBLE AS capacity_mw,
                   longitude::DOUBLE AS lon, latitude::DOUBLE AS lat
            FROM read_parquet('$(replace(path, "'" => "''"))')
            WHERE latitude IS NOT NULL AND longitude IS NOT NULL
            """,
        )
    else
        DuckDB.execute(
            conn,
            """
            CREATE TABLE OE_FACILITY (
                facility_code VARCHAR, unit_code VARCHAR, facility_name VARCHAR, fueltech VARCHAR,
                status VARCHAR, capacity_mw DOUBLE, lon DOUBLE, lat DOUBLE
            )
            """,
        )
    end
    return nothing
end

"""
    _write_grid_cache(path::AbstractString, raw_dir::AbstractString; min_voltage_kv)

Write the whole grid database at `path` and validate it.
"""
function _write_grid_cache(path::AbstractString, raw_dir::AbstractString; min_voltage_kv::Float64)
    osm_paths = Dict{String, String}()
    for state in NEM_STATES
        file = joinpath(raw_dir, "osm_$(state).json")
        isfile(file) && (osm_paths[state] = file)
    end
    isempty(osm_paths) && throw(ArgumentError("no osm_<STATE>.json files in $(raw_dir)"))
    ga_paths = Dict{Int, String}()
    for layer in _GA_LAYERS
        file = joinpath(raw_dir, "ga_$(layer).geojson")
        isfile(file) && (ga_paths[layer] = file)
    end
    osm = _osm_tables(osm_paths)
    ga = _ga_tables(ga_paths)
    stamps = [_osm_timestamp(p) for p in values(osm_paths)]
    db = DuckDB.DB(path)
    try
        conn = DuckDB.connect(db)
        try
            DuckDB.execute(conn, "SET threads = 2")
            DuckDB.execute(conn, "CREATE TABLE GRID_METADATA (key VARCHAR, value VARCHAR)")
            metadata = [
                "layout_version" => string(_GRID_CACHE_LAYOUT),
                "osm_snapshot" => Dates.format(minimum(stamps), dateformat"yyyy-mm-ddTHH:MM:SS") * "Z",
                "ga_fetched" => string(!isempty(ga_paths)),
                "min_voltage_kv" => string(min_voltage_kv),
                "built_at" => string(Dates.now()),
            ]
            for (key, value) in metadata
                DuckDB.execute(conn, "INSERT INTO GRID_METADATA VALUES (?, ?)", [key, value])
            end
            for tables in (osm, ga), name in keys(tables)
                _write_grid_frame!(conn, tables[name], String(name))
            end
            _write_oe_facility!(conn, raw_dir)
            build_network!(db; min_voltage_kv)
            build_load_participation!(db)
            build_postcode_buses!(db, raw_dir)
            _validate_grid_tables(conn, path)
        finally
            DuckDB.disconnect(conn)
        end
    finally
        DBInterface.close!(db)
    end
    return nothing
end
