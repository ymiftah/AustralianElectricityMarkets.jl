# CSV, TOML, JSON, and Markdown I/O helpers for `SimulationStatistics`.

include(joinpath(@__DIR__, "..", "common", "stdlib.jl"))

# A CSV record or report row: column names in order, values of any type.
const Row = Vector{Pair{String, Any}}

field(row, key, default = nothing) = (i = findfirst(p -> first(p) == key, row); isnothing(i) ? default : last(row[i]))
haskey_row(row, key) = any(p -> first(p) == key, row)

# A finite Float64 from a number or a string, else `nothing`.
function number(value)
    x = value isa Real ? Float64(value) : value isa AbstractString ? tryparse(Float64, strip(value)) : nothing
    return !isnothing(x) && isfinite(x) ? x : nothing
end

# Splits CSV text into records of fields, honouring quoted fields; throws ArgumentError on a malformed quote.
function _csv_records(text::AbstractString)
    records, record, buf = Vector{Vector{String}}(), String[], IOBuffer()
    quoted, after_quote, i, chars = false, false, 1, codeunits(text)
    while i <= length(chars)
        c = Char(chars[i])
        if quoted
            if c == '"'
                if i < length(chars) && chars[i + 1] == UInt8('"')
                    write(buf, '"'); i += 1
                else
                    quoted, after_quote = false, true
                end
            else
                write(buf, chars[i])
            end
        elseif c == '"'
            position(buf) == 0 && !after_quote || throw(ArgumentError("unexpected quote in field"))
            quoted = true
        elseif c == ','
            push!(record, String(take!(buf))); after_quote = false
        elseif c == '\n' || c == '\r'
            c == '\r' && i < length(chars) && chars[i + 1] == UInt8('\n') && (i += 1)
            push!(record, String(take!(buf))); after_quote = false
            (length(record) == 1 && isempty(record[1])) || push!(records, record)
            record = String[]
        else
            after_quote && throw(ArgumentError("text after a closing quote"))
            write(buf, chars[i])
        end
        i += 1
    end
    quoted && throw(ArgumentError("unterminated quoted field"))
    (position(buf) > 0 || !isempty(record)) && (push!(record, String(take!(buf))); push!(records, record))
    return records
end

"""
    read_csv(path, warnings) -> Vector{Row}

Reads a CSV snapshot as rows of `column => String` pairs, omitting an incomplete trailing record left by an
active writer and malformed rows, each with a warning pushed to `warnings`. A missing file reads as no rows.

# Arguments
- `path`: the CSV file.
- `warnings`: the `Vector{String}` that collects warnings.

# Returns
A `Vector{Row}`.
"""
function read_csv(path, warnings)
    isfile(path) || return Row[]
    text = read(path, String)
    if !isempty(text) && !endswith(text, "\n")
        push!(warnings, "Incomplete trailing CSV record ignored: $path")
        cut = findlast('\n', text)
        text = isnothing(cut) ? "" : text[1:cut]
    end
    records = try
        _csv_records(text)
    catch err
        push!(warnings, "Incomplete/malformed CSV snapshot: $path: $(sprint(showerror, err))")
        return Row[]
    end
    isempty(records) && return Row[]
    header, rows = records[1], Row[]
    for record in records[2:end]
        if length(record) != length(header)
            push!(warnings, "Malformed CSV row ignored: $path")
            continue
        end
        push!(rows, Row([h => v for (h, v) in zip(header, record)]))
    end
    return rows
end

function read_toml(path, warnings)
    isfile(path) || return Dict{String, Any}()
    data = TOML.tryparsefile(path)
    if data isa TOML.ParserError
        push!(warnings, "Unreadable TOML snapshot: $path: $(sprint(showerror, data))")
        return Dict{String, Any}()
    end
    return data
end

_json_string(s) = "\"" * replace(s, "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t") * "\""

# The key/value pairs of a JSON object, dictionaries sorted by key; one compiled method for all dictionary types.
function _json_items(@nospecialize(x))
    x isa Row && return x
    return sort!(Pair{String, Any}[string(k) => v for (k, v) in x]; by = first)
end

function _json(io, @nospecialize(x), indent, level)
    pad(l) = indent > 0 ? "\n" * " "^(indent * l) : ""
    sep = indent > 0 ? ": " : ":"
    if isnothing(x) || (x isa AbstractFloat && !isfinite(x))
        print(io, "null")
    elseif x isa Bool
        print(io, x ? "true" : "false")
    elseif x isa Real
        print(io, x isa Integer ? string(x) : repr(Float64(x)))
    elseif x isa AbstractString || x isa Symbol || x isa Date || x isa DateTime
        print(io, _json_string(string(x)))
    elseif x isa AbstractDict || x isa Row
        items = _json_items(x)
        isempty(items) && return print(io, "{}")
        print(io, "{")
        for (i, (k, v)) in enumerate(items)
            print(io, i > 1 ? "," : "", pad(level + 1), _json_string(string(k)), sep)
            _json(io, v, indent, level + 1)
        end
        print(io, pad(level), "}")
    elseif x isa AbstractVector || x isa Tuple || x isa AbstractSet
        isempty(x) && return print(io, "[]")
        print(io, "[")
        for (i, v) in enumerate(x)
            print(io, i > 1 ? "," : "", pad(level + 1))
            _json(io, v, indent, level + 1)
        end
        print(io, pad(level), "]")
    else
        print(io, _json_string(string(x)))
    end
    return
end

to_json(x; indent = 2) = sprint(io -> _json(io, x, indent, 0))

function write_csv(path, rows)
    isempty(rows) && return write(path, "")
    columns = unique(first(p) for r in rows for p in r)
    write_csv(path, columns, ((field(r, c) for c in columns) for r in rows))
    return
end

format_value(v) = isnothing(v) ? "-" : v isa Bool ? string(Int(v)) : v isa Real ? @sprintf("%.6g", v) : string(v)

function markdown_table(headers, rows)
    lines = ["| " * join(headers, " | ") * " |", "| " * join(fill("---", length(headers)), " | ") * " |"]
    for row in rows
        push!(lines, "| " * join((replace(format_value(v), "|" => "/") for v in row), " | ") * " |")
    end
    return join(lines, "\n")
end

_get(d, k) = d isa Row ? field(d, k) : get(d, k, nothing)
