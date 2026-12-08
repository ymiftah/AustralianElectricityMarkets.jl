# Grid topology tests: geometry helpers, parameters and the raw-tables-to-network build.

const _G = AustralianElectricityMarketsData

_gt_query(con, sql) = DataFrame(DuckDB.execute(con, sql))

function _gt_stage!(con, table, frame, casts = Dict{String, String}())
    frame = copy(frame)
    for (c, t) in casts
        endswith(t, "[]") && (frame[!, c] = [ismissing(v) ? missing : "[" * join(v, ",") * "]" for v in frame[!, c]])
    end
    DuckDB.register_data_frame(con, frame, "_gt_stage")
    projection = join(
        (
            haskey(casts, c) ? "CAST(\"$c\" AS $(casts[c])) AS \"$c\"" : "\"$c\""
                for c in names(frame)
        ), ", "
    )
    DuckDB.execute(con, "CREATE OR REPLACE TABLE $table AS SELECT $projection FROM _gt_stage")
    DuckDB.unregister_table(con, "_gt_stage")
    return nothing
end

const _GT_LINE_CASTS = Dict("node_ids" => "BIGINT[]", "lons" => "DOUBLE[]", "lats" => "DOUBLE[]")
const _GT_STR = Union{Missing, String}

# Square ring of half-width `h` degrees around a centre.
_gt_ring(lon, lat, h = 0.001) =
    ([lon - h, lon + h, lon + h, lon - h, lon - h], [lat - h, lat - h, lat + h, lat + h, lat - h])

function _gt_substation(id, name, lon, lat, state; ring = true, kind = "transmission", voltage = missing)
    rl, ra = ring ? _gt_ring(lon, lat) : (Float64[], Float64[])
    return (
        feature_id = id, name = name, ref = missing, operator = missing, voltage = voltage,
        substation = kind, lon = lon, lat = lat, ring_lons = rl, ring_lats = ra, state = state,
    )
end

function _gt_way(
        id, nodes, lons, lats; voltage = missing, circuits = missing, name = missing,
        power = "line", frequency = missing, state = "NSW"
    )
    return (
        osm_id = id, power = power, name = name, ref = missing, operator = missing,
        voltage = voltage, circuits = circuits, cables = missing, frequency = frequency,
        location = missing, node_ids = nodes, lons = lons, lats = lats, state = state,
    )
end

function _gt_frame(rows)
    frame = DataFrame(rows)
    for c in names(frame)
        eltype(frame[!, c]) === Missing && (frame[!, c] = Vector{_GT_STR}(missing, nrow(frame)))
    end
    return frame
end

# Synthetic grid near (150, -33): substations A..H, V (VIC converter), T (TAS converter), an island F-G.
function _gt_build_raw!(con)
    subs = [
        _gt_substation("w1", "Alpha", 150.0, -33.0, "NSW"),
        _gt_substation("w2", missing, 150.2, -33.0, "NSW"),
        _gt_substation("w3", "Charlie", 150.4, -33.0, "NSW"),
        _gt_substation("w4", "Delta", 150.2, -33.2, "NSW"),
        _gt_substation("n5", "Echo", 150.4, -33.2, "NSW"; ring = false),
        _gt_substation("n6", "Hotel", 150.0, -33.2, "NSW"; ring = false),
        _gt_substation("n7", "Foxtrot", 150.0, -33.5, "NSW"; ring = false),
        _gt_substation("n8", "Golf", 150.2, -33.5, "NSW"; ring = false),
        _gt_substation("w9", "Victor", 150.6, -33.0, "VIC"; kind = "converter"),
        _gt_substation("w10", "Tango", 150.8, -33.0, "TAS"; kind = "converter"),
    ]
    _gt_stage!(
        con, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        # A-B, double circuit
        _gt_way(1, [1001, 1002, 1003], [150.0, 150.1, 150.2], [-33.0, -33.0, -33.0]; voltage = "330000", circuits = "2"),
        # A-C through the tee node 2002, which way 3 shares on its way to D
        _gt_way(2, [2001, 2002, 2003], [150.0, 150.2, 150.4], [-33.0, -33.1, -33.0]; voltage = "330000", circuits = "1"),
        _gt_way(3, [2002, 3002], [150.2, 150.2], [-33.1, -33.2]; voltage = "330000", circuits = "1"),
        # C-E at two voltages
        _gt_way(4, [4001, 4002, 4003], [150.4, 150.4, 150.4], [-33.0, -33.1, -33.2]; voltage = "330000;132000", circuits = "2;1"),
        # D-H ending 300 m short of Hotel
        _gt_way(5, [5001, 5002, 5003], [150.2, 150.1, 150.0032], [-33.2, -33.2, -33.2]; voltage = "330000"),
        # A south to nowhere: 5.5 km from any substation
        _gt_way(6, [6001, 6002], [150.0, 150.0], [-33.0, -33.05]; voltage = "330000"),
        # 33 kV, dropped
        _gt_way(7, [7001, 7002], [150.0, 150.2], [-33.0, -33.0]; voltage = "33000"),
        # island F-G
        _gt_way(8, [8001, 8002], [150.0, 150.2], [-33.5, -33.5]; voltage = "330000"),
        # Basslink, Victor to Tango
        _gt_way(9, [9001, 9002], [150.6, 150.8], [-33.0, -33.0]; voltage = "400000", frequency = "0", name = "Basslink", power = "cable", state = "TAS"),
        # C-V
        _gt_way(10, [10001, 10002], [150.4, 150.6], [-33.0, -33.0]; voltage = "330000"),
        # D-E without a voltage tag; a GA line covers it
        _gt_way(11, [11001, 11002, 11003], [150.2, 150.3, 150.4], [-33.2, -33.2, -33.2]),
    ]
    _gt_stage!(con, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    ga_lines = _gt_frame(
        [
            (
                ga_guid = "ga-fill", part = 0, name = "Delta Echo", capacitykv = 330.0,
                operationalstatus = "In Service", state = "NSW", class = "Transmission",
                lons = [150.2, 150.4], lats = [-33.2, -33.2],
            ),
            (
                ga_guid = "ga-only", part = 0, name = "Bravo Charlie", capacitykv = 330.0,
                operationalstatus = "In Service", state = "NSW", class = "Underground",
                lons = [150.205, 150.395], lats = [-33.0, -33.0],
            ),
            # an HVDC link drawn beside the OSM one: never an AC line
            (
                ga_guid = "ga-dc", part = 0, name = "Victor to Tango", capacitykv = 400.0,
                operationalstatus = "In Service", state = "TAS", class = "Underground",
                lons = [150.6, 150.8], lats = [-33.004, -33.004],
            ),
        ]
    )
    _gt_stage!(con, "GA_LINE", ga_lines, Dict("lons" => "DOUBLE[]", "lats" => "DOUBLE[]"))
    ga_subs = _gt_frame(
        [
            (
                ga_guid = "gas-b", name = "Bravo", voltagekv = 330.0,
                operationalstatus = "In Service", state = "NSW", class = "Substation",
                lon = 150.2005, lat = -33.0,
            ),
        ]
    )
    _gt_stage!(con, "GA_SUBSTATION", ga_subs)
    return nothing
end

_gt_metric(report, name) = only(report[report.metric .== name, :value])

@testset "grid geometry" begin
    @test _G._haversine_km(0.0, 0.0, 0.0, 1.0) ≈ 111.195 atol = 0.01
    @test _G._haversine_km(-0.1278, 51.5074, 2.3522, 48.8566) ≈ 343.5 atol = 1.0
    @test _G._polyline_length_km([0.0, 0.0, 0.0], [0.0, 1.0, 2.0]) ≈ 2 * 111.195 atol = 0.02

    ring_lons = [0.0, 1.0, 1.0, 0.0]
    ring_lats = [0.0, 0.0, 1.0, 1.0]
    @test _G._point_in_ring(0.5, 0.5, ring_lons, ring_lats)
    @test !_G._point_in_ring(1.5, 0.5, ring_lons, ring_lats)
    @test _G._point_ring_distance_km(0.5, 0.5, ring_lons, ring_lats) == 0.0
    inner = _G._point_ring_distance_km(1.001, 0.5, ring_lons, ring_lats)
    @test inner ≈ 0.001 * 111.195 * cos(deg2rad(0.5)) atol = 0.001

    # 0.01 degrees north of a west-east segment on the equator
    @test _G._point_segment_distance_km(0.5, 0.01, 0.0, 0.0, 1.0, 0.0) ≈ 1.11195 atol = 0.001
    # past the segment end the distance is to the end point
    @test _G._point_segment_distance_km(1.01, 0.0, 0.0, 0.0, 1.0, 0.0) ≈ 1.11195 atol = 0.001

    sl, sa = _G._sample_polyline([0.0, 0.0], [0.0, 0.1], 1.0)
    @test length(sl) == 13
    @test first(sa) == 0.0 && last(sa) ≈ 0.1
    index = _G._PolylineIndex([[0.0, 0.0]], [[0.0, 0.1]])
    @test _G._coverage_fraction(sl, sa, index, 0.2) == 1.0
    @test _G._coverage_fraction(sl .+ 0.01, sa, index, 0.2) == 0.0
    @test _G._nearest_polyline(index, 0.001, 0.05, 0.5)[2] == 1
    @test _G._nearest_polyline(index, 0.1, 0.05, 0.5)[2] == 0
end

@testset "grid parameters" begin
    unscaled = Dict{String, Float64}()
    p = _G._line_parameters(330.0, 10.0, 2, false; resistance_scale = unscaled)
    zbase = 330.0^2 / 100
    @test p.x_pu ≈ 0.32 * 10 / 2 / zbase
    @test p.r_pu ≈ 0.03 * 10 / 2 / zbase
    @test p.b_pu ≈ 2pi * 50 * 11.0e-9 * 10 * 2 * zbase
    @test p.rating_mva ≈ 2 * sqrt(3) * 330 * 2.3
    # nearest voltage: 345 kV uses the 330 row, 230 kV the 220 row
    @test _G._line_parameters(345.0, 1.0, 1, false).x_pu ≈ 0.32 / (345.0^2 / 100)
    @test _G._line_parameters(230.0, 1.0, 1, false).rating_mva ≈ sqrt(3) * 230 * 1.17
    c = _G._line_parameters(132.0, 5.0, 1, true)
    @test c.x_pu ≈ 0.12 * 5 / (132.0^2 / 100)
    @test c.rating_mva ≈ sqrt(3) * 132 * 0.8
    # transformer table: exact pair, own-base reactance on the 100 MVA base, X/R, units from connected capacity
    t = _G._transformer_parameters(132.0, 66.0, 50.0; resistance_scale = unscaled)
    @test t.units == 1 && t.rating_mva == 65.0 && t.x_pu ≈ 0.12 * 100 / 65 && t.r_pu ≈ t.x_pu / 35
    t3 = _G._transformer_parameters(132.0, 66.0, 200.0; resistance_scale = unscaled)
    @test t3.units == 3 && t3.rating_mva == 195.0 && t3.x_pu ≈ t.x_pu / 3
    @test _G._transformer_parameters(132.0, 66.0, 1.0e6).units == 8
    @test _G._transformer_parameters(132.0, 66.0, 0.0).units == 1
    # AEMO's unit count and rating override the inference; a count without a rating uses the typical unit
    a = _G._transformer_parameters(275.0, 132.0, 0.0; units = 2, rating_mva = 600.0, resistance_scale = unscaled)
    @test a.units == 2 && a.rating_mva == 600.0 && a.x_pu ≈ 0.14 * 100 / 600 && a.r_pu ≈ a.x_pu / 50
    @test _G._transformer_parameters(275.0, 132.0, 0.0; units = 2).rating_mva == 400.0
    # nearest pair fallback: 345/138 kV reads the 330/132 row, 500/230 the 500/220 row
    @test _G._transformer_pair_row(345.0, 138.0).hv == 330.0 && _G._transformer_pair_row(345.0, 138.0).lv == 132.0
    @test _G._transformer_pair_row(500.0, 230.0).lv == 220.0 && _G._transformer_pair_row(500.0, 230.0).hv == 500.0
    # autotransformer reduction: 1 - LV/HV clamped to [0.20, 0.65] below ratio 3 with both sides at 220 kV or more
    @test _G._autotransformer_factor(500.0, 330.0) ≈ 1 - 330 / 500
    @test _G._autotransformer_factor(330.0, 275.0) == 0.2
    @test _G._autotransformer_factor(500.0, 220.0) ≈ 1 - 220 / 500
    @test _G._autotransformer_factor(500.0, 66.0) == 1.0 && _G._autotransformer_factor(330.0, 132.0) == 1.0
    @test _G._autotransformer_factor(900.0, 310.0) == 0.65
    b = _G._transformer_parameters(500.0, 330.0, 2400.0; resistance_scale = unscaled)
    @test b.units == 2 && b.x_pu ≈ 0.18 * (1 - 330 / 500) * 100 / 2400
    # resistance scale: one factor per class multiplies r only; an absent class keeps the table value
    scale = Dict("330" => 0.5, "cable" => 2.0, "transformer" => 0.25)
    ps = _G._line_parameters(330.0, 10.0, 2, false; resistance_scale = scale)
    @test ps.r_pu ≈ 0.5 * p.r_pu && ps.x_pu == p.x_pu && ps.rating_mva == p.rating_mva
    @test _G._line_parameters(345.0, 10.0, 2, false; resistance_scale = scale).r_pu ≈ 0.5 * 0.03 * 10 / 2 / (345.0^2 / 100)
    @test _G._line_parameters(132.0, 5.0, 1, true; resistance_scale = scale).r_pu ≈ 2 * 0.03 * 5 / (132.0^2 / 100)
    @test _G._line_parameters(132.0, 5.0, 1, false; resistance_scale = scale).r_pu ≈ 0.1 * 5 / (132.0^2 / 100)
    @test _G._transformer_parameters(132.0, 66.0, 50.0; resistance_scale = scale).r_pu ≈ 0.25 * t.r_pu
    # the default scale is the documented RESISTANCE_SCALE
    @test _G._line_parameters(275.0, 10.0, 1, false).r_pu ≈ _G.RESISTANCE_SCALE["275"] * 0.04 * 10 / (275.0^2 / 100)
end

@testset "grid attribute parsing" begin
    @test _G._parse_voltages("330000;132000") == [330.0, 132.0]
    @test _G._parse_voltages("22000;415") ≈ [22.0, 0.415] && _G._parse_voltages("132") == [132.0]
    @test _G._circuits_per_voltage("2;1", missing, 2) == [2, 1]
    @test _G._circuits_per_voltage("3", missing, 2) == [1, 1]
    @test _G._circuits_per_voltage("4", missing, 2) == [2, 2]
    @test _G._circuits_per_voltage(missing, "6", 1) == [2]
    @test _G._circuits_per_voltage(missing, missing, 1) == [1]
    # A listed way takes its corrected circuit count over its tags.
    frame = _gt_frame([_gt_way(7, [1, 2], [150.0, 150.1], [-33.0, -33.0]; voltage = "132000;66000", circuits = "1;1")])
    corrected, _ = _G._parse_osm_lines(frame; corrections = Dict{Int64, Int}(7 => 2))
    @test [w.circuits for w in corrected] == [2, 2]
    @test [w.circuits for w in first(_G._parse_osm_lines(frame))] == [1, 1]
    @test _G._is_dc_way("0", missing)
    @test _G._is_dc_way(missing, "Murraylink cable")
    @test !_G._is_dc_way("50", "Alpha-Bravo")
    @test !_G._is_dc_way(missing, missing)
end

@testset "grid network build" begin
    db = DuckDB.DB()
    _gt_build_raw!(db)
    @test _G._build_network!(db) === nothing

    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    substation = _gt_query(db, "SELECT * FROM NETWORK_SUBSTATION ORDER BY substation_id")
    bus = _gt_query(db, "SELECT * FROM NETWORK_BUS ORDER BY bus_id")
    line = _gt_query(db, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
    transformer = _gt_query(db, "SELECT * FROM NETWORK_TRANSFORMER")
    dclink = _gt_query(db, "SELECT * FROM NETWORK_DCLINK")

    @testset "counts and report" begin
        @test nrow(bus) == 12
        @test nrow(line) == 11
        @test nrow(transformer) == 2
        @test nrow(dclink) == 1
        @test nrow(substation) == 10
        @test _gt_metric(report, "osm_lines_read") == 11
        @test _gt_metric(report, "lines_without_voltage") == 1
        @test _gt_metric(report, "voltage_filled_from_ga") == 1
        @test _gt_metric(report, "ga_lines_added") == 1
        @test _gt_metric(report, "dangling_ends_snapped") == 1
        @test _gt_metric(report, "dangling_ends_unresolved") == 1
        @test _gt_metric(report, "components_dropped") == 1
        @test _gt_metric(report, "buses_dropped") == 2
        @test _gt_metric(report, "buses") == nrow(bus) && _gt_metric(report, "lines") == nrow(line)
        @test _gt_metric(report, "transformers") == nrow(transformer) && _gt_metric(report, "dclinks") == nrow(dclink)
        @test _gt_metric(report, "circuit_km_132") ≈ 2 * _G._haversine_km(150.4, -33.0, 150.4, -33.1) atol = 1.0e-6
        for kv in (132.0, 330.0)
            at_kv = line[line.voltage_kv .== kv, :]
            @test _gt_metric(report, "circuit_km_$(Int(kv))") ≈ sum(at_kv.circuits .* at_kv.length_km)
        end
    end

    @testset "column types and keys" begin
        types = _gt_query(db, "DESCRIBE NETWORK_LINE")
        @test only(types[types.column_name .== "osm_ids", :column_type]) == "BIGINT[]"
        types = _gt_query(db, "DESCRIBE NETWORK_DCLINK")
        @test only(types[types.column_name .== "osm_ids", :column_type]) == "BIGINT[]"
        types = _gt_query(db, "DESCRIBE NETWORK_BUS")
        @test only(types[types.column_name .== "bus_id", :column_type]) == "INTEGER"
        @test bus.bus_id == collect(1:nrow(bus))
        @test allunique(bus.bus_name)
        @test allunique(line.line_id)
        @test "Alpha" in skipmissing(substation.name)
    end

    @testset "substations and buses" begin
        names = Set(bus.bus_name)
        @test "w1_330kV" in names && "w3_330kV" in names && "w3_132kV" in names
        @test "n5_132kV" in names && "w10_400kV" in names
        @test !("n7_330kV" in names)
        # junctions: the tee and the unresolved line end
        @test sort(substation[substation.kind .== "junction", :substation_id]) == ["J2002", "J6002"]
        @test only(substation[substation.substation_id .== "w9", :kind]) == "converter"
        # the unnamed Bravo substation takes the GA name and guid
        b = only(eachrow(substation[substation.substation_id .== "w2", :]))
        @test b.name == "Bravo" && b.ga_guid == "gas-b"
        tango = only(eachrow(bus[bus.substation_id .== "w10", :]))
        @test tango.region == "TAS1" && tango.synchronous_area == "TASMANIA" && tango.voltage_kv == 400.0
        victor = only(eachrow(bus[bus.substation_id .== "w9", :]))
        @test victor.region == "VIC1" && victor.synchronous_area == "MAINLAND"
        @test all(bus[bus.state .== "NSW", :region] .== "NSW1")
    end

    @testset "lines and parameters" begin
        busname = Dict(bus.bus_id .=> bus.bus_name)
        # way 1: A-B, 330 kV, two circuits
        ab = only(eachrow(line[[1 in ids for ids in line.osm_ids], :]))
        len = 2 * _G._haversine_km(150.0, -33.0, 150.1, -33.0)
        zbase = 330.0^2 / 100
        @test ab.length_km ≈ len
        @test ab.circuits == 2
        @test ab.x_pu ≈ 0.32 * len / 2 / zbase
        @test ab.r_pu ≈ _G.RESISTANCE_SCALE["330"] * 0.03 * len / 2 / zbase
        @test ab.rating_mva ≈ 2 * sqrt(3) * 330 * 2.3
        @test Set([busname[ab.from_bus], busname[ab.to_bus]]) == Set(["w1_330kV", "w2_330kV"])
        @test ab.source == "OSM" && ab.voltage_source == "OSM"

        # the tee splits way 2 into A-J and J-C, and way 3 joins J to D
        tee = line[[2 in ids || 3 in ids for ids in line.osm_ids], :]
        @test nrow(tee) == 3
        @test all(l -> "J2002_330kV" in (busname[l.from_bus], busname[l.to_bus]), eachrow(tee))
        half = _G._haversine_km(150.0, -33.0, 150.2, -33.1)
        @test any(l -> isapprox(l.length_km, half), eachrow(tee))

        # way 4: one 330 kV double circuit and one 132 kV single circuit between C and E
        ce = line[[4 in ids for ids in line.osm_ids], :]
        @test sort(ce.voltage_kv) == [132.0, 330.0]
        @test sort(ce.circuits) == [1, 2]
        l132 = only(eachrow(ce[ce.voltage_kv .== 132.0, :]))
        @test l132.rating_mva ≈ sqrt(3) * 132 * 0.63
        @test l132.x_pu ≈ 0.4 * l132.length_km / (132.0^2 / 100)

        # way 11: voltage from GA
        filled = only(eachrow(line[[11 in ids for ids in line.osm_ids], :]))
        @test filled.voltage_kv == 330.0 && filled.voltage_source == "GA" && filled.ga_guid == "ga-fill"

        # GA-only line B-C
        ga = line[line.source .== "GA", :]
        @test nrow(ga) == 1
        @test only(ga.ga_guid) == "ga-only" && isempty(only(ga.osm_ids))
        @test only(ga.is_cable)
        @test Set([busname[only(ga.from_bus)], busname[only(ga.to_bus)]]) == Set(["w2_330kV", "w3_330kV"])
        @test only(ga.length_km) ≈ _G._haversine_km(150.205, -33.0, 150.395, -33.0)

        # way 5: dangling end snapped to Hotel; way 6: stub kept on a junction; way 7 and island dropped
        w5 = only(eachrow(line[[5 in ids for ids in line.osm_ids], :]))
        @test "n6_330kV" in (busname[w5.from_bus], busname[w5.to_bus])
        w6 = only(eachrow(line[[6 in ids for ids in line.osm_ids], :]))
        @test "J6002_330kV" in (busname[w6.from_bus], busname[w6.to_bus])
        @test !any(ids -> 7 in ids || 8 in ids || 9 in ids, line.osm_ids)
        @test !any(startswith.(bus.substation_id, "n7") .| startswith.(bus.substation_id, "n8"))
    end

    @testset "transformers" begin
        busname = Dict(bus.bus_id .=> bus.bus_name)
        @test Set((busname[r.from_bus], busname[r.to_bus]) for r in eachrow(transformer)) ==
            Set([("w3_330kV", "w3_132kV"), ("n5_330kV", "n5_132kV")])
        # One 280 MVA unit of the 330/132 kV row serves the 144 MVA line at the low-voltage bus.
        @test all(==(280.0), transformer.rating_mva) && all(==(1), transformer.units)
        @test all(==("INFERRED"), transformer.source) && all(==("INFERRED"), transformer.rating_source)
        @test all(transformer.primary_kv .== 330.0) && all(transformer.secondary_kv .== 132.0)
        @test all(≈(0.14 * 100 / 280), transformer.x_pu)
        @test all(transformer.r_pu .≈ _G.RESISTANCE_SCALE["transformer"] .* transformer.x_pu ./ 50)
    end

    @testset "DC link" begin
        busname = Dict(bus.bus_id .=> bus.bus_name)
        d = only(eachrow(dclink))
        @test d.interconnector_id == "T-V-MNSP1"
        @test busname[d.from_bus] == "w9_330kV"
        @test busname[d.to_bus] == "w10_400kV"
        @test d.voltage_kv == 400.0
        @test d.length_km ≈ _G._haversine_km(150.6, -33.0, 150.8, -33.0)
        @test d.rating_mw == 400.0
        @test d.osm_ids == [9]
    end

    @testset "load participation" begin
        @test _G._build_load_participation!(db) === nothing
        part = _gt_query(db, "SELECT * FROM LOAD_PARTICIPATION")
        sums = combine(groupby(part, :region), :weight => sum => :total)
        @test Set(sums.region) == Set(["NSW1", "VIC1", "TAS1"])
        @test all(≈(1.0), sums.total)
        busname = Dict(bus.bus_id .=> bus.bus_name)
        nsw = part[part.region .== "NSW1", :]
        @test Set(busname[b] for b in nsw.bus_id) == Set(["w3_132kV", "n5_132kV"])
        @test all(==("transformer_capacity"), nsw.method)
        @test all(≈(0.5), nsw.weight)
        tas = part[part.region .== "TAS1", :]
        @test busname[only(tas.bus_id)] == "w10_400kV" && only(tas.method) == "equal"
        types = _gt_query(db, "DESCRIBE LOAD_PARTICIPATION")
        @test only(types[types.column_name .== "bus_id", :column_type]) == "INTEGER"
    end

    @testset "rebuild replaces tables and min voltage applies" begin
        _G._build_network!(db; min_voltage_kv = 200.0)
        @test nrow(_gt_query(db, "SELECT * FROM NETWORK_TRANSFORMER")) == 0
        @test minimum(_gt_query(db, "SELECT voltage_kv FROM NETWORK_BUS").voltage_kv) >= 200.0
    end
    DBInterface.close!(db)
end

@testset "grid network build without GA tables" begin
    db = DuckDB.DB()
    _gt_build_raw!(db)
    DuckDB.execute(db, "DROP TABLE GA_LINE")
    DuckDB.execute(db, "DROP TABLE GA_SUBSTATION")
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "ga_lines_added") == 0
    @test _gt_metric(report, "voltage_filled_from_ga") == 0
    # the voltage-less way is dropped and counted
    @test _gt_metric(report, "lines_dropped_no_voltage") == 1
    @test nrow(_gt_query(db, "SELECT * FROM NETWORK_LINE")) == 9
    DBInterface.close!(db)
end

@testset "grid DC link chain contraction" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; ring = false),
        _gt_substation("n2", "Quail", 150.2, -33.0, "NSW"; ring = false),
        _gt_substation("n3", "Raven", 150.5, -33.0, "TAS"; ring = false),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        _gt_way(1, [101, 102], [150.0, 150.2], [-33.0, -33.0]; voltage = "330000"),
        # overhead (named), then two cables with other voltages, through two DC-only junctions
        _gt_way(2, [201, 202], [150.2, 150.3], [-33.0, -33.0]; voltage = "400000", frequency = "0", name = "Basslink"),
        _gt_way(3, [202, 203], [150.3, 150.4], [-33.0, -33.0]; voltage = "350000", frequency = "0", power = "cable"),
        _gt_way(4, [203, 204], [150.4, 150.5], [-33.0, -33.0]; voltage = "400000", frequency = "0", power = "cable"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    dclink = _gt_query(db, "SELECT * FROM NETWORK_DCLINK")
    bus = _gt_query(db, "SELECT * FROM NETWORK_BUS ORDER BY bus_id")
    @test nrow(dclink) == 1
    d = only(eachrow(dclink))
    @test d.name == "Basslink" && d.interconnector_id == "T-V-MNSP1"
    @test d.voltage_kv == 400.0 && d.rating_mw == 400.0
    @test d.length_km ≈ _G._haversine_km(150.2, -33.0, 150.3, -33.0) +
        _G._haversine_km(150.3, -33.0, 150.4, -33.0) + _G._haversine_km(150.4, -33.0, 150.5, -33.0)
    @test sort(d.osm_ids) == [2, 3, 4]
    # no DC-only junction buses remain
    @test sort(bus.substation_id) == ["n1", "n2", "n3"]
    @test nrow(bus) == 3
    DBInterface.close!(db)
end

@testset "grid shared-tower ways and way ends beside a line" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; ring = false),
        _gt_substation("n2", "Quail", 150.3, -33.0, "NSW"; ring = false),
        _gt_substation("n3", "Raven", 150.15, -33.3, "NSW"; ring = false),
        _gt_substation("n4", "Sparrow", 150.05, -32.9, "NSW"; ring = false),
        _gt_substation("n5", "Thrush", 150.05, -33.1, "NSW"; ring = false),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    lons = [150.0, 150.05, 150.15, 150.25, 150.3]
    ways = [
        # two single-circuit ways glued at every tower (11, 13, 12) between Pine and Quail
        _gt_way(1, [101, 11, 13, 12, 102], lons, fill(-33.0, 5); voltage = "330000", circuits = "1"),
        _gt_way(2, [201, 11, 13, 12, 202], lons, fill(-33.0, 5); voltage = "330000", circuits = "1"),
        # Raven to 33 m short of tower 13, sharing no node
        _gt_way(3, [301, 302], [150.15, 150.15], [-33.3, -33.0003]; voltage = "330000", circuits = "1"),
        # Sparrow to Thrush, crossing the pair on tower 11 without ending there
        _gt_way(4, [401, 11, 402], [150.05, 150.05, 150.05], [-32.9, -33.0, -33.1]; voltage = "330000", circuits = "1"),
        # Thrush to Quail keeps Sparrow and Thrush in the main component
        _gt_way(5, [501, 502], [150.05, 150.3], [-33.1, -33.0]; voltage = "330000", circuits = "1"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "way_ends_joined") == 1
    # towers 11 and 12 join no way end, so only the two halves on either side of tee 13 merge
    @test _gt_metric(report, "parallel_segments_merged") == 2
    line = _gt_query(
        db, """
        SELECT l.circuits, fb.substation_id f, tb.substation_id t FROM NETWORK_LINE l
        JOIN NETWORK_BUS fb ON l.from_bus = fb.bus_id JOIN NETWORK_BUS tb ON l.to_bus = tb.bus_id"""
    )
    ends = Dict(Set((r.f, r.t)) => r.circuits for r in eachrow(line))
    @test ends == Dict(
        Set(("n1", "J13")) => 2, Set(("J13", "n2")) => 2, Set(("J13", "n3")) => 1, Set(("n4", "n5")) => 1,
        Set(("n5", "n2")) => 1,
    )
    DBInterface.close!(db)
end

@testset "grid span with fewer ways than circuits" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; ring = false),
        _gt_substation("n2", "Quail", 150.2, -33.0, "NSW"; ring = false),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        # a double-circuit line with one span drawn as a single circuit
        _gt_way(1, [101, 20], [150.0, 150.1], [-33.0, -33.0]; voltage = "132000", circuits = "2"),
        _gt_way(2, [20, 21], [150.1, 150.15], [-33.0, -33.0]; voltage = "132000", circuits = "1"),
        _gt_way(3, [21, 102], [150.15, 150.2], [-33.0, -33.0]; voltage = "132000", circuits = "2"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    # the first contraction keeps the longer double-circuit side, so only one junction differs
    @test _gt_metric(report, "circuit_gaps_bridged") == 1
    line = only(eachrow(_gt_query(db, "SELECT * FROM NETWORK_LINE")))
    @test line.circuits == 2
    @test line.length_km ≈ _G._haversine_km(150.0, -33.0, 150.2, -33.0) rtol = 1.0e-6
    DBInterface.close!(db)
end

@testset "grid lines sharing towers into a substation" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; ring = false),
        _gt_substation("n2", "Quail", 150.0, -33.4, "NSW"; ring = false),
        _gt_substation("n3", "Rowan", 150.4, -33.2, "NSW"; ring = false),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        # Pine and Quail lines meet at node 20 and share double-circuit towers into Rowan
        _gt_way(1, [101, 20], [150.0, 150.2], [-33.0, -33.2]; voltage = "330000", circuits = "1"),
        _gt_way(2, [102, 20], [150.0, 150.2], [-33.4, -33.2]; voltage = "330000", circuits = "1"),
        _gt_way(3, [20, 103], [150.2, 150.4], [-33.2, -33.2]; voltage = "330000", circuits = "2"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "shared_tower_junctions_separated") == 1
    lines = _gt_query(
        db, """SELECT f.substation_id AS f, t.substation_id AS t, l.circuits, l.length_km FROM NETWORK_LINE l
        JOIN NETWORK_BUS f ON f.bus_id = l.from_bus JOIN NETWORK_BUS t ON t.bus_id = l.to_bus ORDER BY 1, 2"""
    )
    @test sort([sort([r.f, r.t]) for r in eachrow(lines)]) == [["n1", "n3"], ["n2", "n3"]]
    @test all(==(1), lines.circuits)
    shared = _G._haversine_km(150.2, -33.2, 150.4, -33.2)
    @test lines.length_km[1] ≈ _G._haversine_km(150.0, -33.0, 150.2, -33.2) + shared rtol = 1.0e-6
    DBInterface.close!(db)
end

@testset "grid short multi-way stub on a single-circuit line" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; ring = false),
        _gt_substation("n2", "Quail", 150.2, -33.0, "NSW"; ring = false),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        _gt_way(1, [101, 20], [150.0, 150.005], [-33.0, -33.0]; voltage = "132000", circuits = "3"),
        _gt_way(2, [20, 102], [150.005, 150.2], [-33.0, -33.0]; voltage = "132000", circuits = "1"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    @test only(_gt_query(db, "SELECT circuits FROM NETWORK_LINE").circuits) == 1
    DBInterface.close!(db)
end

@testset "grid line passing over a substation of another voltage" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"; voltage = "220000"),
        _gt_substation("n2", "Quail", 150.2, -33.0, "NSW"; voltage = "220000"),
        _gt_substation("z1", "Zone", 150.1, -33.0, "NSW"; kind = "distribution", voltage = "66000;22000"),
        _gt_substation("n3", "Raven", 150.0, -33.5, "NSW"),
        _gt_substation("u1", "Untagged", 150.1, -33.5, "NSW"),
        _gt_substation("n4", "Sparrow", 150.2, -33.5, "NSW"),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        # passes over the 66/22 kV zone substation: not cut there
        _gt_way(1, [101, 102, 103], [150.0, 150.1, 150.2], [-33.0, -33.0, -33.0]; voltage = "220000"),
        # passes through an untagged substation where another 220 kV way ends: cut there
        _gt_way(2, [201, 202, 203], [150.0, 150.1, 150.2], [-33.5, -33.5, -33.5]; voltage = "220000"),
        _gt_way(3, [301, 302], [150.1, 150.2], [-33.5, -33.0]; voltage = "220000"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    line = _gt_query(
        db, """
        SELECT fb.substation_id f, tb.substation_id t FROM NETWORK_LINE l
        JOIN NETWORK_BUS fb ON l.from_bus = fb.bus_id JOIN NETWORK_BUS tb ON l.to_bus = tb.bus_id"""
    )
    @test Set(Set((r.f, r.t)) for r in eachrow(line)) ==
        Set([Set(("n1", "n2")), Set(("n3", "u1")), Set(("u1", "n4")), Set(("u1", "n2"))])
    DBInterface.close!(db)
end

@testset "grid DC link ends at converters mapped apart from their substation" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("c1", "West Converter", 150.0, -33.0, "VIC"; kind = "converter"),
        _gt_substation("s1", "West", 150.003, -33.0, "VIC"),
        _gt_substation("s0", "Far West", 149.8, -33.0, "VIC"),
        _gt_substation("c2", "East Converter", 150.5, -33.0, "SA"; kind = "converter"),
        _gt_substation("s2", "East", 150.503, -33.0, "SA"),
        _gt_substation("s3", "Far East", 150.7, -33.0, "SA"),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        _gt_way(1, [101, 102], [149.8, 150.003], [-33.0, -33.0]; voltage = "132000", state = "VIC"),
        _gt_way(2, [201, 202], [150.503, 150.7], [-33.0, -33.0]; voltage = "132000", state = "SA"),
        _gt_way(3, [301, 302], [150.0, 150.5], [-33.0, -33.0]; voltage = "150000", frequency = "0", name = "Murraylink", power = "cable", state = "VIC"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "dc_ends_attached") == 2
    d = only(
        eachrow(
            _gt_query(
                db, """
                SELECT fb.bus_name f, tb.bus_name t FROM NETWORK_DCLINK d
                JOIN NETWORK_BUS fb ON d.from_bus = fb.bus_id JOIN NETWORK_BUS tb ON d.to_bus = tb.bus_id"""
            )
        )
    )
    @test Set((d.f, d.t)) == Set(("s1_132kV", "s2_132kV"))
    DBInterface.close!(db)
end

@testset "grid GA line ending at a substation tagged another voltage" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "NSW"),
        _gt_substation("n2", "Quail", 150.2, -33.0, "NSW"),
        _gt_substation("z1", "Zone", 150.2, -33.2, "NSW"; kind = "zone", voltage = "33000;11000"),
        _gt_substation("n3", "Raven", 150.0, -33.2, "NSW"),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        _gt_way(1, [101, 102], [150.0, 150.2], [-33.0, -33.0]; voltage = "330000"),
        _gt_way(2, [201, 202], [150.0, 150.0], [-33.0, -33.2]; voltage = "330000"),
        _gt_way(3, [301, 302], [150.2, 150.2], [-33.0, -33.2]; voltage = "33000"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    ga = [
        (
            ga_guid = "ga-ok", part = 0, name = "Pine to Raven", capacitykv = 330.0,
            operationalstatus = "Operational", state = "NSW", class = "Underground",
            lons = [150.0, 150.0], lats = [-33.0, -33.2],
        ),
        (
            ga_guid = "ga-bad", part = 0, name = "Raven to Zone", capacitykv = 330.0,
            operationalstatus = "Operational", state = "NSW", class = "Overhead",
            lons = [150.0, 150.2], lats = [-33.2, -33.2],
        ),
    ]
    _gt_stage!(db, "GA_LINE", _gt_frame(ga), Dict("lons" => "DOUBLE[]", "lats" => "DOUBLE[]"))
    _G._build_network!(db; min_voltage_kv = 66.0)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "ga_lines_dropped") == 1
    @test isempty(_gt_query(db, "SELECT * FROM NETWORK_LINE WHERE ga_guid = 'ga-bad'"))
    DBInterface.close!(db)
end

@testset "grid double-circuit line passing a substation of its voltage" begin
    db = DuckDB.DB()
    subs = [
        _gt_substation("n1", "Pine", 150.0, -33.0, "VIC"; voltage = "220000"),
        _gt_substation("s1", "Middle", 150.1, -33.0, "VIC"; voltage = "220000;66000"),
        _gt_substation("n2", "Quail", 150.2, -33.0, "VIC"; voltage = "220000"),
        _gt_substation("n3", "Raven", 150.0, -33.3, "VIC"; voltage = "220000"),
        _gt_substation("s2", "Tee", 150.1, -33.3, "VIC"; voltage = "220000"),
        _gt_substation("n4", "Sparrow", 150.2, -33.3, "VIC"; voltage = "220000"),
    ]
    _gt_stage!(
        db, "OSM_SUBSTATION", _gt_frame(subs),
        Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
    )
    ways = [
        _gt_way(1, [101, 102, 103], [150.0, 150.1, 150.2], [-33.0, -33.0, -33.0]; voltage = "220000", circuits = "2", state = "VIC"),
        _gt_way(2, [201, 202, 203], [150.0, 150.1, 150.2], [-33.3, -33.3, -33.3]; voltage = "220000", circuits = "1", state = "VIC"),
        _gt_way(3, [301, 302], [150.2, 150.2], [-33.0, -33.3]; voltage = "220000", state = "VIC"),
    ]
    _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
    _G._build_network!(db)
    report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
    @test _gt_metric(report, "substations_bypassed") == 1
    line = _gt_query(
        db, """
        SELECT l.circuits, fb.substation_id f, tb.substation_id t FROM NETWORK_LINE l
        JOIN NETWORK_BUS fb ON l.from_bus = fb.bus_id JOIN NETWORK_BUS tb ON l.to_bus = tb.bus_id"""
    )
    ends = Dict(Set((r.f, r.t)) => r.circuits for r in eachrow(line))
    @test ends == Dict(
        Set(("n1", "s1")) => 1, Set(("s1", "n2")) => 1, Set(("n1", "n2")) => 1,
        Set(("n3", "s2")) => 1, Set(("s2", "n4")) => 1, Set(("n2", "n4")) => 1,
    )
    DBInterface.close!(db)
end

@testset "grid line passing beside a substation without a vertex in it" begin
    # A 132 kV line along lat -33.0013 passes 33 m south of the ring of a substation at (150.1, -33.0).
    function build(mid_name, mid_voltage, line_voltage)
        db = DuckDB.DB()
        subs = [
            _gt_substation("n1", "Alpha", 150.0, -33.0, "NSW"; voltage = "132000"),
            _gt_substation("m1", mid_name, 150.1, -33.0, "NSW"; voltage = mid_voltage),
            _gt_substation("n2", "Beta", 150.2, -33.0, "NSW"; voltage = "132000"),
        ]
        _gt_stage!(
            db, "OSM_SUBSTATION", _gt_frame(subs),
            Dict("ring_lons" => "DOUBLE[]", "ring_lats" => "DOUBLE[]")
        )
        ways = [
            _gt_way(1, [101, 102, 103], [150.0, 150.05, 150.2], [-33.0013, -33.0013, -33.0013]; voltage = line_voltage),
        ]
        _gt_stage!(db, "OSM_LINE", _gt_frame(ways), _GT_LINE_CASTS)
        _G._build_network!(db)
        report = _gt_query(db, "SELECT * FROM NETWORK_BUILD_REPORT")
        line = _gt_query(
            db, """
            SELECT fb.substation_id f, tb.substation_id t FROM NETWORK_LINE l
            JOIN NETWORK_BUS fb ON l.from_bus = fb.bus_id JOIN NETWORK_BUS tb ON l.to_bus = tb.bus_id"""
        )
        DBInterface.close!(db)
        return (Set(Set((r.f, r.t)) for r in eachrow(line)), _gt_metric(report, "substations_passed_through"))
    end
    # Tagged with the line voltage: the line is split at the substation.
    ends, passed = build("Mid", "132000;33000", "132000")
    @test ends == Set([Set(("n1", "m1")), Set(("m1", "n2"))])
    @test passed == 1
    # An untagged switching station on a line of 110 kV or more is split too.
    ends, passed = build("Mid Switching Station", missing, "132000")
    @test ends == Set([Set(("n1", "m1")), Set(("m1", "n2"))])
    @test passed == 1
    # A voltage tag that excludes the line voltage, or an untagged plain name: no split.
    ends, passed = build("Mid", "66000;11000", "132000")
    @test ends == Set([Set(("n1", "n2"))])
    @test passed == 0
    ends, passed = build("Mid Zone", missing, "132000")
    @test ends == Set([Set(("n1", "n2"))])
    @test passed == 0
end
