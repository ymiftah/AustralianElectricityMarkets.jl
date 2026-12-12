"""
    read_hive(db::AEMDB, table_name::Symbol)

Builds the SQL `read_parquet(...)` source fragment for a hive-partitioned parquet dataset, for use
as a `FROM` source in a larger query. Partitions written before a column was added read back
`NULL` for it.

# Arguments
- `db::AEMDB`: The database connection wrapper to use.
- `table_name::Symbol`: The name of the table to read.

# Returns
A `String` SQL fragment.
"""
function read_hive(
        db::AEMDB,
        table_name::Symbol,
    )
    hive_root = parse_hive_root(db.config)
    path = sql_quote("$hive_root/$table_name/**/*.parquet")
    return "read_parquet($path, hive_partitioning=true, union_by_name=true)"
end


const _ARCHIVE_MONTH_LABEL_PATTERN = r"^archive_month=(\d{4}-\d{2})"


# All cached `(file, yyyy-mm)` pairs of `table_name` whose `archive_month` label is in `wanted`.
# On a local cache, reads only the matching partition directories instead of globbing the whole archive.
function _hive_partition_files(db::AEMDB, table_name::Symbol, wanted::Set{String})
    hive_root = parse_hive_root(db.config)
    matches = Tuple{String, String}[]
    if islocal(db.config)
        table_dir = joinpath(hive_root, String(table_name))
        isdir(table_dir) || return matches
        for entry in readdir(table_dir)
            m = match(_ARCHIVE_MONTH_LABEL_PATTERN, entry)
            (isnothing(m) || !(m.captures[1] in wanted)) && continue
            part_dir = joinpath(table_dir, entry)
            isdir(part_dir) || continue
            label = m.captures[1]
            for file in readdir(part_dir)
                endswith(file, ".parquet") && push!(matches, (joinpath(part_dir, file), label))
            end
        end
        return matches
    end
    path = sql_quote("$hive_root/$table_name/**/*.parquet")
    for file in _query(db, "SELECT file FROM glob($path)").file
        m = match(_ARCHIVE_MONTH_LABEL_PATTERN, basename(dirname(file)))
        (isnothing(m) || !(m.captures[1] in wanted)) && continue
        push!(matches, (String(file), m.captures[1]))
    end
    return matches
end


# Formats a non-empty list of parquet paths as a DuckDB `read_parquet([...])` fragment.
function _read_parquet_list(files::Vector{String})
    list = join((sql_quote(f) for f in sort!(files)), ", ")
    return "read_parquet([$list], hive_partitioning=true, union_by_name=true)"
end


function _missing_partition_error(table_name::Symbol, months, labels)
    return ArgumentError(
        "$table_name has no cached partition for $(join(labels, ", ")): run " *
            "`populate(db, :$table_name, $(first(months)), $(Dates.lastdayofmonth(last(months))))` first.",
    )
end


# The cached parquet files of `table_name` whose `archive_month` is read by `read_hive(db, table_name, date_range)`,
# with the months and their `yyyy-mm` labels.
function _hive_range_files(db::AEMDB, table_name::Symbol, date_range)
    months = Dates.firstdayofmonth(Date(first(date_range)) - Day(1)):Month(1):Dates.firstdayofmonth(Date(last(date_range)) + Day(1))
    labels = [Dates.format(m, "yyyy-mm") for m in months]
    matches = _hive_partition_files(db, table_name, Set(labels))
    return String[first(p) for p in matches], months, labels
end


# Whether `read_hive(db, table_name, date_range)` has at least one cached partition to read.
_cached_in_range(db::AEMDB, table_name::Symbol, date_range) = !isempty(first(_hive_range_files(db, table_name, date_range)))


"""
    read_hive(db::AEMDB, table_name::Symbol, date_range)

Like `read_hive(db, table_name)`, restricted to the `archive_month` partitions from the month of
the day before `first(date_range)` to the month of the day after `last(date_range)`. Throws an
`ArgumentError` naming the uncached months and the `populate` call when none of them is cached.

# Arguments
- `db::AEMDB`: The database connection wrapper to use.
- `table_name::Symbol`: The name of the table to read.
- `date_range`: The `Date` or `DateTime` values the query reads, ordered.

# Returns
A `String` SQL fragment.
"""
function read_hive(db::AEMDB, table_name::Symbol, date_range)
    files, months, labels = _hive_range_files(db, table_name, date_range)
    isempty(files) && throw(_missing_partition_error(table_name, months, labels))
    return _read_parquet_list(files)
end


"""
    _read_hive_snapshot(db::AEMDB, table_name::Symbol, from, through)

Builds the SQL `read_parquet(...)` source fragment of the one `archive_month` partition of
`table_name` in force over a window: the newest cached partition from the month of `from` to the
month of `through`. For tables whose every monthly archive holds the whole table, so that a read
never depends on archives published after the window. Throws an `ArgumentError` naming the
uncached months and the `populate` call when none of them is cached.

# Arguments
- `db::AEMDB`: The database connection wrapper to use.
- `table_name::Symbol`: The name of the table to read.
- `from`: The first `Date` or `DateTime` of the window.
- `through`: The last `Date` or `DateTime` of the window, inclusive.

# Returns
A `String` SQL fragment.
"""
function _read_hive_snapshot(db::AEMDB, table_name::Symbol, from::Dates.TimeType, through::Dates.TimeType)
    months = Dates.firstdayofmonth(Date(from)):Month(1):Dates.firstdayofmonth(Date(through))
    labels = [Dates.format(m, "yyyy-mm") for m in months]
    matches = _hive_partition_files(db, table_name, Set(labels))
    isempty(matches) && throw(_missing_partition_error(table_name, months, labels))
    newest = maximum(last, matches)
    return _read_parquet_list(String[f for (f, label) in matches if label == newest])
end
