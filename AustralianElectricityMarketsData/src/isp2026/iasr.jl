# Readers for the 2026 ISP Inputs and Assumptions (IASR) workbook. Tables are located by their title and header
# cells, never by row number, so a re-issued workbook with shifted rows still reads.

const _IASR_CONDITIONS = ("peak_demand", "summer_typical", "winter_reference")

# The matrix of cells of sheet `sheet` of the workbook at `path`, opened read-only and without the cell cache.
function _iasr_sheet(path::AbstractString, sheet::AbstractString)::Matrix{Any}
    isfile(path) || throw(ArgumentError("no IASR workbook at $path"))
    return XLSX.openxlsx(path; mode = "r", enable_cache = false) do xf
        sheet in XLSX.sheetnames(xf) || throw(ArgumentError("the IASR workbook has no sheet \"$sheet\""))
        return Matrix{Any}(xf[sheet][:])
    end
end

_iasr_text(x)::String = ismissing(x) ? "" : strip(string(x))

# The first cell at or after row `from` whose text starts with `prefix` (case-insensitive), as `(row, col)`.
function _iasr_find(data::AbstractMatrix, prefix::AbstractString, from::Int = 1; what::AbstractString = prefix)
    p = lowercase(prefix)
    for i in from:size(data, 1), j in axes(data, 2)
        startswith(lowercase(_iasr_text(data[i, j])), p) && return (i, j)
    end
    throw(ArgumentError("the IASR sheet has no \"$what\" cell"))
end

# Flow path names with a dash of any width and stray spaces around it ("TAS – SEV", "WNV- SESA") become "TAS-SEV".
_iasr_flow_path(x)::String = replace(_iasr_text(x), r"\s*[–—-]\s*" => "-")

# The leading number of a cell, with thousands separators dropped ("2,320", "2700 (Snowy 2.0 ...)"); `missing` if none.
function _iasr_number(x)::Union{Float64, Missing}
    x isa Real && return Float64(x)
    m = match(r"^\s*([+-]?\d[\d,]*\.?\d*(?:[eE][+-]?\d+)?)", _iasr_text(x))
    isnothing(m) && return missing
    return parse(Float64, replace(m.captures[1], "," => ""))
end

# Rows below `start` while column `col` is non-blank.
function _iasr_rows(data::AbstractMatrix, start::Int, col::Int)
    rows = Int[]
    for i in start:size(data, 1)
        isempty(_iasr_text(data[i, col])) && break
        push!(rows, i)
    end
    return rows
end

"""
    read_iasr_transfer_capability(path) -> DataFrame

Read the first table of the sheet "Network capability" of the IASR workbook at `path` (the flow path transfer
capability, not the later interconnector tables). One row per flow path, direction and system condition.

# Returns
Columns `flow_path`, `direction` (`"forward"` or `"reverse"`), `condition` (`"peak_demand"`, `"summer_typical"`,
`"winter_reference"`), `limit_mw` (the leading number of the cell, `missing` when there is none) and `note` (the
raw cell text when it is not a plain number, such as `"2700 (Snowy 2.0 generation ..."`, else `missing`).
"""
function read_iasr_transfer_capability(path::AbstractString)::DataFrame
    data = _iasr_sheet(path, "Network capability")
    title, tcol = _iasr_find(data, "Flow path transfer capability")
    head, _ = _iasr_find(data, "Forward direction capability", title; what = "forward direction capability header")
    _, fwd = _iasr_find(data[head:head, :], "Forward direction capability")
    _, rev = _iasr_find(data[head:head, :], "Reverse direction capability"; what = "reverse direction capability header")
    rows = _iasr_rows(data, head + 2, tcol)
    # The table ends where the limit cells go blank (the notes that follow have a flow path column but no limits).
    cells(i) = vcat(data[i, fwd:(fwd + 2)], data[i, rev:(rev + 2)])
    rows = rows[1:(something(findfirst(i -> all(ismissing, cells(i)), rows), length(rows) + 1) - 1)]
    out = DataFrame(flow_path = String[], direction = String[], condition = String[], limit_mw = Union{Float64, Missing}[], note = Union{String, Missing}[])
    for i in rows, (direction, first_col) in (("forward", fwd), ("reverse", rev)), (k, condition) in enumerate(_IASR_CONDITIONS)
        cell = data[i, first_col + k - 1]
        plain = cell isa Real || !isnothing(match(r"^[+-]?\d+(\.\d+)?$", replace(_iasr_text(cell), "," => "")))
        push!(out, (_iasr_flow_path(data[i, tcol]), direction, condition, _iasr_number(cell), ismissing(cell) || plain ? missing : _iasr_text(cell)))
    end
    return out
end

const _IASR_NUMBER = raw"([+-]?\d*\.?\d+(?:[eE][+-]?\d+)?)"
const _IASR_LOSS_EQUATION = Regex("^'?\\s*=\\s*$(_IASR_NUMBER)\\s*\\*\\s*[^\\s+]+\\s*\\+\\s*$(_IASR_NUMBER)\\s*\\*\\s*[^\\s^]+\\^2\\s*(?:\\+\\s*$(_IASR_NUMBER))?\\s*\$")

"""
    read_iasr_loss_equations(path) -> DataFrame

Read the table "Existing Flow Paths" of the sheet "Network losses" of the IASR workbook at `path`: the loss
equation of each existing flow path. Committed projects and development options are not read.

# Returns
Columns `flow_path`, `from_node`, `to_node`, `loss_equation` and `mlf_equation` (raw text),
`linear_coefficient`, `quadratic_coefficient` and `constant` (loss in MW as a function of flow in MW,
parsed from equations of the form `= a *X-Yt + b*X-Yt^2`, `missing` where the equation is prose),
`from_loss_proportion` and `to_loss_proportion`.
"""
function read_iasr_loss_equations(path::AbstractString)::DataFrame
    data = _iasr_sheet(path, "Network losses")
    title, _ = _iasr_find(data, "Existing Flow Paths")
    head, _ = _iasr_find(data, "Flow Path", title + 1; what = "flow path header")
    col(name) = last(_iasr_find(data[head:head, :], name; what = name))
    c_path, c_from, c_to, c_loss, c_mlf = col("Flow Path"), col("From region"), col("To region"), col("Loss Equation"), col("MLF Equation")
    c_fp, c_tp = col("From region loss proportion"), col("To region loss proportion")
    out = DataFrame(
        flow_path = String[], from_node = String[], to_node = String[], loss_equation = String[], mlf_equation = String[],
        linear_coefficient = Union{Float64, Missing}[], quadratic_coefficient = Union{Float64, Missing}[], constant = Union{Float64, Missing}[],
        from_loss_proportion = Union{Float64, Missing}[], to_loss_proportion = Union{Float64, Missing}[],
    )
    for i in _iasr_rows(data, head + 1, c_path)
        equation = _iasr_text(data[i, c_loss])
        m = match(_IASR_LOSS_EQUATION, equation)
        a, b, c = isnothing(m) ? (missing, missing, missing) : (parse(Float64, m.captures[1]), parse(Float64, m.captures[2]), isnothing(m.captures[3]) ? 0.0 : parse(Float64, m.captures[3]))
        push!(
            out, (
                _iasr_flow_path(data[i, c_path]), _iasr_text(data[i, c_from]), _iasr_text(data[i, c_to]), equation, _iasr_text(data[i, c_mlf]),
                a, b, c, _iasr_number(data[i, c_fp]), _iasr_number(data[i, c_tp]),
            ),
        )
    end
    return out
end

"""
    read_iasr_flow_paths(path) -> DataFrame

Read the table "Flow path definition" of the sheet "Network representation" of the IASR workbook at `path`.

# Returns
Columns `flow_path` and `definition` (the full text, one line per circuit group).
"""
function read_iasr_flow_paths(path::AbstractString)::DataFrame
    data = _iasr_sheet(path, "Network representation")
    title, col = _iasr_find(data, "Flow path definition")
    rows = _iasr_rows(data, title + 1, col)
    return DataFrame(flow_path = [_iasr_flow_path(data[i, col]) for i in rows], definition = [_iasr_text(data[i, col + 1]) for i in rows])
end

"""
    read_iasr_reference_nodes(path) -> DataFrame

Read the table "Sub-regional Reference Nodes" of the sheet "Network representation" of the IASR workbook at
`path`.

# Returns
Columns `region` (the NEM region, filled down from its first row), `subregion_name`, `isp_node` (the code in
parentheses, such as `"NQ"`) and `reference_node` (such as `"Ross 275 kV"`).
"""
function read_iasr_reference_nodes(path::AbstractString)::DataFrame
    data = _iasr_sheet(path, "Network representation")
    title, _ = _iasr_find(data, "Sub-regional Reference Nodes")
    head, c_region = _iasr_find(data, "NEM region", title + 1; what = "NEM region header")
    out = DataFrame(region = String[], subregion_name = String[], isp_node = String[], reference_node = String[])
    region = ""
    for i in (head + 1):size(data, 1)
        sub = _iasr_text(data[i, c_region + 1])
        isempty(sub) && break
        isempty(_iasr_text(data[i, c_region])) || (region = _iasr_text(data[i, c_region]))
        m = match(r"^(.*?)\s*\(([A-Za-z]+)\)\s*$", sub)
        isnothing(m) && throw(ArgumentError("cannot read the ISP node code of \"$sub\""))
        push!(out, (region, String(m.captures[1]), String(m.captures[2]), _iasr_text(data[i, c_region + 2])))
    end
    return out
end
