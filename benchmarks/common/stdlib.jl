# Shared stdlib-only helpers for benchmark supervisors, statistics, and scripts (no heavy dependencies).

# The NEM trading day of an interval ending at `t` (04:05 to 04:00 next day).
_trading_day(t::DateTime) = Date(t - Hour(4) - Minute(5))

function _csv_cell(value)
    (isnothing(value) || ismissing(value)) && return ""
    text = string(value)
    return occursin(r"[,\"\n\r]", text) ? "\"" * replace(text, "\"" => "\"\"") * "\"" : text
end

"""
    write_csv(path, columns, rows; append = false)

Writes `rows` (tuples or `NamedTuple`s of cells) under the header `columns`. `missing` and
`nothing` are written as empty cells; cells with a comma, quote, or newline are quoted. For a
`DataFrame` `df`, pass `names(df)` and `zip(eachcol(df)...)` or `eachrow(df)`.

# Arguments
- `path`: the CSV file.
- `columns`, `rows`: the header names and an iterable of rows, each iterating its cells in column order.
- `append`: append to an existing file, writing the header only when the file is new or empty.

# Returns
`nothing`.
"""
function write_csv(path, columns, rows; append = false)
    header = !append || !isfile(path) || filesize(path) == 0
    open(path, append ? "a" : "w") do io
        header && println(io, join(_csv_cell.(columns), ','))
        for row in rows
            println(io, join((_csv_cell(cell) for cell in row), ','))
        end
        flush(io)
    end
    return
end
