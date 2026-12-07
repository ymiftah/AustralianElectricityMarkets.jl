# A small nodal grid consistent with the regions and DUIDs of `create_mock_data`: 13 buses, 7 lines,
# 4 transformers and the Basslink-like DC link of mock interconnector IC2. SNOWY1 has no bus.
#   NSW1 : 1 Sydney West 330, 2 Sydney West 132, 3 Bayswater 330 (BW02 sits at Bayswater)
#   VIC1 : 4 Melbourne 330, 5 Melbourne 220 (BW01 sits at Melbourne), 6 Moorabool 330
#   QLD1 : 7 Halys 330, 8 Tarong 330 (BW03 has no coordinates)
#   SA1  : 9 Davenport 330, 10 Davenport 132 (BW04 is overridden onto bus 10)
#   TAS1 : 11 George Town 220, 12 Palmerston 220, 13 Palmerston 110 (ER01 sits at Palmerston)
# With `parallel_vic_line`, line L8 runs in parallel with L2 (Melbourne to Moorabool) with twice its reactance. With
# `qld_tie`, line L9 joins Sydney West 132 to Tarong, a second NSW to QLD tie beside L4 (Sydney West to Halys). With
# `tas_tie`, line L10 joins Palmerston 220 to Moorabool, an AC branch beside the DC link of mock interconnector IC2.
# `in_service` maps line ids to the `in_service_from` date of `NETWORK_LINE`, which the table has only when it is given.
function write_mock_grid(hive_location::AbstractString; snapshot::Date = Date(2026, 12, 3), parallel_vic_line::Bool = false, qld_tie::Bool = false, tas_tie::Bool = false, in_service::AbstractDict = Dict{String, Date}())
    dir = joinpath(hive_location, "GRID", Dates.format(snapshot, dateformat"yyyy-mm-dd"))
    mkpath(dir)
    path = joinpath(dir, "grid.duckdb")
    rm(path; force = true)
    sub = DataFrame(
        substation_id = ["s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9"],
        name = ["Sydney West", "Bayswater", "Melbourne Terminal", "Moorabool", "Halys", "Davenport", "George Town", "Palmerston", "Tarong"],
        lon = [150.9, 150.95, 145.0, 144.2, 153.0, 137.8, 146.8, 147.2, 151.5],
        lat = [-33.8, -32.4, -37.8, -38.0, -27.4, -32.5, -41.1, -41.7, -26.8],
        region = ["NSW1", "NSW1", "VIC1", "VIC1", "QLD1", "SA1", "TAS1", "TAS1", "QLD1"],
    )
    sub.state = ["NSW", "NSW", "VIC", "VIC", "QLD", "SA", "TAS", "TAS", "QLD"]
    sub.kind = fill("substation", nrow(sub))
    # (substation row, kV) per bus, in bus_id order.
    placement = [(1, 330), (1, 132), (2, 330), (3, 330), (3, 220), (4, 330), (5, 330), (9, 330), (6, 330), (6, 132), (7, 220), (8, 220), (8, 110)]
    buses = DataFrame(
        bus_id = 1:13,
        bus_name = ["$(sub.substation_id[p[1]])_$(p[2])kV" for p in placement],
        substation_id = [sub.substation_id[p[1]] for p in placement],
        voltage_kv = Float64[p[2] for p in placement],
        lon = [sub.lon[p[1]] for p in placement], lat = [sub.lat[p[1]] for p in placement],
        state = [sub.state[p[1]] for p in placement], region = [sub.region[p[1]] for p in placement],
        synchronous_area = [sub.state[p[1]] == "TAS" ? "TASMANIA" : "MAINLAND" for p in placement],
    )
    lines = DataFrame(
        line_id = ["L$i" for i in 1:7], name = ["line $i" for i in 1:7],
        from_bus = [1, 4, 1, 1, 7, 1, 11], to_bus = [3, 6, 6, 7, 8, 9, 12],
        voltage_kv = [330.0, 330.0, 330.0, 330.0, 330.0, 330.0, 220.0], length_km = fill(100.0, 7), circuits = fill(2, 7),
        is_cable = fill(false, 7), r_pu = fill(0.001, 7), x_pu = fill(0.01, 7), b_pu = fill(0.02, 7),
        rating_mva = [1000.0, 2000.0, 2000.0, 800.0, 600.0, 700.0, 400.0], source = fill("OSM", 7),
    )
    if parallel_vic_line
        push!(lines, ("L8", "line 8", 4, 6, 330.0, 100.0, 2, false, 0.002, 0.02, 0.02, 500.0, "OSM"))
    end
    if qld_tie
        push!(lines, ("L9", "line 9", 2, 8, 330.0, 100.0, 2, false, 0.002, 0.02, 0.02, 300.0, "OSM"))
    end
    if tas_tie
        push!(lines, ("L10", "line 10", 12, 6, 220.0, 100.0, 2, false, 0.002, 0.05, 0.02, 100.0, "OSM"))
    end
    if !isempty(in_service)
        lines.in_service_from = Union{Missing, Date}[get(in_service, id, missing) for id in lines.line_id]
    end
    transformers = DataFrame(
        transformer_id = ["T$i" for i in 1:4], from_bus = [1, 4, 9, 12], to_bus = [2, 5, 10, 13],
        primary_kv = [330.0, 330.0, 330.0, 220.0], secondary_kv = [132.0, 220.0, 132.0, 110.0],
        r_pu = fill(0.0003, 4), x_pu = fill(0.012, 4), rating_mva = fill(500.0, 4), source = fill("INFERRED", 4),
    )
    dclinks = DataFrame(
        dclink_id = ["D1"], name = ["Mock Basslink"], from_bus = [12], to_bus = [6], voltage_kv = [400.0],
        length_km = [370.0], interconnector_id = ["IC2"], rating_mw = [100.0],
    )
    participation = DataFrame(
        bus_id = [2, 3, 5, 7, 10, 13], region = ["NSW1", "NSW1", "VIC1", "QLD1", "SA1", "TAS1"],
        weight = [0.6, 0.4, 1.0, 1.0, 1.0, 1.0], method = fill("equal", 6),
    )
    facilities = DataFrame(
        facility_code = ["F1", "F2", "F3", "F4"], unit_code = ["BW01", "BW02", "ER01", "BW04"],
        facility_name = ["Mock one", "Bayswater", "Mock three", "Mock four"], fueltech = fill("x", 4), status = fill("operating", 4),
        capacity_mw = fill(100.0, 4), lon = [145.02, 150.96, 147.19, 137.8], lat = [-37.82, -32.41, -41.7, -32.5],
    )
    db = DuckDB.DB(path)
    try
        for (table, df) in (
                "NETWORK_SUBSTATION" => sub, "NETWORK_BUS" => buses, "NETWORK_LINE" => lines,
                "NETWORK_TRANSFORMER" => transformers, "NETWORK_DCLINK" => dclinks,
                "LOAD_PARTICIPATION" => participation, "OE_FACILITY" => facilities,
            )
            DuckDB.register_data_frame(db, df, "grid_df")
            DuckDB.execute(db, "CREATE TABLE $table AS SELECT * FROM grid_df")
            DuckDB.unregister_table(db, "grid_df")
        end
    finally
        DuckDB.close(db)
    end
    return path
end

# An ISP cache whose `step_change` schema matches the mock grid: eight nodes over the five regions, seven
# lines (six AC and Basslink between Palmerston and Moorabool), and Generator/Battery objects named after
# DUIDs. Hand-written PLEXOS tables with the columns the topology readers query, plus a few data rows
# (line flows and losses, node loads, unit capacities, timeslices) for the validation script. With `iasr` the
# database also has the `iasr` schema of `populate_iasr`: NSW_INT maps to two flow paths and has a loss equation
# under its own name, NSW-VIC has asymmetric limits and a loss equation, VIC_INT has no reverse limit at peak
# demand and a prose loss equation, TAS_INT has no loss row, Basslink (DC) maps to TAS-SEV, and NSW-QLD and
# Orphan map to nothing.
function write_mock_isp(hive_location::AbstractString; iasr::Bool = true, extra_lines::Bool = false)
    dir = joinpath(hive_location, "ISP", "2026")
    mkpath(dir)
    path = joinpath(dir, "isp.duckdb")
    rm(path; force = true)
    classes = ["System", "Region", "Node", "Line", "Generator", "Battery", "Timeslice", "Data File"]
    class_id = Dict(c => i for (i, c) in enumerate(classes))
    objects = Tuple{String, String}[("System", "NEM")]
    regions = ["NSW", "VIC", "QLD", "SA", "TAS"]
    nodes = ["N_SYD" => "NSW", "N_BAY" => "NSW", "V_MEL" => "VIC", "V_MOO" => "VIC", "Q_HAL" => "QLD", "S_DAV" => "SA", "T_GT" => "TAS", "T_PAL" => "TAS"]
    refs = ["NSW" => "N_SYD", "VIC" => "V_MEL", "QLD" => "Q_HAL", "SA" => "S_DAV", "TAS" => "T_GT"]
    isp_lines = [
        "NSW_INT" => ("N_SYD", "N_BAY"), "NSW-VIC" => ("N_SYD", "V_MOO"), "NSW-QLD" => ("N_SYD", "Q_HAL"),
        "VIC_INT" => ("V_MEL", "V_MOO"), "TAS_INT" => ("T_GT", "T_PAL"), "Basslink" => ("T_PAL", "V_MOO"),
        "Orphan" => ("N_BAY", "V_MEL"),
    ]
    # `extra_lines`: NSW-QLD2 beside NSW-QLD on one node pair, and Aaa and IC2 beside Basslink (whose DC link has the
    # interconnector id IC2, so it belongs to IC2 although Aaa sorts first).
    extra_lines && append!(isp_lines, ["NSW-QLD2" => ("N_SYD", "Q_HAL"), "Aaa" => ("T_PAL", "V_MOO"), "IC2" => ("T_PAL", "V_MOO")])
    units = [("Generator", "Bw02", "N_BAY"), ("Battery", "BW01", "V_MEL"), ("Generator", "BW04", "S_DAV"), ("Generator", "ER01", "T_PAL"), ("Generator", "NOT_A_DUID", "Q_HAL")]
    append!(
        objects, [("Region", r) for r in regions], [("Node", n) for (n, _) in nodes], [("Line", l) for (l, _) in isp_lines], [(c, u) for (c, u, _) in units],
        [(c, "$r $k") for r in ("NSW", "VIC") for (c, k) in (("Timeslice", "Hot Day"), ("Timeslice", "Typical Summer"), ("Timeslice", "Winter"))],
        [("Timeslice", "Winter"), ("Timeslice", "Summer"), ("Data File", "V_MEL_load")],
    )
    object_id = Dict(o => i for (i, o) in enumerate(objects))
    collections = [
        ("System", "Nodes", "Node"), ("Node", "Region", "Region"), ("Region", "Reference Node", "Node"),
        ("Line", "Node From", "Node"), ("Line", "Node To", "Node"), ("Generator", "Nodes", "Node"), ("Battery", "Nodes", "Node"),
        ("System", "Lines", "Line"), ("System", "Generators", "Generator"), ("System", "Batteries", "Battery"),
        ("System", "Timeslices", "Timeslice"), ("System", "Data Files", "Data File"),
    ]
    collection_id = Dict(c => i for (i, c) in enumerate(collections))
    memberships = NamedTuple[]
    link(parent, collection, child) = push!(
        memberships, (
            membership_id = length(memberships) + 1, parent_class_id = class_id[parent[1]], parent_object_id = object_id[parent],
            collection_id = collection_id[(parent[1], collection, child[1])], child_class_id = class_id[child[1]], child_object_id = object_id[child],
        )
    )
    for (n, r) in nodes
        link(("System", "NEM"), "Nodes", ("Node", n))
        link(("Node", n), "Region", ("Region", r))
    end
    for (r, n) in refs
        link(("Region", r), "Reference Node", ("Node", n))
    end
    for (l, (a, b)) in isp_lines
        link(("Line", l), "Node From", ("Node", a))
        link(("Line", l), "Node To", ("Node", b))
    end
    for (c, u, n) in units
        link((c, u), "Nodes", ("Node", n))
    end
    for o in objects
        collection = get(Dict("Line" => "Lines", "Generator" => "Generators", "Battery" => "Batteries", "Timeslice" => "Timeslices", "Data File" => "Data Files"), o[1], nothing)
        isnothing(collection) || link(("System", "NEM"), collection, o)
    end
    # PLEXOS properties live on the System membership of the object's class.
    properties = [
        ("Max Flow", "Lines", "1e30"), ("Min Flow", "Lines", "-1e30"), ("Loss Incr", "Lines", "0"), ("Loss Incr Back", "Lines", "0"),
        ("Loss Base", "Lines", "0"), ("Marginal Loss Factor", "Lines", "1"), ("Load", "Nodes", "0"), ("Max Capacity", "Generators", "0"),
        ("Units", "Generators", "1"), ("Max Power", "Batteries", "0"), ("Units", "Batteries", "1"), ("Include", "Timeslices", "0"),
    ]
    child_class = Dict("Lines" => "Line", "Nodes" => "Node", "Generators" => "Generator", "Batteries" => "Battery", "Timeslices" => "Timeslice")
    property_id = Dict((n, c) => i for (i, (n, c, _)) in enumerate(properties))
    data = NamedTuple[]
    date_from, date_to, band, tag, text = NamedTuple[], NamedTuple[], NamedTuple[], NamedTuple[], NamedTuple[]
    function put(class, collection, object, property, value; from = nothing, to = nothing, band_id = nothing, tagged = nothing, text_value = nothing)
        membership = only(m for m in memberships if m.collection_id == collection_id[("System", collection, class)] && m.child_object_id == object_id[(class, object)])
        id = length(data) + 1
        push!(data, (data_id = id, membership_id = membership.membership_id, property_id = property_id[(property, collection)], value = value))
        isnothing(from) || push!(date_from, (data_id = id, date = from))
        isnothing(to) || push!(date_to, (data_id = id, date = to))
        isnothing(band_id) || push!(band, (data_id = id, band_id = band_id))
        isnothing(tagged) || push!(tag, (data_id = id, object_id = object_id[tagged], action_id = 0))
        isnothing(text_value) || push!(text, (class_id = class_id[class], data_id = id, value = text_value))
        return
    end
    # As in the ISP cache, Max Flow and Min Flow are tagged to one timeslice per condition and have no band row.
    function flow!(line, region, max_flow, min_flow = nothing; from = nothing, to = nothing)
        for k in ("Hot Day", "Typical Summer", "Winter")
            isnothing(max_flow) || put("Line", "Lines", line, "Max Flow", max_flow; from, to, tagged = ("Timeslice", "$region $k"))
            isnothing(min_flow) || put("Line", "Lines", line, "Min Flow", min_flow; from, to, tagged = ("Timeslice", "$region $k"))
        end
        return
    end
    for (l, v) in ["NSW_INT" => "1000", "NSW-VIC" => "2000", "NSW-QLD" => "600", "TAS_INT" => "400"]
        flow!(l, "NSW", v, nothing)
    end
    flow!("VIC_INT", "VIC", "2500", "-2400")
    flow!("NSW_INT", "NSW", nothing, "-1000")
    flow!("NSW-QLD", "NSW", nothing, "-3150"; from = "2041-07-01 00:00:00") # a later augmentation, not in force at the horizon
    flow!("NSW-QLD", "NSW", nothing, "-1450")
    flow!("Basslink", "VIC", "478"; to = "2025-12-31 00:00:00") # an expired baseline
    flow!("Basslink", "VIC", "500", "-478"; from = "2026-01-01 00:00:00")
    flow!("Basslink", "VIC", "900"; from = "2030-01-01 00:00:00")
    flow!("Orphan", "NSW", "100", nothing)
    put("Line", "Lines", "VIC_INT", "Loss Incr", "0.03")
    put("Line", "Lines", "VIC_INT", "Loss Incr Back", "0.03")
    put("Line", "Lines", "NSW_INT", "Loss Base", "0.002")
    put("Line", "Lines", "NSW-QLD", "Marginal Loss Factor", "0.98")
    for (n, v) in ["N_SYD" => "600", "N_BAY" => "400", "Q_HAL" => "1000", "S_DAV" => "500", "T_GT" => "100", "T_PAL" => "200"]
        put("Node", "Nodes", n, "Load", v)
    end
    put("Node", "Nodes", "V_MEL", "Load", "0"; tagged = ("Data File", "V_MEL_load"))
    put("Node", "Nodes", "N_BAY", "Load", "999"; band_id = 2) # a banded record is not band 1
    for (u, v) in ["Bw02" => "700", "BW04" => "300", "ER01" => "100", "NOT_A_DUID" => "50"]
        put("Generator", "Generators", u, "Max Capacity", v)
    end
    put("Generator", "Generators", "ER01", "Units", "0")
    put("Battery", "Batteries", "BW01", "Max Power", "200")
    put("Timeslice", "Timeslices", "Winter", "Include", "-1"; text_value = "M4-10")
    put("Timeslice", "Timeslices", "Summer", "Include", "-1"; text_value = "M1-3,11,12")
    tables = Dict(
        "t_class" => DataFrame(class_id = 1:length(classes), name = classes),
        "t_collection" => DataFrame(
            collection_id = 1:length(collections), parent_class_id = [class_id[c[1]] for c in collections],
            child_class_id = [class_id[c[3]] for c in collections], name = [c[2] for c in collections],
        ),
        "t_object" => DataFrame(object_id = 1:length(objects), class_id = [class_id[o[1]] for o in objects], name = [o[2] for o in objects]),
        "t_membership" => DataFrame(memberships),
        "t_property" => DataFrame(
            property_id = 1:length(properties), name = [p[1] for p in properties], collection_id = [collection_id[("System", p[2], child_class[p[2]])] for p in properties],
            default_value = [p[3] for p in properties], is_multi_band = fill(false, length(properties)), max_band_id = fill(1, length(properties)),
        ),
        "t_data" => DataFrame(data),
        "t_date_from" => DataFrame(date_from; copycols = true),
        "t_date_to" => DataFrame(date_to; copycols = true),
        "t_band" => DataFrame(band; copycols = true),
        "t_tag" => DataFrame(tag; copycols = true),
        "t_text" => DataFrame(text; copycols = true),
    )
    db = DuckDB.DB(path)
    try
        DuckDB.execute(db, "CREATE SCHEMA step_change")
        for (table, df) in tables
            DuckDB.register_data_frame(db, df, "isp_df")
            DuckDB.execute(db, "CREATE TABLE step_change.$table AS SELECT * FROM isp_df")
            DuckDB.unregister_table(db, "isp_df")
        end
        if iasr
            DuckDB.execute(db, "CREATE SCHEMA iasr")
            for (table, df) in pairs(mock_iasr_tables())
                DuckDB.register_data_frame(db, df, "isp_df")
                DuckDB.execute(db, "CREATE TABLE iasr.$table AS SELECT * FROM isp_df")
                DuckDB.unregister_table(db, "isp_df")
            end
        end
    finally
        DuckDB.close(db)
    end
    return path
end

# The tables of the `iasr` schema of the mock ISP cache, as `populate_iasr` writes them. Limits are
# (peak_demand, summer_typical, winter_reference) per direction.
function mock_iasr_tables()
    conditions = ["peak_demand", "summer_typical", "winter_reference"]
    capability = DataFrame(flow_path = String[], direction = String[], condition = String[], limit_mw = Union{Float64, Missing}[], note = Union{String, Missing}[])
    for (path, forward, reverse) in [
                ("NSW_INT-NTH", [600, 700, 800], [500, 550, 580]), ("NSW_INT-STH", [300, 300, 300], [200, 200, 200]),
                ("NSW-VIC", [1500, 1600, 1700], [900, 1000, 1100]), ("VIC_INT", [2200, 2200, 2200], [missing, 2100, 2100]),
                ("TAS_INT", [350, 350, 350], [400, 400, 400]), ("TAS-SEV", [594, 594, 594], [478, 478, 478]),
            ], (direction, limits) in (("forward", forward), ("reverse", reverse)), (condition, limit) in zip(conditions, limits)
        push!(capability, (path, direction, condition, ismissing(limit) ? missing : Float64(limit), missing))
    end
    losses = DataFrame(
        flow_path = ["NSW_INT", "NSW-VIC", "VIC_INT", "TAS-SEV"], from_node = ["A", "A", "A", "A"], to_node = ["B", "B", "B", "B"],
        loss_equation = ["= -0.01 *X + 2e-05*X^2", "= -0.02 *X + 4e-05*X^2", "prose", "prose"], mlf_equation = fill("", 4),
        linear_coefficient = Union{Float64, Missing}[-0.01, -0.02, missing, missing],
        quadratic_coefficient = Union{Float64, Missing}[2.0e-5, 4.0e-5, missing, missing],
        constant = Union{Float64, Missing}[0.0, 0.0, missing, missing],
        from_loss_proportion = fill(0.5, 4), to_loss_proportion = fill(0.5, 4),
    )
    links = DataFrame(
        plexos_line = ["NSW_INT", "NSW_INT", "NSW-VIC", "VIC_INT", "TAS_INT", "Basslink"],
        flow_path = ["NSW_INT-NTH", "NSW_INT-STH", "NSW-VIC", "VIC_INT", "TAS_INT", "TAS-SEV"],
    )
    return (
        transfer_capability = capability, loss_equations = losses,
        flow_paths = DataFrame(flow_path = ["NSW-VIC"], definition = ["x"]),
        reference_nodes = DataFrame(region = ["New South Wales"], subregion_name = ["Central NSW"], isp_node = ["CNSW"], reference_node = ["Sydney West 330 kV"]),
        line_flow_paths = links,
    )
end
