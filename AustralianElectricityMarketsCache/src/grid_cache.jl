"Tables of the grid cache database, in build order."
const GRID_TABLES = (
    "GRID_METADATA",
    "OSM_LINE", "OSM_SUBSTATION", "OSM_PLANT",
    "GA_LINE", "GA_SUBSTATION", "GA_POWERSTATION", "OE_FACILITY",
    "NETWORK_SUBSTATION", "NETWORK_BUS", "NETWORK_LINE", "NETWORK_TRANSFORMER", "NETWORK_DCLINK",
    "NETWORK_BUILD_REPORT", "LOAD_PARTICIPATION", "POSTCODE_AREA", "POSTCODE_BUS", "FACILITY_BUS",
)

"""
    grid_root(config::HiveConfiguration)::String

Return the directory holding every grid cache snapshot, `<hive_location>/GRID`.

# Arguments
- `config::HiveConfiguration`: cache configuration; must use the local filesystem.

# Returns
- `String`: the directory path, which may not exist yet.
"""
function grid_root(config::HiveConfiguration)::String
    islocal(config) || throw(
        ArgumentError("the grid cache is a local DuckDB file; got filesystem = $(config.filesystem).")
    )
    return joinpath(config.hive_location, "GRID")
end

"""
    grid_snapshots(config::HiveConfiguration)::Vector{Date}

List the snapshot dates that have a built grid cache database, oldest first.

# Arguments
- `config::HiveConfiguration`: cache configuration; must use the local filesystem.

# Returns
- `Vector{Date}`: snapshot dates whose `grid.duckdb` exists.
"""
function grid_snapshots(config::HiveConfiguration)::Vector{Date}
    root = grid_root(config)
    isdir(root) || return Date[]
    snapshots = Date[]
    for entry in readdir(root)
        date = tryparse(Date, entry, dateformat"yyyy-mm-dd")
        isnothing(date) || !isfile(joinpath(root, entry, "grid.duckdb")) || push!(snapshots, date)
    end
    return sort!(snapshots)
end

"""
    grid_cache_path(config::HiveConfiguration; snapshot = nothing)::String

Return the path of the grid cache database, `<hive_location>/GRID/<snapshot>/grid.duckdb`.

Without `snapshot`, the latest built snapshot is used, and an `ArgumentError` is thrown when
none exists.

# Arguments
- `config::HiveConfiguration`: cache configuration; must use the local filesystem.
- `snapshot::Union{Nothing, Date}`: OpenStreetMap snapshot date of the database.

# Returns
- `String`: path of the database file.

# Examples
```julia
grid_cache_path(HiveConfiguration(; hive_location = "/tmp/x"); snapshot = Date(2026, 12, 3))
# "/tmp/x/GRID/2026-12-03/grid.duckdb"
```
"""
function grid_cache_path(config::HiveConfiguration; snapshot::Union{Nothing, Date} = nothing)::String
    if isnothing(snapshot)
        snapshots = grid_snapshots(config)
        isempty(snapshots) && throw(
            ArgumentError("no grid cache under $(grid_root(config)); run populate_grid first.")
        )
        snapshot = last(snapshots)
    end
    return joinpath(grid_root(config), Dates.format(snapshot, dateformat"yyyy-mm-dd"), "grid.duckdb")
end
