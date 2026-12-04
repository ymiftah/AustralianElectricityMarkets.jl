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
        oe_api_key = nothing,
        fetch = (overpass = _download_overpass, ga = _download_ga_layer,
                 facilities = _download_facilities, postcodes = _download_postcodes,
                 population = _download_population, rin = _download_rin,
                 places = _download_places, oe_facilities = _download_oe_facilities)) -> String

Download the OpenStreetMap (power features and place nodes), Geoscience Australia, OpenElectricity, ABS postcode area and census, and AER
Category Analysis RIN inputs into
`<hive_location>/GRID/<snapshot>/raw/` and build the grid cache from them. The snapshot is the
date of the first Overpass answer's `timestamp_osm_base`. With an `oe_api_key`, the
OpenElectricity facilities (with plant boundaries) come from its API; without one, or when that
download fails, from the published facility snapshot. Geoscience Australia, OpenElectricity and
the postcode areas, their census persons, the place nodes and the RIN responses are optional: a failed download is logged and the build
continues without it.

# Arguments
- `config`: cache configuration; must use the local filesystem.
- `states`: NEM states to query, the first one first.
- `force_new`: download and rebuild even when the snapshot database exists.
- `oe_api_key`: OpenElectricity API key, or `nothing` to use the published facility snapshot.
- `fetch`: downloaders, `overpass(state, dest)`, `ga(layer, dest)`, `facilities(dest)`,
  `postcodes(dest)`, `population(dest)`, `rin(dir)`, `places(dest)` and `oe_facilities(dest, api_key)`,
  the last five optional; injectable for tests.

# Returns
- `String`: path of the built database.
"""
function populate_grid(
        config::HiveConfiguration;
        states = NEM_STATES,
        force_new::Bool = false,
        oe_api_key::Union{Nothing, AbstractString} = nothing,
        fetch = (
            overpass = _download_overpass, ga = _download_ga_layer,
            facilities = _download_facilities, postcodes = _download_postcodes,
            population = _download_population, rin = _download_rin,
            places = _download_places, oe_facilities = _download_oe_facilities,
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
        from_api = false
        if !isnothing(oe_api_key) && hasproperty(fetch, :oe_facilities)
            try
                fetch.oe_facilities(joinpath(staging, "oe_facilities.json"), oe_api_key)
                from_api = true
            catch err
                err isa InterruptException && rethrow()
                @warn "OpenElectricity API facilities unavailable; using the published snapshot" exception = err
                rm(joinpath(staging, "oe_facilities.json"); force = true)
            end
        end
        from_api || try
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
        if hasproperty(fetch, :population)
            try
                fetch.population(joinpath(staging, "postcode_population.csv"))
            catch err
                err isa InterruptException && rethrow()
                @warn "ABS census persons unavailable; load participation falls back to transformer capacity" exception = err
                rm(joinpath(staging, "postcode_population.csv"); force = true)
            end
        end
        if hasproperty(fetch, :places)
            try
                fetch.places(joinpath(staging, "osm_places.json"))
            catch err
                err isa InterruptException && rethrow()
                @warn "OpenStreetMap place nodes unavailable; census persons sit at postcode centroids" exception = err
                rm(joinpath(staging, "osm_places.json"); force = true)
            end
        end
        if hasproperty(fetch, :rin)
            try
                fetch.rin(staging)
            catch err
                err isa InterruptException && rethrow()
                @warn "AER RIN responses unavailable; load participation uses census persons only" exception = err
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
(`osm_<STATE>.json`, `ga_<layer>.geojson`, `oe_facilities.json` or `facilities_nem.parquet`,
`postcodes.geojson`): write the raw tables, then the network, load participation, postcode and
facility boundary tables. The database is built beside its target and renamed into place.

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

const _OE_FACILITY_COLUMNS = (
    facility_code = "VARCHAR", unit_code = "VARCHAR", facility_name = "VARCHAR", fueltech = "VARCHAR",
    status = "VARCHAR", capacity_mw = "DOUBLE", lon = "DOUBLE", lat = "DOUBLE", osm_way_id = "VARCHAR",
    boundary = "VARCHAR",
)

"""
    _oe_api_facility_rows(path::AbstractString)::DataFrame

One row per unit of the OpenElectricity facilities answer at `path`, with its facility's
location, OpenStreetMap plant id and boundary (GeoJSON text). A facility without a location
point takes the centroid of its boundary; facilities with neither are left out.

# Arguments
- `path`: JSON file written by [`_download_oe_facilities`](@ref).

# Returns
- `DataFrame` with the columns of `OE_FACILITY`.
"""
function _oe_api_facility_rows(path::AbstractString)::DataFrame
    text(x) = isnothing(x) ? missing : string(x)
    number(x) = x isa Real ? Float64(x) : missing
    rows = DataFrame(
        [name => Vector{Union{Missing, type == "DOUBLE" ? Float64 : String}}() for (name, type) in pairs(_OE_FACILITY_COLUMNS)]
    )
    for facility in JSON3.read(read(path)).data
        location = get(facility, :location, nothing)
        lon, lat = missing, missing
        if !isnothing(location) && haskey(location, :lat)
            lon, lat = number(get(location, :lng, nothing)), number(location.lat)
        elseif !isnothing(location) && haskey(location, :coordinates)
            lon, lat = number(location.coordinates[1]), number(location.coordinates[2])
        end
        geometry = get(facility, :boundary, nothing)
        parts = isnothing(geometry) ? nothing : _geojson_parts(geometry)
        if (ismissing(lon) || ismissing(lat)) && !isnothing(parts) && !isempty(parts)
            _, lon, lat = _polygon_area_centroid(parts)
        end
        (ismissing(lon) || ismissing(lat)) && continue
        boundary = isnothing(parts) || isempty(parts) ? missing : JSON3.write(geometry)
        for unit in get(facility, :units, [])
            push!(
                rows, (
                    text(facility.code), text(unit.code), text(get(facility, :name, nothing)),
                    text(get(unit, :fueltech_id, nothing)), text(get(unit, :status_id, nothing)),
                    number(get(unit, :capacity_registered, nothing)), lon, lat,
                    text(get(facility, :osm_way_id, nothing)), boundary,
                ),
            )
        end
    end
    return rows
end

"""
    _write_oe_facility!(conn, raw_dir::AbstractString)

Create `OE_FACILITY` from the OpenElectricity API answer `oe_facilities.json` when present, else
from `facilities_nem.parquet` (`code`, `facility_code`, `name`, `fueltech_id`, `status_id`,
`capacity_registered`, `longitude`, `latitude`), keeping the units with a location. Only the API
answer carries `osm_way_id` and `boundary`. The table is empty when neither file is usable.
"""
function _write_oe_facility!(conn, raw_dir::AbstractString)
    api = joinpath(raw_dir, "oe_facilities.json")
    if isfile(api)
        columns = join(("$(n) $(t)" for (n, t) in pairs(_OE_FACILITY_COLUMNS)), ", ")
        DuckDB.execute(conn, "CREATE TABLE OE_FACILITY ($(columns))")
        DuckDB.register_data_frame(conn, _oe_api_facility_rows(api), "_oe_stage")
        try
            DuckDB.execute(conn, "INSERT INTO OE_FACILITY SELECT * FROM _oe_stage")
        finally
            DuckDB.unregister_table(conn, "_oe_stage")
        end
        return nothing
    end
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
                   longitude::DOUBLE AS lon, latitude::DOUBLE AS lat,
                   NULL::VARCHAR AS osm_way_id, NULL::VARCHAR AS boundary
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
                status VARCHAR, capacity_mw DOUBLE, lon DOUBLE, lat DOUBLE, osm_way_id VARCHAR,
                boundary VARCHAR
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
            build_postcode_buses!(db, raw_dir)
            build_dnsp_substations!(db, raw_dir)
            build_load_participation!(db)
            build_facility_buses!(db)
            _validate_grid_tables(conn, path)
        finally
            DuckDB.disconnect(conn)
        end
    finally
        DBInterface.close!(db)
    end
    return nothing
end
