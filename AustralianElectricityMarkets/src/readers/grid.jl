# Runs `sql` on the grid cache database of `snapshot`, opened read-only and closed afterwards.
function _grid_query(db::AEMDB, sql::AbstractString, snapshot)
    path = grid_cache_path(db.config; snapshot)
    isfile(path) || throw(ArgumentError("no grid cache database at $path; run populate_grid first."))
    grid = DuckDB.DB(path; readonly = true)
    try
        return _widen_integers!(DataFrame(DuckDB.execute(grid, sql)))
    finally
        DuckDB.close(grid)
    end
end

# DuckDB INTEGER columns read back as Int32; PowerSystems looks buses up by Int (Int64).
function _widen_integers!(df::DataFrame)::DataFrame
    for name in names(df)
        column = df[!, name]
        T = nonmissingtype(eltype(column))
        (T <: Integer && T !== Bool && T !== Int) || continue
        df[!, name] = Missing <: eltype(column) ? Vector{Union{Int, Missing}}(column) : Vector{Int}(column)
    end
    return df
end

const _GRID_READER_ARGUMENTS = """
# Arguments
- `db::AEMDB`: an `AEMDB` connection; the grid cache is looked up under its `hive_location`.
- `snapshot::Union{Nothing, Date}`: grid cache snapshot date; the latest one when `nothing`.
"""

"""
    read_grid_buses(db::AEMDB; snapshot = nothing)::DataFrame

Reads `NETWORK_BUS` of the grid cache, ordered by `bus_id`.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `bus_id`, `bus_name`, `substation_id`, `voltage_kv`, `lon`, `lat`, `state`, `region`
and `synchronous_area`.
"""
function read_grid_buses(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM NETWORK_BUS ORDER BY bus_id", snapshot)
end

"""
    read_grid_substations(db::AEMDB; snapshot = nothing)::DataFrame

Reads `NETWORK_SUBSTATION` of the grid cache, ordered by `substation_id`.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `substation_id`, `name`, `osm_feature_id`, `ga_guid`, `lon`, `lat`, `state`,
`region` and `kind`.
"""
function read_grid_substations(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM NETWORK_SUBSTATION ORDER BY substation_id", snapshot)
end

"""
    read_grid_lines(db::AEMDB; snapshot = nothing)::DataFrame

Reads `NETWORK_LINE` of the grid cache, ordered by `line_id`.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `line_id`, `name`, `from_bus`, `to_bus`, `voltage_kv`, `length_km`, `circuits`,
`is_cable`, per-unit `r_pu`, `x_pu` and `b_pu` of the whole branch, `rating_mva`, the source columns and, in
caches built with the in-service dates, `in_service_from` (`Date`, `missing` for a line always in service).
"""
function read_grid_lines(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM NETWORK_LINE ORDER BY line_id", snapshot)
end

"""
    read_grid_transformers(db::AEMDB; snapshot = nothing)::DataFrame

Reads `NETWORK_TRANSFORMER` of the grid cache, ordered by `transformer_id`.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `transformer_id`, `from_bus` (higher voltage), `to_bus`, `primary_kv`,
`secondary_kv`, `r_pu`, `x_pu`, `rating_mva` and `source`.
"""
function read_grid_transformers(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM NETWORK_TRANSFORMER ORDER BY transformer_id", snapshot)
end

"""
    read_grid_dclinks(db::AEMDB; snapshot = nothing)::DataFrame

Reads `NETWORK_DCLINK` of the grid cache, ordered by `dclink_id`.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `dclink_id`, `name`, `from_bus`, `to_bus`, `voltage_kv`, `length_km`,
`interconnector_id` (`missing` if unknown), a placeholder `rating_mw` and `osm_ids`.
"""
function read_grid_dclinks(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM NETWORK_DCLINK ORDER BY dclink_id", snapshot)
end

"""
    read_load_participation(db::AEMDB; snapshot = nothing)::DataFrame

Reads `LOAD_PARTICIPATION` of the grid cache: the share of each region's demand at each bus.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `bus_id`, `region`, `weight` (summing to one per region) and `method`.
"""
function read_load_participation(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM LOAD_PARTICIPATION ORDER BY region, bus_id", snapshot)
end

"""
    read_grid_facilities(db::AEMDB; snapshot = nothing)::DataFrame

Reads `OE_FACILITY` of the grid cache: OpenElectricity units with coordinates.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `facility_code`, `unit_code` (the DUID), `facility_name`, `fueltech`, `status`,
`capacity_mw`, `lon`, `lat`, and, in caches built from the OpenElectricity API, `osm_way_id` and
`boundary` (GeoJSON text, missing without one).
"""
function read_grid_facilities(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    return _grid_query(db, "SELECT * FROM OE_FACILITY ORDER BY unit_code", snapshot)
end

"""
    _read_grid_postcode_buses(db::AEMDB; snapshot = nothing)::DataFrame

Reads `POSTCODE_BUS` of the grid cache: the buses within 15 km of each ABS postcode area of the NEM
states, with their distance to the area. A grid cache built before postcode areas were added reads
back empty.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `postcode` (four-digit string), `bus_id` and `distance_km` (zero inside the area).
"""
function _read_grid_postcode_buses(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    _has_grid_table(db, "POSTCODE_BUS", snapshot) ||
        return DataFrame(postcode = String[], bus_id = Int[], distance_km = Float64[])
    return _grid_query(db, "SELECT * FROM POSTCODE_BUS ORDER BY postcode, distance_km, bus_id", snapshot)
end

"""
    _read_grid_facility_buses(db::AEMDB; snapshot = nothing)::DataFrame

Reads `FACILITY_BUS` of the grid cache: the buses within 15 km of each OpenElectricity facility's
OpenStreetMap plant boundary, with their distance to it. Facilities without a boundary, and grid
caches built before boundaries were added, have no rows.

$_GRID_READER_ARGUMENTS
# Returns
A `DataFrame` with `facility_code`, `bus_id` and `distance_km` (zero inside the boundary).
"""
function _read_grid_facility_buses(db::AEMDB; snapshot::Union{Nothing, Date} = nothing)::DataFrame
    _has_grid_table(db, "FACILITY_BUS", snapshot) ||
        return DataFrame(facility_code = String[], bus_id = Int[], distance_km = Float64[])
    return _grid_query(db, "SELECT * FROM FACILITY_BUS ORDER BY facility_code, distance_km, bus_id", snapshot)
end

# Whether the grid cache of `snapshot` holds `table`.
function _has_grid_table(db::AEMDB, table::AbstractString, snapshot)::Bool
    sql = "SELECT table_name FROM information_schema.tables WHERE upper(table_name) = '$(uppercase(table))'"
    return !isempty(_grid_query(db, sql, snapshot))
end
