# Runs `sql` on the scenario schema of the ISP cache, opened read-only and closed afterwards.
function _isp_query(db::AEMDB, scenario::Symbol, sql::AbstractString)
    schema = isp_scenario_schema(scenario)
    path = isp_cache_path(db.config)
    isfile(path) || throw(ArgumentError("no ISP cache database at $path; build it with the ISP cache build of AustralianElectricityMarketsData."))
    conn = DuckDB.DB(path; readonly = true)
    try
        return DataFrame(DuckDB.execute(conn, replace(sql, "{schema}" => schema)))
    catch err
        err isa DuckDB.QueryException && throw(ArgumentError("cannot read the ISP topology of scenario $(repr(scenario)) at $path: $(sprint(showerror, err))"))
        rethrow()
    finally
        DuckDB.close(conn)
    end
end

# Parent/child object names joined by memberships of the collection `collection` between the two classes.
function _isp_edges(db::AEMDB, scenario::Symbol, parent_class, collection, child_class)
    sql = """
    SELECT p.name AS parent, c.name AS child
    FROM {schema}.t_membership m
    JOIN {schema}.t_collection col ON col.collection_id = m.collection_id
    JOIN {schema}.t_class pc ON pc.class_id = m.parent_class_id
    JOIN {schema}.t_class cc ON cc.class_id = m.child_class_id
    JOIN {schema}.t_object p ON p.object_id = m.parent_object_id
    JOIN {schema}.t_object c ON c.object_id = m.child_object_id
    WHERE pc.name = '$parent_class' AND col.name = '$collection' AND cc.name = '$child_class'
    ORDER BY p.name, c.name
    """
    return _isp_query(db, scenario, sql)
end

const _ISP_READER_ARGUMENTS = """
# Arguments
- `db::AEMDB`: an `AEMDB` connection; the ISP cache is looked up under its `hive_location`.
- `scenario::Symbol`: ISP scenario schema of the cache, for example `:step_change`.
"""

"""
    _read_isp_nodes(db::AEMDB; scenario = :step_change)::DataFrame

Reads the `Node` objects of an ISP scenario with their `Region` (collection `Node.Region`) and whether
they are the `Reference Node` of that region.

$_ISP_READER_ARGUMENTS
# Returns
A `DataFrame` with `node`, `region` (`missing` when the node has none) and `is_reference`, ordered by node.
"""
function _read_isp_nodes(db::AEMDB; scenario::Symbol = :step_change)::DataFrame
    nodes = _isp_query(db, scenario, "SELECT o.name AS node FROM {schema}.t_object o JOIN {schema}.t_class c ON c.class_id = o.class_id WHERE c.name = 'Node' ORDER BY o.name")
    region = Dict{String, String}(String(r.parent) => String(r.child) for r in eachrow(_isp_edges(db, scenario, "Node", "Region", "Region")))
    reference = Set{String}(String.(_isp_edges(db, scenario, "Region", "Reference Node", "Node").child))
    return DataFrame(
        node = String.(nodes.node),
        region = Union{Missing, String}[get(region, String(n), missing) for n in nodes.node],
        is_reference = [String(n) in reference for n in nodes.node],
    )
end

"""
    read_isp_lines(db::AEMDB; scenario = :step_change)::DataFrame

Reads the `Line` objects of an ISP scenario with their end nodes (collections `Line.Node From` and
`Line.Node To`). A line missing either end is left out.

$_ISP_READER_ARGUMENTS
# Returns
A `DataFrame` with `line`, `node_from` and `node_to`, ordered by line.
"""
function read_isp_lines(db::AEMDB; scenario::Symbol = :step_change)::DataFrame
    from = _isp_edges(db, scenario, "Line", "Node From", "Node")
    to = _isp_edges(db, scenario, "Line", "Node To", "Node")
    joined = innerjoin(
        unique(rename(from, :parent => :line, :child => :node_from), :line),
        unique(rename(to, :parent => :line, :child => :node_to), :line); on = :line,
    )
    return DataFrame(line = String.(joined.line), node_from = String.(joined.node_from), node_to = String.(joined.node_to))[sortperm(joined.line), :]
end

"""
    read_isp_unit_nodes(db::AEMDB; scenario = :step_change)::DataFrame

Reads the node of each ISP `Generator` and `Battery` (collections `Generator.Nodes` and `Battery.Nodes`).
An object on several nodes keeps the first by name.

$_ISP_READER_ARGUMENTS
# Returns
A `DataFrame` with `unit`, `class` (`"Generator"` or `"Battery"`) and `node`, ordered by class then unit.
"""
function read_isp_unit_nodes(db::AEMDB; scenario::Symbol = :step_change)::DataFrame
    parts = DataFrame[]
    for class in ("Generator", "Battery")
        edges = unique(_isp_edges(db, scenario, class, "Nodes", "Node"), :parent)
        push!(parts, DataFrame(unit = String.(edges.parent), class = fill(class, nrow(edges)), node = String.(edges.child)))
    end
    return reduce(vcat, parts)
end

# Runs `sql` on the IASR schema of the ISP cache, opened read-only; `missing` when the cache has no such schema.
function _iasr_query(db::AEMDB, sql::AbstractString)::Union{DataFrame, Missing}
    schema = AustralianElectricityMarketsCache.ISP_IASR_SCHEMA
    path = isp_cache_path(db.config)
    isfile(path) || throw(ArgumentError("no ISP cache database at $path; build it with the ISP cache build of AustralianElectricityMarketsData."))
    conn = DuckDB.DB(path; readonly = true)
    try
        found = DataFrame(DuckDB.execute(conn, "SELECT count(*) AS n FROM information_schema.schemata WHERE schema_name = '$schema'"))
        only(found.n) == 0 && return missing
        return DataFrame(DuckDB.execute(conn, sql))
    finally
        DuckDB.close(conn)
    end
end

"""
    _read_iasr_line_limits(db::AEMDB)::Union{DataFrame, Missing}

Reads the IASR flow path transfer capability of each PLEXOS line of the ISP model from the `iasr` schema of the ISP
cache, joined through `iasr.line_flow_paths`. A line that maps to several flow paths (CNSW-SNW) takes the sum of
their limits, and a limit that is missing for any of them is missing. A line with no IASR flow path (Marinus) has no
row. The schema is loaded by `populate_iasr` of AustralianElectricityMarketsData.

# Arguments
- `db::AEMDB`: an `AEMDB` connection; the ISP cache is looked up under its `hive_location`.

# Returns
`missing` when the cache has no `iasr` schema, else a `DataFrame` with `line`, `condition` (`"peak_demand"`,
`"summer_typical"` or `"winter_reference"`), `forward_mw` and `reverse_mw` (flow in the direction of the IASR flow
path, `missing` when the workbook gives none) and `flow_paths` (the IASR paths, joined by `" + "`), ordered by
line and condition.
"""
function _read_iasr_line_limits(db::AEMDB)::Union{DataFrame, Missing}
    raw = _iasr_query(
        db, """
        SELECT m.plexos_line AS line, t.flow_path, t.condition, t.direction, t.limit_mw
        FROM iasr.line_flow_paths m JOIN iasr.transfer_capability t ON t.flow_path = m.flow_path
        ORDER BY m.plexos_line, t.condition, t.flow_path, t.direction
        """
    )
    ismissing(raw) && return missing
    total(x) = any(ismissing, x) ? missing : sum(x)
    out = @chain raw begin
        groupby([:line, :condition])
        combine(
            :flow_path => (p -> join(unique(String.(p)), " + ")) => :flow_paths,
            [:direction, :limit_mw] => ((d, l) -> total(l[d .== "forward"])) => :forward_mw,
            [:direction, :limit_mw] => ((d, l) -> total(l[d .== "reverse"])) => :reverse_mw,
        )
        select(:line, :condition, :forward_mw, :reverse_mw, :flow_paths)
        sort([:line, :condition])
    end
    return out
end

"""
    _read_iasr_line_losses(db::AEMDB)::Union{DataFrame, Missing}

Reads the IASR loss equation `loss = a F + b F^2 + c` (MW, `F` the flow in MW) of each PLEXOS line of the ISP model
from the `iasr` schema of the ISP cache, joined through `iasr.line_flow_paths`. A line with one flow path takes the
loss equation of that path; a line with several (CNSW-SNW) takes the path whose name equals the line name, if any.
The coefficients are `missing` where the line has no such loss equation or where the IASR gives the equation as
prose (Basslink, Murraylink, Terranora).

# Arguments
- `db::AEMDB`: an `AEMDB` connection; the ISP cache is looked up under its `hive_location`.

# Returns
`missing` when the cache has no `iasr` schema, else a `DataFrame` with `line`, `flow_path` (the path whose equation
applies, `missing` if none), `linear_coefficient`, `quadratic_coefficient` and `constant`, one row per line that
maps to a flow path, ordered by line.
"""
function _read_iasr_line_losses(db::AEMDB)::Union{DataFrame, Missing}
    out = _iasr_query(
        db, """
        WITH mapped AS (
            SELECT plexos_line AS line, count(*) AS n_paths, min(flow_path) AS path FROM iasr.line_flow_paths GROUP BY plexos_line
        ), keyed AS (SELECT line, CASE WHEN n_paths = 1 THEN path ELSE line END AS key FROM mapped)
        SELECT k.line, e.flow_path, e.linear_coefficient, e.quadratic_coefficient, e.constant
        FROM keyed k LEFT JOIN iasr.loss_equations e ON e.flow_path = k.key
        ORDER BY k.line
        """
    )
    return out
end
