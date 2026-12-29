# ── CSV → Parquet, via Julia D-line filter + DuckDB ─────────────────────────
#
# NEMWEB CSVs mix C (comment), I (column header), and D (data) records; real columns start
# at field 5 after the 4-field prefix (record_type, namespace, report, version).

const _DUCKDB_TYPE_NAMES = Dict{DataType, String}(
    Float64 => "DOUBLE", Int8 => "TINYINT", Int32 => "INTEGER",
    Bool => "BOOLEAN", String => "VARCHAR", DateTime => "TIMESTAMP", Date => "DATE",
)

_duckdb_type(T::DataType) = get(_DUCKDB_TYPE_NAMES, T, "VARCHAR")


"""
    _month_filter_bounds(year::Int, month::Int) -> (String, String)

The NEMWEB-formatted (`"YYYY/MM/DD HH:MM:SS"`) lower (exclusive) and upper (inclusive)
bounds of one archive month, for lexicographic comparison against a raw CSV field. An
interval ending exactly on the lower bound belongs to the *previous* month.

# Returns
- `(String, String)`: `(lo, hi)`.
"""
function _month_filter_bounds(year::Int, month::Int)::Tuple{String, String}
    lo = "$year/$(lpad(month, 2, '0'))/01 00:00:00"
    next_year, next_month = month == 12 ? (year + 1, 1) : (year, month + 1)
    hi = "$next_year/$(lpad(next_month, 2, '0'))/01 00:00:00"
    return lo, hi
end


"""
    _csv_field(line::String, n::Int) -> SubString{String}

The `n`-th (1-based) comma-separated field of `line`, with surrounding double quotes removed.
Commas inside a quoted field do not split it.

# Arguments
- `line::String`: One CSV line.
- `n::Int`: Field position, counting the leading record-type field as 1.

# Returns
- `SubString{String}`: The field, as a view into `line`.
"""
function _csv_field(line::String, n::Int)::SubString{String}
    nbytes = ncodeunits(line)
    field_start = 1
    field = 1
    in_quotes = false
    i = 1
    while i <= nbytes
        c = codeunit(line, i)
        if c == UInt8('"')
            in_quotes = !in_quotes
        elseif c == UInt8(',') && !in_quotes
            field == n && return _unquote(SubString(line, field_start, prevind(line, i)))
            field += 1
            field_start = i + 1
        end
        i += 1
    end
    field == n || throw(ArgumentError("line has $field fields, field $n requested"))
    return _unquote(SubString(line, field_start, lastindex(line)))
end

_unquote(field::SubString{String}) = strip(field, '"')

function _parse_header_columns(line::String)::Vector{String}
    fields = split(line, ",")
    return String.(strip.(fields[5:end], Ref((' ', '\t', '\r', '\n', '"'))))
end


"""
    _write_d_lines(out::IO, zip_path::String;
                   month_filter_column=nothing, lo=nothing, hi=nothing) -> Vector{String}

Stream the ZIP's first `.csv` entry, writing its "D" data-record lines to `out` and returning
the "I" record's column names. When `month_filter_column` is given, a line is kept only when the
first 19 characters of that field satisfy `lo < field <= hi`. Throws `ArgumentError` if a later
"I" record changes the column schema mid-file.

# Arguments
- `out::IO`: Destination for the kept lines.
- `zip_path::String`: ZIP archive whose first `.csv` entry is read.
- `month_filter_column`: Column scoping rows to the archive month, or `nothing` for no filtering.
- `lo`, `hi`: Exclusive lower and inclusive upper bounds from [`_month_filter_bounds`](@ref).

# Returns
- `Vector{String}`: the file's column names/order, from its "I" record.
"""
function _write_d_lines(
        out::IO, zip_path::String;
        month_filter_column::Union{Nothing, String} = nothing,
        lo::Union{Nothing, String} = nothing, hi::Union{Nothing, String} = nothing,
    )::Vector{String}
    # Pre-filter to D-only lines before DuckDB: feeding raw mixed-width C/I/D files via
    # null_padding/ignore_errors can miscount rows. Release the mapping before returning so
    # callers can unlink zip_path immediately on Windows and reclaim /tmp space on Linux.
    buf = open(zip_path, "r") do f
        return Mmap.mmap(f)
    end
    available_cols = String[]
    try
        reader = ZipReader(buf)
        entries = zip_names(reader)
        idx = findfirst(e -> endswith(lowercase(e), ".csv"), entries)
        isnothing(idx) && throw(MissingDataError("No CSV file found in $zip_path"))

        filter_idx = nothing
        io = zip_openentry(reader, entries[idx])
        try
            for line in eachline(io)
                if startswith(line, "D,")
                    if !isnothing(filter_idx)
                        # The first 19 characters drop any fractional seconds, so the boundary instant stays in the earlier month.
                        field = _csv_field(line, 4 + filter_idx)
                        stamp = first(field, 19)
                        (lo < stamp <= hi) || continue
                    end
                    println(out, line)
                elseif startswith(line, "I,")
                    # I: I, namespace, report, version, col1, col2, ...
                    header_cols = _parse_header_columns(line)
                    if isempty(available_cols)
                        available_cols = header_cols
                        if !isnothing(month_filter_column)
                            filter_idx = findfirst(==(month_filter_column), available_cols)
                            isnothing(filter_idx) && throw(
                                ArgumentError("month filter column $month_filter_column not in the columns of $zip_path: $available_cols")
                            )
                        end
                    elseif header_cols != available_cols
                        throw(
                            ArgumentError(
                                "$(basename(zip_path)) changed columns mid-file from $(available_cols) to $(header_cols)"
                            )
                        )
                    end
                end
            end
        finally
            close(io)
        end
    finally
        finalize(buf)
    end
    isempty(available_cols) && throw(MissingDataError("No I (header) record found in $zip_path"))
    return available_cols
end


"""
    _extract_d_lines(zip_path::String;
                     month_filter_column=nothing, lo=nothing, hi=nothing) -> (String, Vector{String})

Write one ZIP's D-lines, via [`_write_d_lines`](@ref), to a new temp file. Returns
`(d_only_path, available_cols)`; caller deletes `d_only_path` when done.
"""
function _extract_d_lines(
        zip_path::String;
        month_filter_column::Union{Nothing, String} = nothing,
        lo::Union{Nothing, String} = nothing, hi::Union{Nothing, String} = nothing,
    )::Tuple{String, Vector{String}}
    return _extract_d_lines([zip_path]; month_filter_column, lo, hi)
end


"""
    _extract_d_lines(zip_paths::Vector{String};
                     month_filter_column=nothing, lo=nothing, hi=nothing) -> (String, Vector{String})

Write every ZIP part's D-lines, via [`_write_d_lines`](@ref), into one temp file in part order.
Returns `(d_only_path, available_cols)`, with `available_cols` from the first part; caller
deletes `d_only_path` when done.
"""
function _extract_d_lines(
        zip_paths::Vector{String};
        month_filter_column::Union{Nothing, String} = nothing,
        lo::Union{Nothing, String} = nothing, hi::Union{Nothing, String} = nothing,
    )::Tuple{String, Vector{String}}
    combined_path = tempname(local_tmp_dir()) * ".csv"
    available_cols = String[]
    try
        open(combined_path, "w") do out
            for zip_path in zip_paths
                part_cols = _write_d_lines(out, zip_path; month_filter_column, lo, hi)
                isempty(available_cols) && (available_cols = part_cols)
                part_cols == available_cols || throw(
                    ArgumentError(
                        "$(basename(zip_path)) has columns $(part_cols), but the first part has $(available_cols); " *
                            "the parts of one archive must share a column list.",
                    ),
                )
            end
        end
    catch
        rm(combined_path; force = true)
        rethrow()
    end
    return combined_path, available_cols
end


# TIMESTAMP(3) columns (e.g. MNSP_DAYOFFER.OFFERDATE) carry a ".000" fraction the plain format rejects.
function _datetime_parse_expr(col::String)
    plain = "try_strptime(\"$col\", '%Y/%m/%d %H:%M:%S')"
    fractional = "try_strptime(\"$col\", '%Y/%m/%d %H:%M:%S.%g')"
    return "COALESCE($plain, $fractional)"
end

_cast_expr(col::String) = _cast_expr(col, get(COLUMN_TYPES, col, String))

_cast_expr(col::String, ::Type{DateTime}) = "$(_datetime_parse_expr(col)) AS \"$col\""

_cast_expr(col::String, ::Type{Date}) = "CAST($(_datetime_parse_expr(col)) AS DATE) AS \"$col\""

_cast_expr(col::String, ::Type{String}) = "\"$col\" AS \"$col\""

_cast_expr(col::String, T::DataType) = "TRY_CAST(\"$col\" AS $(_duckdb_type(T))) AS \"$col\""


"""
    _csv_to_parquet(conn, csv_path, available_cols, table_columns, path, partitions, sort_by, year, month;
                    islocal=true, month_filter_column=nothing, row_filter=nothing)

Read `csv_path` in one DuckDB query, cast columns to `COLUMN_TYPES` (missing ones as typed
`NULL`), tag rows with `archive_month` and `COPY` them to Hive-partitioned parquet. When
`month_filter_column` is given, rows are deduplicated on the `sort_by` columns.

# Arguments
- `conn`: DuckDB connection.
- `csv_path::String`: CSV of D-lines, as written by [`_extract_d_lines`](@ref).
- `available_cols::Vector{String}`: The file's real column names, in order.
- `table_columns::Vector{String}`: Columns to write, cast to `COLUMN_TYPES`.
- `path::String`: Hive dataset root, local or remote.
- `partitions::Vector{String}`: Partition columns.
- `sort_by::Vector{String}`: Columns ordering rows within each file.
- `year::Int`, `month::Int`: The archive month, written as the partition value.
- `islocal::Bool`: Whether `path` is local, in which case it is created.
- `month_filter_column`: Non-`nothing` enables `DISTINCT ON (sort_by...)` deduplication across
  filtered D-lines (row month filtering happens earlier in `_extract_d_lines`); `nothing` disables it.
- `row_filter`: `column => value` keeping only rows whose raw `column` equals `value`, or `nothing`.

# Returns
- The DuckDB result of the `COPY` statement.
"""
function _csv_to_parquet(
        conn, csv_path::String, available_cols::Vector{String}, table_columns::Vector{String}, path::String,
        partitions::Vector{String}, sort_by::Vector{String}, year::Int, month::Int;
        islocal::Bool = true, month_filter_column::Union{Nothing, String} = nothing,
        row_filter::Union{Nothing, Pair{String, String}} = nothing,
    )
    raw_names = vcat(["_record_type", "_namespace", "_report", "_version"], available_cols)
    names_sql = "[" * join((sql_quote(n) for n in raw_names), ", ") * "]"

    cols_present = intersect(table_columns, available_cols)
    cols_missing = setdiff(table_columns, available_cols)
    select_list = join(
        vcat(
            [_cast_expr(c) for c in cols_present],
            ["CAST(NULL AS $(_duckdb_type(get(COLUMN_TYPES, c, String)))) AS \"$c\"" for c in cols_missing],
        ),
        ", ",
    )
    isempty(cols_missing) || @info "Columns not found in file" cols_missing year month

    cols_extra = setdiff(available_cols, table_columns)
    isempty(cols_extra) || @info "Columns in file not captured by table spec" cols_extra year month

    archive_month = Date(year, month, 1)
    sort_cols = intersect(sort_by, table_columns)
    order_by = isempty(sort_cols) ? "" : "ORDER BY " * join(("\"$c\"" for c in sort_cols), ", ")
    partition_by = join(partitions, ", ")

    distinct_on = if !isnothing(month_filter_column) && !isempty(sort_cols)
        "DISTINCT ON ($(join(("\"$c\"" for c in sort_cols), ", "))) "
    else
        ""
    end

    row_where = if isnothing(row_filter)
        ""
    else
        first(row_filter) in available_cols || throw(
            ArgumentError("row filter column $(first(row_filter)) not in the columns of $csv_path: $available_cols"),
        )
        "AND \"$(first(row_filter))\" = $(sql_quote(last(row_filter)))"
    end

    islocal && mkpath(path)
    sql = """
        COPY (
            SELECT $distinct_on$select_list, DATE '$archive_month' AS $ARCHIVE_MONTH_PARTITION
            FROM read_csv($(sql_quote(csv_path)), header=false, names=$names_sql,
                          all_varchar=true, delim=',', quote='"', escape='"',
                          strict_mode=false, null_padding=true, ignore_errors=true)
            WHERE _record_type = 'D' $row_where
            $order_by
        ) TO $(sql_quote(path)) (
            FORMAT PARQUET, PARTITION_BY ($partition_by), OVERWRITE_OR_IGNORE TRUE
        )
    """
    return DBInterface.execute(conn, sql)
end
