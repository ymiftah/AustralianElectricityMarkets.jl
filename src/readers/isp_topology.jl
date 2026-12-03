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
    read_isp_nodes(db::AEMDB; scenario = :step_change)::DataFrame

Reads the `Node` objects of an ISP scenario with their `Region` (collection `Node.Region`) and whether
they are the `Reference Node` of that region.

$_ISP_READER_ARGUMENTS
# Returns
A `DataFrame` with `node`, `region` (`missing` when the node has none) and `is_reference`, ordered by node.
"""
function read_isp_nodes(db::AEMDB; scenario::Symbol = :step_change)::DataFrame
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
