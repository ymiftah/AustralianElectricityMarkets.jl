using Logging

@testset "NodalNetworkConfiguration" begin
    RM = AustralianElectricityMarkets.RegionModel
    hive = joinpath(mktempdir(), "hive")
    cp(AEM_TEST_HIVE_DIR, hive)
    write_mock_grid(hive; snapshot = Date(2026, 12, 3))
    db = aem_connect(HiveConfiguration(hive_location = hive, filesystem = "file"))
    date_range = DateTime(2025, 1, 1, 0, 5):Minute(5):DateTime(2025, 1, 1, 1, 0)
    overrides = joinpath(mktempdir(), "overrides.csv")
    write(overrides, "DUID,bus_name,note\nBW04,s6_132kV,manual\n")
    # The committed connection points name real DUIDs that the mock units share.
    no_cp = joinpath(mktempdir(), "no_connection_points.csv")

    @testset "grid readers" begin
        @test nrow(read_grid_buses(db)) == 13
        @test nrow(read_grid_buses(db; snapshot = Date(2026, 12, 3))) == 13
        @test nrow(read_grid_lines(db)) == 7
        @test nrow(read_grid_transformers(db)) == 4
        @test nrow(read_grid_dclinks(db)) == 1
        @test nrow(read_load_participation(db)) == 6
        @test nrow(read_grid_facilities(db)) == 4
        @test_throws ArgumentError read_grid_buses(db; snapshot = Date(2020, 1, 1))
    end

    @testset "unit_bus_map" begin
        units = read_units(db, date_range)
        placement = unit_bus_map(db, units; overrides, connection_points = no_cp)
        by_duid = Dict(r.DUID => r for r in eachrow(placement))
        @test nrow(placement) == length(unique(units.DUID))
        # Without connection points every unit is read where it sits.
        @test placement.connection_bus_name == placement.bus_name
        @test (by_duid["BW04"].method, by_duid["BW04"].bus_name) == ("override", "s6_132kV")
        @test (by_duid["BW02"].method, by_duid["BW02"].bus_name) == ("matched", "s2_330kV")
        @test (by_duid["BW01"].method, by_duid["BW01"].bus_name) == ("matched", "s3_330kV")
        @test by_duid["ER01"].method == "matched" && by_duid["ER01"].bus_name == "s8_220kV"
        # BW03 and ER02 have no coordinates and take those of BW01 and ER01 at the same connection point.
        @test (by_duid["BW03"].method, by_duid["BW03"].bus_name) == ("matched", "s3_330kV")
        @test (by_duid["ER02"].method, by_duid["ER02"].bus_name) == ("matched", "s8_220kV")
        # PUMPST units have no located sibling and sit on the best-connected highest-voltage bus.
        @test by_duid["WDR1"].method == "fallback"
        @test by_duid["PUMP1"].bus_name == "s1_330kV"
        @test by_duid["BW02"].score > by_duid["BW01"].score
        @test_logs (:warn, r"on their region's main bus") match_mode = :any unit_bus_map(db, units; overrides, connection_points = no_cp)
        empty_overrides = joinpath(mktempdir(), "none.csv")
        @test all(!=("override"), unit_bus_map(db, units; overrides = empty_overrides, connection_points = no_cp).method)
        write(empty_overrides, "DUID,bus_name,note\nBW04,nowhere,x\n")
        @test_throws ArgumentError unit_bus_map(db, units; overrides = empty_overrides, connection_points = no_cp)
    end

    @testset "unit_bus_map for DUIDs OpenElectricity codes differently" begin
        units = read_units(db, date_range)
        crosswalk = joinpath(mktempdir(), "crosswalk.csv")
        write(crosswalk, "DUID,facility_code,note\nPUMP1,F4,test\nPUMP2,NOWHERE,absent from the snapshot\n")
        # WDR1's MMS station id is an OpenElectricity facility code.
        units.STATIONID = [d == "WDR1" ? "F3" : s for (d, s) in zip(units.DUID, units.STATIONID)]
        by_duid = Dict(r.DUID => r for r in eachrow(unit_bus_map(db, units; overrides, connection_points = no_cp, crosswalk)))
        @test (by_duid["PUMP1"].method, by_duid["PUMP1"].bus_name) == ("matched", "s6_330kV")
        @test (by_duid["WDR1"].method, by_duid["WDR1"].bus_name) == ("matched", "s8_220kV")
        # PUMP2's crosswalk facility is not in the snapshot; it takes PUMP1's through their shared station.
        @test (by_duid["PUMP2"].method, by_duid["PUMP2"].bus_name) == ("matched", "s6_330kV")
        # Without a crosswalk, the committed default (real DUIDs only) changes nothing on the mock grid.
        fresh = read_units(db, date_range)
        @test unit_bus_map(db, fresh; overrides, connection_points = no_cp, crosswalk = joinpath(mktempdir(), "none.csv")) ==
            unit_bus_map(db, fresh; overrides, connection_points = no_cp)
    end

    @testset "unit_bus_map by connection point" begin
        units = read_units(db, date_range)
        none = joinpath(mktempdir(), "none.csv")
        cps = joinpath(mktempdir(), "connection_points.csv")
        write(
            cps, """
            region,kind,name,kv,duid,connection_point_id,tni
            NSW1,load,Sydney West 132,132,,,NSWT
            NSW1,load,Bayswater,330,,,NBYW
            NSW1,generation,Pump one,132,PUMP1,CP_PUMP,NSWT
            NSW1,generation,Demand response,330,WDR1,CP_WDR,NBYX
            NSW1,generation,Bayswater 4,330,BW04,CP_BAYSW,NBAY
            """,
        )
        by_duid = Dict(r.DUID => r for r in eachrow(unit_bus_map(db, units; overrides, connection_points = cps)))
        # PUMP1's TNI is the Sydney West 132 kV load location.
        @test (by_duid["PUMP1"].method, by_duid["PUMP1"].bus_name) == ("connection_point", "s1_132kV")
        # WDR1's TNI has no load location; NBYW, sharing its first three characters, names Bayswater.
        @test (by_duid["WDR1"].method, by_duid["WDR1"].bus_name) == ("connection_point", "s2_330kV")
        # BW04's override fixes the bus of its TNI, which BW01 to BW03 share through CP_BAYSW.
        @test by_duid["BW04"].method == "override"
        @test all(by_duid[d].bus_name == "s6_132kV" && by_duid[d].method == "connection_point" for d in ("BW01", "BW02", "BW03"))
        # A unit's connection bus is its TNI's bus, wherever the unit itself was placed.
        @test by_duid["WDR1"].connection_bus_name == "s2_330kV" && by_duid["BW01"].connection_bus_name == "s6_132kV"
        # A listed TNI site sets the connection bus, not the placement; a site off the grid is ignored.
        sites = joinpath(mktempdir(), "tni_sites.csv")
        write(sites, "tni,bus_name,note\nNBYX,s3_330kV,test\nNBAY,nowhere_330kV,test\n")
        by_site = Dict(r.DUID => r for r in eachrow(unit_bus_map(db, units; overrides, connection_points = cps, tni_sites = sites)))
        @test (by_site["WDR1"].bus_name, by_site["WDR1"].connection_bus_name) == ("s2_330kV", "s3_330kV")
        @test by_site["BW01"].connection_bus_name == "s6_132kV"
        @test only(filter(:DUID => ==("PUMP1"), unit_bus_map(db, units; overrides, connection_points = none))).method ==
            "fallback"
    end

    @testset "unit_bus_map raises units to their connection voltage" begin
        buses = DataFrame(
            bus_name = ["a_66kV", "a_220kV", "b_132kV", "c_500kV", "d_500kV", "e_132kV"],
            substation_id = ["a", "a", "b", "c", "d", "e"], voltage_kv = [66.0, 220.0, 132.0, 500.0, 500.0, 132.0],
            lon = [150.0, 150.0, 150.2, 150.3, 151.5, 150.0], lat = fill(-33.0, 6),
        )
        connection = Dict(
            "SAME" => (; tni = "T1", names = String[], exact = true, kv = 220.0),
            "NEAR" => (; tni = "T2", names = String[], exact = true, kv = 500.0),
            "FAR" => (; tni = "T3", names = String[], exact = true, kv = 500.0),
            "OK" => (; tni = "T4", names = String[], exact = true, kv = 132.0),
        )
        rows = [
            (; DUID = "SAME", bus_name = "a_66kV", score = 0.9, method = "boundary"),
            (; DUID = "NEAR", bus_name = "b_132kV", score = 0.9, method = "matched"),
            (; DUID = "FAR", bus_name = "e_132kV", score = 0.9, method = "override"),
            (; DUID = "OK", bus_name = "e_132kV", score = 0.9, method = "matched"),
        ]
        AustralianElectricityMarkets._raise_to_connection_voltage!(rows, connection, buses, Set(["T9"]))
        # SAME moves within its substation; NEAR to the nearest 500 kV bus; an override and a unit at its voltage stay.
        @test [(r.bus_name, r.method) for r in rows] == [
            ("a_220kV", "connection_voltage"), ("c_500kV", "connection_voltage"), ("e_132kV", "override"), ("e_132kV", "matched"),
        ]
    end

    @testset "unit_bus_map raises units along the network" begin
        # Ararat-like: the unit sits at 132 kV; the 220 kV bus behind a 21 km line and a transformer is farther in a
        # straight line (19 km) than an unconnected 220 kV bus (14 km), within the detour allowance.
        buses = DataFrame(
            bus_id = 1:5, bus_name = ["w_132kV", "t_132kV", "t_220kV", "c_220kV", "x_220kV"],
            substation_id = ["w", "t", "t", "c", "x"], voltage_kv = [132.0, 132.0, 220.0, 220.0, 220.0],
            lon = [150.0, 150.2, 150.2, 150.45, 150.15], lat = fill(-33.0, 5),
        )
        connection = Dict("WF" => (; tni = "T1", names = String[], exact = true, prefix = false, kv = 220.0))
        rows() = [(; DUID = "WF", bus_name = "w_132kV", score = 0.9, method = "matched")]
        edges = AustralianElectricityMarkets._network_edges(
            DataFrame(from_bus = [1], to_bus = [2], length_km = [21.0]), DataFrame(from_bus = [3], to_bus = [2]), buses,
        )
        @test edges == [(1, 2, 21.0), (3, 2, 0.0)]
        r = rows()
        AustralianElectricityMarkets._raise_to_connection_voltage!(r, connection, buses, Set{String}(), edges)
        @test only(r).bus_name == "t_220kV"
        # Beyond the path limit, without edges, or on a path more than UNIT_BUS_CP_DETOUR_KM longer than the
        # straight line to the nearest 220 kV bus, that nearest bus wins.
        for e in ([(1, 2, 70.0), (3, 2, 0.0)], Tuple{Int, Int, Float64}[], [(1, 2, 25.0), (3, 2, 0.0)])
            r = rows()
            AustralianElectricityMarkets._raise_to_connection_voltage!(r, connection, buses, Set{String}(), e)
            @test only(r).bus_name == "x_220kV"
        end
    end

    @testset "unit_bus_map names TNIs borrowed by prefix" begin
        cps = joinpath(mktempdir(), "connection_points.csv")
        write(
            cps, """
            region,kind,name,kv,duid,connection_point_id,tni
            SA1,load,Mannum,132,,,SMAA
            SA1,load,Mannum Pipeline,132,,,SMAB
            SA1,load,Other Town,132,,,SMAC
            SA1,generation,Mannum 2 Solar,132,MANN2,NMAE1,SMAE
            SA1,generation,Own,132,OWN1,NOWN1,SOWN
            SA1,load,Own Load,132,,,SOWN
            """,
        )
        units = DataFrame(
            DUID = ["MANN2", "OWN1"], CONNECTIONPOINTID = ["NMAE1", "NOWN1"], STATIONNAME = ["Mannum 2 Solar Farm", "Own"],
        )
        cp = AustralianElectricityMarkets._unit_connection_points(cps, units)
        # SMAE borrows by prefix SMA; the names sharing "mannum" with the station replace the unrelated one.
        @test cp["MANN2"].prefix && !cp["MANN2"].exact
        @test cp["MANN2"].names == ["Mannum", "Mannum Pipeline"]
        @test !cp["OWN1"].prefix && cp["OWN1"].exact
        # Without a station name column, or no shared word, the names are all borrowed ones.
        cp = AustralianElectricityMarkets._unit_connection_points(cps, select(units, Not(:STATIONNAME)))
        @test cp["MANN2"].names == ["Mannum", "Mannum Pipeline", "Other Town"]

        # A prefix-borrowed TNI accepts a substation only within UNIT_BUS_CP_PREFIX_MAX_KM of its units.
        buses = DataFrame(
            bus_id = [1], bus_name = ["calliope_132kV"], substation_id = ["s"], voltage_kv = [132.0], lon = [150.7], lat = [-24.0],
            region = ["QLD1"],
        )
        by_region = Dict("QLD1" => buses)
        names = Dict("s" => "Calliope")
        located = Dict("U" => (150.0, -24.0))
        place(prefix) = AustralianElectricityMarkets._tni_buses(
            Dict("U" => (; tni = "QCAB", names = ["Calliope"], exact = false, prefix, kv = 132.0)),
            Dict("U" => "QLD1"), located, buses, by_region, names, Dict{Int, Int}(),
        )
        @test haskey(place(false), "QCAB")
        @test isempty(place(true))
    end

    @testset "unit_bus_map by plant boundary" begin
        @test isempty(Readers._read_grid_facility_buses(db))
        grid_path = joinpath(hive, "GRID", "2026-12-03", "grid.duckdb")
        grid = DuckDB.DB(grid_path)
        # ER01's facility F3 has a boundary around the George Town 220 kV bus (11), far from its point.
        DuckDB.execute(
            grid, "CREATE TABLE FACILITY_BUS AS SELECT * FROM (VALUES ('F3', 11, 0.0)) t(facility_code, bus_id, distance_km)",
        )
        DuckDB.close(grid)
        try
            @test nrow(Readers._read_grid_facility_buses(db)) == 1
            by_duid = Dict(r.DUID => r for r in eachrow(unit_bus_map(db, read_units(db, date_range); overrides, connection_points = no_cp)))
            @test (by_duid["ER01"].method, by_duid["ER01"].bus_name) == ("boundary", "s7_220kV")
            # ER02 has no facility and takes ER01's through their shared connection point.
            @test (by_duid["ER02"].method, by_duid["ER02"].bus_name) == ("boundary", "s7_220kV")
            @test (by_duid["BW02"].method, by_duid["BW02"].bus_name) == ("matched", "s2_330kV")
        finally
            grid = DuckDB.DB(grid_path)
            DuckDB.execute(grid, "DROP TABLE FACILITY_BUS")
            DuckDB.close(grid)
        end
    end

    @testset "unit_bus_map by station postcode" begin
        @test isempty(Readers._read_grid_postcode_buses(db))
        grid_path = joinpath(hive, "GRID", "2026-12-03", "grid.duckdb")
        grid = DuckDB.DB(grid_path)
        # Postcode 3000 holds the Moorabool (bus 6) and Sydney West (bus 1) 330 kV buses.
        DuckDB.execute(
            grid, "CREATE TABLE POSTCODE_BUS AS SELECT * FROM (VALUES ('3000', 6, 0.0), ('3000', 1, 0.0)) t(postcode, bus_id, distance_km)",
        )
        DuckDB.close(grid)
        try
            @test nrow(Readers._read_grid_postcode_buses(db)) == 2
            units = read_units(db, date_range)
            units.STATIONNAME = [d == "PUMP1" ? "Moorabool Pumping" : s for (d, s) in zip(units.DUID, units.STATIONNAME)]
            by_duid = Dict(r.DUID => r for r in eachrow(unit_bus_map(db, units; overrides, connection_points = no_cp)))
            # PUMP1 has no coordinates; its postcode area and name locate it.
            @test (by_duid["PUMP1"].method, by_duid["PUMP1"].bus_name) == ("postcode", "s4_330kV")
            # WDR1 shares the postcode but no name with a substation in it, so it stays on the fallback bus.
            @test by_duid["WDR1"].method == "fallback"
            # Coordinates take precedence over the postcode.
            @test by_duid["ER01"].method == "matched"
            units.POSTCODE = [d == "PUMP1" ? "COOMA" : p for (d, p) in zip(units.DUID, units.POSTCODE)]
            @test only(filter(:DUID => ==("PUMP1"), unit_bus_map(db, units; overrides, connection_points = no_cp))).method == "fallback"
        finally
            grid = DuckDB.DB(grid_path)
            DuckDB.execute(grid, "DROP TABLE POSTCODE_BUS")
            DuckDB.close(grid)
        end
    end

    sys = with_logger(NullLogger()) do
        nem_system(db, NodalNetworkConfiguration(; overrides, connection_points = no_cp); date_range)
    end

    @testset "network" begin
        @test length(get_components(ACBus, sys)) == 13
        @test length(get_components(Line, sys)) == 7
        @test length(get_components(Transformer2W, sys)) == 4
        @test length(get_components(TwoTerminalGenericHVDCLine, sys)) == 1
        @test isempty(get_components(AreaInterchange, sys))
        @test Set(get_name.(get_components(Area, sys))) == Set(["NSW1", "VIC1", "QLD1", "SA1", "TAS1"])
        refs = [get_name(b) for b in get_components(ACBus, sys) if get_bustype(b) == ACBusTypes.REF]
        @test sort(refs) == ["s1_330kV", "s7_220kV"]
        @test get_base_voltage(get_bus(sys, 12)) == 220.0
        @test get_name(get_area(get_bus(sys, 11))) == "TAS1"
        line = get_component(Line, sys, "L1")
        @test get_rating(line) ≈ 0.7 * 1000.0 / 100.0
        @test get_x(line) == 0.01
        @test get_b(line) == (from = 0.01, to = 0.01)
        hvdc = get_component(TwoTerminalGenericHVDCLine, sys, "D1")
        @test get_active_power_limits_from(hvdc) == (min = -5.0, max = 5.0) # IC2 limits 500 MW
        @test get_name(get_from(get_arc(hvdc))) == "s8_220kV"
    end

    @testset "units on buses" begin
        bus_name(name) = get_name(get_bus(get_component(Device, sys, name)))
        @test bus_name("BW01") == "s3_330kV" # battery
        @test bus_name("BW02") == "s2_330kV"
        @test bus_name("BW03") == "s3_330kV"
        @test bus_name("BW04") == "s6_132kV" # override
        @test bus_name("ER01") == "s8_220kV"
        @test bus_name("PUMP1") == "s1_330kV" # scheduled load
        @test get_component(Device, sys, "BW02") isa Generator
    end

    @testset "loads" begin
        loads = collect(get_components(PowerLoad, sys))
        @test length(loads) == 6
        demand = read_demand(db, date_range)
        stamps = collect(date_range)[1:(end - 1)]
        participation = read_load_participation(db)
        for region in unique(participation.region)
            total = zeros(length(stamps))
            for row in eachrow(subset(participation, :region => ByRow(==(region))))
                load = only(l for l in loads if get_number(get_bus(l)) == row.bus_id)
                values = with_units_base(sys, "NATURAL_UNITS") do
                    PowerSystems.get_time_series_values(SingleTimeSeries, load, "max_active_power")
                end
                total .+= values
            end
            expected = sort(subset(demand, :REGIONID => ByRow(==(region))), :SETTLEMENTDATE).TOTALDEMAND
            @test total ≈ expected
        end
        @test has_time_series(first(loads), SingleTimeSeries, "loss_demand")
    end

    @testset "lines not yet in service" begin
        # L7 (George Town to Palmerston) is energised after the range starts and L6 before it.
        late = joinpath(mktempdir(), "hive")
        cp(AEM_TEST_HIVE_DIR, late)
        write_mock_grid(late; snapshot = Date(2026, 12, 3), in_service = Dict("L7" => Date(2025, 6, 1), "L6" => Date(2024, 12, 31)))
        db_late = aem_connect(HiveConfiguration(hive_location = late, filesystem = "file"))
        @test Date.(read_grid_lines(db_late).in_service_from[[6, 7]]) == [Date(2024, 12, 31), Date(2025, 6, 1)]
        lines = read_grid_lines(db_late)
        RM = AustralianElectricityMarkets.RegionModel
        @test RM._lines_in_service(lines, date_range).line_id == ["L1", "L2", "L3", "L4", "L5", "L6"]
        @test RM._lines_in_service(lines, DateTime(2025, 6, 1, 0, 5):Minute(5):DateTime(2025, 6, 1, 1)) |> isequal(lines)
        @test isequal(RM._lines_in_service(lines[:, Not(:in_service_from)], date_range), lines[:, Not(:in_service_from)])
        dated = with_logger(NullLogger()) do
            nem_system(db_late, NodalNetworkConfiguration(; overrides, connection_points = no_cp); date_range)
        end
        @test length(get_components(Line, dated)) == 6 && isnothing(get_component(Line, dated, "L7"))
        # George Town (bus 11) is left with no branch and goes with the line; Palmerston takes over as the TAS reference.
        @test length(get_components(ACBus, dated)) == 12 && !(11 in get_number.(get_components(ACBus, dated)))
        refs = [get_name(b) for b in get_components(ACBus, dated) if get_bustype(b) == ACBusTypes.REF]
        @test sort(refs) == ["s1_330kV", "s8_220kV"]
        @test length(get_components(Transformer2W, dated)) == 4 && length(get_components(TwoTerminalGenericHVDCLine, dated)) == 1
        # A grid cache without the column behaves as before.
        @test length(get_components(Line, sys)) == 7
    end

    @testset "configuration and regional system unchanged" begin
        @test isfile(NodalNetworkConfiguration().overrides) && isfile(NodalNetworkConfiguration().connection_points)
        @test table_requirements(NodalNetworkConfiguration()) == table_requirements(RegionalNetworkConfiguration())
        regional = with_logger(NullLogger()) do
            nem_system(db, RegionalNetworkConfiguration(); date_range)
        end
        @test get_name(get_bus(get_component(Device, regional, "BW02"))) == "NSW1_GEN_BUS"
        @test length(get_components(Line, regional)) == 12
    end
end
