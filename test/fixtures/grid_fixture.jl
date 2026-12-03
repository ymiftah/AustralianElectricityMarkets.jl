# A small nodal grid consistent with the regions and DUIDs of `create_mock_data`: 13 buses, 7 lines,
# 4 transformers and the Basslink-like DC link of mock interconnector IC2. SNOWY1 has no bus.
#   NSW1 : 1 Sydney West 330, 2 Sydney West 132, 3 Bayswater 330 (BW02 sits at Bayswater)
#   VIC1 : 4 Melbourne 330, 5 Melbourne 220 (BW01 sits at Melbourne), 6 Moorabool 330
#   QLD1 : 7 Halys 330, 8 Tarong 330 (BW03 has no coordinates)
#   SA1  : 9 Davenport 330, 10 Davenport 132 (BW04 is overridden onto bus 10)
#   TAS1 : 11 George Town 220, 12 Palmerston 220, 13 Palmerston 110 (ER01 sits at Palmerston)
# With `parallel_vic_line`, line L8 runs in parallel with L2 (Melbourne to Moorabool) with twice its reactance.
function write_mock_grid(hive_location::AbstractString; snapshot::Date = Date(2026, 12, 3), parallel_vic_line::Bool = false)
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
# DUIDs. Hand-written PLEXOS tables with the columns the topology readers query.
function write_mock_isp(hive_location::AbstractString)
    dir = joinpath(hive_location, "ISP", "2026")
    mkpath(dir)
    path = joinpath(dir, "isp.duckdb")
    rm(path; force = true)
    classes = ["System", "Region", "Node", "Line", "Generator", "Battery"]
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
    units = [("Generator", "Bw02", "N_BAY"), ("Battery", "BW01", "V_MEL"), ("Generator", "BW04", "S_DAV"), ("Generator", "ER01", "T_PAL"), ("Generator", "NOT_A_DUID", "Q_HAL")]
    append!(objects, [("Region", r) for r in regions], [("Node", n) for (n, _) in nodes], [("Line", l) for (l, _) in isp_lines], [(c, u) for (c, u, _) in units])
    object_id = Dict(o => i for (i, o) in enumerate(objects))
    collections = [
        ("System", "Nodes", "Node"), ("Node", "Region", "Region"), ("Region", "Reference Node", "Node"),
        ("Line", "Node From", "Node"), ("Line", "Node To", "Node"), ("Generator", "Nodes", "Node"), ("Battery", "Nodes", "Node"),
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
    tables = Dict(
        "t_class" => DataFrame(class_id = 1:length(classes), name = classes),
        "t_collection" => DataFrame(
            collection_id = 1:length(collections), parent_class_id = [class_id[c[1]] for c in collections],
            child_class_id = [class_id[c[3]] for c in collections], name = [c[2] for c in collections],
        ),
        "t_object" => DataFrame(object_id = 1:length(objects), class_id = [class_id[o[1]] for o in objects], name = [o[2] for o in objects]),
        "t_membership" => DataFrame(memberships),
    )
    db = DuckDB.DB(path)
    try
        DuckDB.execute(db, "CREATE SCHEMA step_change")
        for (table, df) in tables
            DuckDB.register_data_frame(db, df, "isp_df")
            DuckDB.execute(db, "CREATE TABLE step_change.$table AS SELECT * FROM isp_df")
            DuckDB.unregister_table(db, "isp_df")
        end
    finally
        DuckDB.close(db)
    end
    return path
end
