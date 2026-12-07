# ── Zone substation demand from the AER Category Analysis RIN responses (template 5.4) ─────────

"""
    _RIN_DNSPS

Distribution networks whose AER Category Analysis RIN response names their zone substations: key,
market region, states their substations lie in, AER document page, OpenStreetMap `operator` words
and whether the response names substations by code (OpenStreetMap `ref`) rather than by name.
Energex and Ergon Energy withhold substation names in their public responses, and TasNetworks
lists only the few substations it supplies below transmission, so they are left out.
"""
const _RIN_DNSPS = [
    (key = "ausgrid", region = "NSW1", states = ("NSW",), page = "ausgrid-2023-24-category-analysis-rin-templates", operators = ("ausgrid",), coded = false),
    (key = "endeavour", region = "NSW1", states = ("NSW",), page = "endeavour-energy-2023-24-category-analysis-rin-templates", operators = ("endeavour",), coded = false),
    (key = "essential", region = "NSW1", states = ("NSW",), page = "essential-energy-2023-24-category-analysis-rin-templates", operators = ("essential",), coded = false),
    (key = "evoenergy", region = "NSW1", states = ("ACT", "NSW"), page = "evoenergy-2023-24-category-analysis-rin-templates", operators = ("evoenergy", "actewagl"), coded = false),
    (key = "citipower", region = "VIC1", states = ("VIC",), page = "citipower-2023-24-category-analysis-rin-templates", operators = ("citipower",), coded = true),
    (key = "powercor", region = "VIC1", states = ("VIC",), page = "powercor-2023-24-category-analysis-templates", operators = ("powercor",), coded = true),
    (key = "jemena", region = "VIC1", states = ("VIC",), page = "jemena-2023-24-category-analysis-rin-templates", operators = ("jemena",), coded = true),
    (key = "ausnet", region = "VIC1", states = ("VIC",), page = "ausnet-services-d-2023-24-category-analysis-rin-templates", operators = ("ausnet",), coded = true),
    (key = "united", region = "VIC1", states = ("VIC",), page = "united-energy-2023-24-category-analysis-rin-templates", operators = ("united",), coded = false),
    (key = "sapn", region = "SA1", states = ("SA",), page = "sa-power-networks-2023-24-category-analysis-rin-templates", operators = ("sa power", "sapn", "etsa"), coded = false),
]

const _AER_DOCUMENTS_URL = "https://www.aer.gov.au/documents/"
const _RIN_SHEET_PREFIX = "5.4"
# Words of substation names that carry no identity.
const _RIN_STOPWORDS = Set(
    [
        "zone", "substation", "sub", "zs", "bsp", "bulk", "supply", "kv", "station", "transmission", "sts", "ts",
        "the", "switching", "terminal", "energy", "powercor", "citipower", "ausgrid", "endeavour", "essential",
        "jemena", "ausnet", "united", "sapn",
    ]
)

"""
    _download_rin(dir; http_get = HTTP.get)

Download the Category Analysis RIN response workbook of every network of [`_RIN_DNSPS`](@ref) from
its AER document page into `dir/rin_<key>.xlsx`. A network whose page or workbook fails is
logged and skipped.

# Arguments
- `dir`: output directory; created.
- `http_get`: request function, `http_get(url; kwargs...)` returning a response with `status`
  and `body`.

# Returns
- `Vector{String}`: paths of the workbooks written.
"""
function _download_rin(dir::AbstractString; http_get = HTTP.get)::Vector{String}
    mkpath(dir)
    get_body(url) = begin
        response = http_get(
            url; headers = ["User-Agent" => _GRID_USER_AGENT], status_exception = false, retry = false, readtimeout = 300,
        )
        response.status == 200 || throw(MissingDataError("AER answered HTTP $(response.status) for $url"))
        response.body
    end
    written = String[]
    for dnsp in _RIN_DNSPS
        try
            page = String(copy(get_body(_AER_DOCUMENTS_URL * dnsp.page)))
            links = [m.captures[1] for m in eachmatch(r"href=\"(/system/files/[^\"]+\.xlsx)\"", page)]
            link = findfirst(l -> occursin(r"category"i, l), links)
            isnothing(link) && throw(MissingDataError("no Category Analysis workbook on $(dnsp.page)"))
            dest = joinpath(dir, "rin_$(dnsp.key).xlsx")
            write(dest, get_body("https://www.aer.gov.au" * links[link]))
            push!(written, dest)
        catch err
            err isa InterruptException && rethrow()
            @warn "AER RIN response of $(dnsp.key) unavailable" exception = err
        end
    end
    return written
end

# Text of an XML fragment with its character entities decoded.
function _xml_text(s::AbstractString)::String
    s = replace(s, r"&#x([0-9a-fA-F]+);" => m -> string(Char(parse(Int, m[4:(end - 1)]; base = 16))))
    s = replace(s, r"&#([0-9]+);" => m -> string(Char(parse(Int, m[3:(end - 1)]))))
    return replace(s, "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&apos;" => "'", "&amp;" => "&")
end

"""
    _xlsx_cells(path, sheet_prefix, columns) -> Dict{Int, Dict{String, String}}

The cell values (cached values for formulas, shared strings resolved) of the first sheet whose
name starts with `sheet_prefix`, by row number and column letter, keeping only `columns`.

# Arguments
- `path`: `.xlsx` workbook path.
- `sheet_prefix`: start of the sheet name.
- `columns`: column letters to keep.

# Returns
- `Dict{Int, Dict{String, String}}`: row number => column letter => text.
"""
function _xlsx_cells(path::AbstractString, sheet_prefix::AbstractString, columns)::Dict{Int, Dict{String, String}}
    reader = ZipReader(read(path))
    entry(name) = String(read(zip_openentry(reader, name)))
    workbook = entry("xl/workbook.xml")
    sheet = nothing
    for m in eachmatch(r"<sheet\b[^>]*>", workbook)
        name = match(r"\bname=\"([^\"]*)\"", m.match)
        if !isnothing(name) && startswith(_xml_text(name[1]), sheet_prefix)
            sheet = match(r"\br:id=\"([^\"]*)\"", m.match)[1]
            break
        end
    end
    isnothing(sheet) && throw(MissingDataError("$path has no sheet starting with $sheet_prefix"))
    rels = entry("xl/_rels/workbook.xml.rels")
    target = nothing
    for m in eachmatch(r"<Relationship\b[^>]*>", rels)
        id = match(r"\bId=\"([^\"]*)\"", m.match)
        if !isnothing(id) && id[1] == sheet
            target = match(r"\bTarget=\"([^\"]*)\"", m.match)[1]
            break
        end
    end
    sheet_path = startswith(target, "/") ? target[2:end] : "xl/" * target
    strings = String[]
    if "xl/sharedStrings.xml" in zip_names(reader)
        for si in eachmatch(r"<si>(.*?)</si>"s, entry("xl/sharedStrings.xml"))
            push!(strings, _xml_text(join((t[1] for t in eachmatch(r"<t[^>]*>(.*?)</t>"s, si[1])), "")))
        end
    end
    keep = Set(String.(columns))
    cells = Dict{Int, Dict{String, String}}()
    for m in eachmatch(r"<c r=\"([A-Z]+)([0-9]+)\"([^>]*?)(?:/>|>(.*?)</c>)"s, entry(sheet_path))
        m[1] in keep && !isnothing(m[4]) || continue
        kind = match(r"\bt=\"([^\"]*)\"", m[3])
        body = m[4]
        text = if !isnothing(kind) && kind[1] == "inlineStr"
            t = match(r"<t[^>]*>(.*?)</t>"s, body)
            isnothing(t) ? nothing : _xml_text(t[1])
        else
            v = match(r"<v>(.*?)</v>"s, body)
            isnothing(v) ? nothing : !isnothing(kind) && kind[1] == "s" ? strings[parse(Int, v[1]) + 1] : _xml_text(v[1])
        end
        isnothing(text) || (get!(cells, parse(Int, m[2]), Dict{String, String}())[m[1]] = text)
    end
    return cells
end

"""
    _rin_zone_demand(path::AbstractString)::DataFrame

Zone substations of a Category Analysis RIN response and their raw adjusted maximum demand
coincident with the network's peak (MW), from template 5.4. Substations without a name or a
value are skipped.

# Arguments
- `path`: RIN response workbook.

# Returns
- `DataFrame` with `name` and `mw`.
"""
function _rin_zone_demand(path::AbstractString)::DataFrame
    cells = _xlsx_cells(path, _RIN_SHEET_PREFIX, ("B", "C", "D", "E", "F", "G"))
    out = DataFrame(name = String[], mw = Float64[])
    level, name, element, unit = "", nothing, "", ""
    for row in sort!(collect(keys(cells)))
        c = cells[row]
        cell(k) = strip(get(c, k, ""))
        if !isempty(cell("B")) && uppercase(cell("B")) != "NETWORK LEVEL"
            level = uppercase(cell("B"))
        end
        if !isempty(cell("D"))
            element, unit = cell("D"), cell("E")
            element == "Substation Rating" && (name = isempty(cell("C")) || startswith(cell("C"), "<") ? nothing : String(cell("C")))
        end
        level == "ZONE SUBSTATION" && !isnothing(name) && element == "Raw Adjusted MD" && unit == "MW" &&
            cell("F") == "Coincident" || continue
        mw = tryparse(Float64, cell("G"))
        isnothing(mw) || push!(out, (name, mw))
    end
    return out
end

# Identity words of a substation name: lower case, without voltages and stop words.
function _rin_tokens(name::AbstractString)::Set{String}
    text = replace(lowercase(name), r"[0-9]+(_[0-9]+)?\s*kv" => " ")
    return Set(String(m.match) for m in eachmatch(r"[a-z]+", text) if !(m.match in _RIN_STOPWORDS))
end

"""
    _build_dnsp_substations!(db::DuckDB.DB, raw_dir::AbstractString)

Write `DNSP_SUBSTATION`: the zone substations of every `raw_dir/rin_<key>.xlsx` response of
[`_RIN_DNSPS`](@ref), with their coincident maximum demand and the OpenStreetMap substation that
locates them. A network that names substations by code matches the `ref` of a substation in its
states (its own `operator` first); otherwise, or without a code match, the substation of its
states whose name holds every word of the RIN name and the fewest others wins, its own operator
breaking ties. An unlocated substation has an empty `osm_feature_id` and `NaN` coordinates. The table
is empty without responses.
Replaces an existing table.

# Arguments
- `db`: grid cache database holding `OSM_SUBSTATION`.
- `raw_dir`: directory of the raw downloads.
"""
function _build_dnsp_substations!(db::DuckDB.DB, raw_dir::AbstractString)
    frame = DataFrame(
        dnsp = String[], region = String[], name = String[], mw = Float64[], osm_feature_id = String[],
        lon = Float64[], lat = Float64[],
    )
    responses = [(d, joinpath(raw_dir, "rin_$(d.key).xlsx")) for d in _RIN_DNSPS]
    filter!(x -> isfile(last(x)), responses)
    if !isempty(responses) && _has_table(db, "OSM_SUBSTATION")
        osm = DataFrame(
            DuckDB.execute(
                db, "SELECT feature_id, name, ref, lower(coalesce(operator, '')) AS operator, state, lon, lat " *
                    "FROM OSM_SUBSTATION WHERE lon IS NOT NULL ORDER BY feature_id",
            ),
        )
        osm_tokens = [ismissing(n) ? Set{String}() : _rin_tokens(n) for n in osm.name]
        for (dnsp, path) in responses
            demand = try
                _rin_zone_demand(path)
            catch err
                err isa InterruptException && rethrow()
                @warn "AER RIN response of $(dnsp.key) unreadable" exception = err
                continue
            end
            rows = [i for i in 1:nrow(osm) if coalesce(osm.state[i], "") in dnsp.states]
            own(i) = any(w -> occursin(w, osm.operator[i]), dnsp.operators)
            for r in eachrow(demand)
                found = nothing
                if dnsp.coded
                    code = uppercase(first(split(r.name)))
                    refs = [i for i in rows if uppercase(coalesce(osm.ref[i], "")) == code]
                    mine = filter(own, refs)
                    found = isempty(mine) ? (isempty(refs) ? nothing : first(refs)) : first(mine)
                end
                if isnothing(found)
                    want = _rin_tokens(r.name)
                    best = 0.0
                    for i in rows
                        (!isempty(want) && issubset(want, osm_tokens[i])) || continue
                        score = length(want) / length(osm_tokens[i]) + (own(i) ? 0.25 : 0.0)
                        score > best && ((found, best) = (i, score))
                    end
                end
                if isnothing(found)
                    push!(frame, (dnsp.key, dnsp.region, r.name, r.mw, "", NaN, NaN))
                else
                    push!(frame, (dnsp.key, dnsp.region, r.name, r.mw, osm.feature_id[found], osm.lon[found], osm.lat[found]))
                end
            end
        end
    end
    _replace_grid_table!(db, "DNSP_SUBSTATION", frame)
    return
end
