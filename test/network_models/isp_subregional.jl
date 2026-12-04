using Logging

@testset "ISPSubregionalConfiguration" begin
    hive = joinpath(mktempdir(), "hive")
    cp(AEM_TEST_HIVE_DIR, hive)
    write_mock_grid(hive; snapshot = Date(2026, 12, 3), parallel_vic_line = true)
    write_mock_isp(hive)
    db = aem_connect(HiveConfiguration(hive_location = hive, filesystem = "file"))
    date_range = DateTime(2025, 1, 1, 0, 5):Minute(5):DateTime(2025, 1, 1, 1, 0)
    tmp = mktempdir()
    overrides = joinpath(tmp, "overrides.csv")
    write(overrides, "DUID,bus_name,note\nBW04,s6_132kV,manual\n")
    node_overrides = joinpath(tmp, "node_overrides.csv")
    write(node_overrides, "substation_id,isp_node,note\ns1,N_SYD,x\ns4,V_MOO,x\ns7,T_GT,x\n")
    no_cp = joinpath(mktempdir(), "no_connection_points.csv")
    cfg = ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp)

    @testset "ISP readers" begin
        nodes = read_isp_nodes(db)
        @test nrow(nodes) == 8
        @test Set(nodes.node[nodes.is_reference]) == Set(["N_SYD", "V_MEL", "Q_HAL", "S_DAV", "T_GT"])
        @test only(nodes.region[nodes.node .== "N_BAY"]) == "NSW"
        lines = read_isp_lines(db)
        @test nrow(lines) == 7
        @test only(eachrow(lines[lines.line .== "Basslink", :])).node_from == "T_PAL"
        unit_nodes = read_isp_unit_nodes(db)
        @test Set(unit_nodes.class) == Set(["Generator", "Battery"])
        @test only(unit_nodes.node[unit_nodes.unit .== "BW01"]) == "V_MEL"
        @test_throws ArgumentError read_isp_nodes(db; scenario = :no_such_scenario)
        @test_throws ArgumentError read_isp_nodes(aem_connect(HiveConfiguration(hive_location = mktempdir(), filesystem = "file")))
    end

    units = read_units(db, date_range)

    @testset "isp_node_bus_map" begin
        map = with_logger(NullLogger()) do
            isp_node_bus_map(db, units; overrides, connection_points = no_cp, node_overrides)
        end
        by_bus = Dict(r.bus_name => (r.isp_node, r.method) for r in eachrow(map))
        @test nrow(map) == 13
        @test by_bus["s1_330kV"] == ("N_SYD", "override")
        @test by_bus["s1_132kV"] == ("N_SYD", "override")
        @test by_bus["s2_330kV"] == ("N_BAY", "seed") # BW02 matches the ISP generator "Bw02" ignoring case
        @test by_bus["s3_330kV"] == ("V_MEL", "seed")
        @test by_bus["s3_220kV"] == ("V_MEL", "propagated")
        @test by_bus["s4_330kV"] == ("V_MOO", "override") # beats the nearer V_MEL seed
        @test by_bus["s6_132kV"] == ("S_DAV", "seed")
        @test by_bus["s6_330kV"] == ("S_DAV", "propagated")
        @test by_bus["s8_220kV"] == ("T_PAL", "seed")
        @test by_bus["s8_110kV"] == ("T_PAL", "propagated")
        @test by_bus["s7_220kV"] == ("T_GT", "override")
        # QLD has no seed (BW03 is a fallback placement and NOT_A_DUID matches no unit).
        @test by_bus["s5_330kV"] == ("Q_HAL", "reference") && by_bus["s9_330kV"] == ("Q_HAL", "reference")
        none = joinpath(tmp, "none.csv")
        no_override = with_logger(NullLogger()) do
            isp_node_bus_map(db, units; overrides, connection_points = no_cp, node_overrides = none)
        end
        @test only(no_override.isp_node[no_override.bus_name .== "s4_330kV"]) == "V_MEL"
        write(none, "substation_id,isp_node,note\ns1,Q_HAL,x\n")
        @test_throws ArgumentError with_logger(NullLogger()) do
            isp_node_bus_map(db, units; overrides, connection_points = no_cp, node_overrides = none)
        end
        write(none, "substation_id,isp_node,note\ns1,NOWHERE,x\n")
        @test_throws ArgumentError with_logger(NullLogger()) do
            isp_node_bus_map(db, units; overrides, connection_points = no_cp, node_overrides = none)
        end
    end

    @testset "nearest label search" begin
        search = AustralianElectricityMarkets._nearest_labels
        adj = Dict(
            1 => [(2, 1.0)], 2 => [(1, 1.0), (3, 1.0)], 3 => [(2, 1.0), (4, 5.0)], 4 => [(3, 5.0)],
        )
        @test search(adj, Dict(1 => "A", 4 => "B")) == Dict(1 => "A", 2 => "A", 3 => "A", 4 => "B")
        @test search(adj, Dict(1 => "B", 3 => "A"))[2] == "A" # equal distance: smaller label
    end

    @testset "isp_line_equivalents" begin
        eq = with_logger(NullLogger()) do
            isp_line_equivalents(db, cfg; date_range)
        end
        row(name) = only(eachrow(eq[eq.isp_line .== name, :]))
        @test nrow(eq) == 7
        @test row("VIC_INT").x_pu == 1 / (1 / 0.01 + 1 / 0.02)
        @test row("VIC_INT").r_pu == 1 / (1 / 0.001 + 1 / 0.002)
        @test row("VIC_INT").rating_mva == 2500.0 && row("VIC_INT").n_branches == 2
        @test row("NSW_INT").x_pu == 0.01 && row("NSW_INT").n_branches == 1
        @test row("NSW-VIC").rating_mva == 2000.0
        @test ismissing(row("Orphan").x_pu) && row("Orphan").n_branches == 0
        @test row("Basslink").n_dc_links == 1 && ismissing(row("Basslink").x_pu)
    end

    logger = Test.TestLogger(min_level = Logging.Warn)
    sys = with_logger(logger) do
        nem_system(db, cfg; date_range)
    end
    warnings = [string(r.message) for r in logger.logs if r.level == Logging.Warn]
    @test any(contains("Orphan"), warnings)
    @test any(contains("1 nodal branch(es) cross between ISP nodes that no ISP line joins"), warnings)

    @testset "network" begin
        @test sys isa System
        @test length(get_components(ACBus, sys)) == 8
        @test length(get_components(Line, sys)) == 6
        @test length(get_components(TwoTerminalGenericHVDCLine, sys)) == 1
        @test isempty(get_components(Transformer2W, sys))
        @test Set(get_name.(get_components(Area, sys))) == Set(["NSW1", "VIC1", "QLD1", "SA1", "TAS1"])
        refs = [get_name(b) for b in get_components(ACBus, sys) if get_bustype(b) == ACBusTypes.REF]
        @test sort(refs) == ["N_SYD", "T_GT"]
        @test get_base_voltage(get_component(ACBus, sys, "V_MEL")) == 330.0
        vic = get_component(Line, sys, "VIC_INT")
        @test get_x(vic) == 1 / (1 / 0.01 + 1 / 0.02)
        @test get_r(vic) == 1 / (1 / 0.001 + 1 / 0.002)
        @test get_b(vic) == (from = 0.0, to = 0.0)
        @test get_rating(vic) ≈ 0.7 * 2500.0 / 100.0
        @test (get_name(get_from(get_arc(vic))), get_name(get_to(get_arc(vic)))) == ("V_MEL", "V_MOO")
        orphan = get_component(Line, sys, "Orphan")
        @test get_x(orphan) == 0.1 && get_rating(orphan) == 0.0
        hvdc = get_component(TwoTerminalGenericHVDCLine, sys, "Basslink")
        @test get_active_power_limits_from(hvdc) == (min = -5.0, max = 5.0) # IC2 limits 500 MW
        @test (get_name(get_from(get_arc(hvdc))), get_name(get_to(get_arc(hvdc)))) == ("T_PAL", "V_MOO")
        @test get_name(get_area(get_component(ACBus, sys, "T_PAL"))) == "TAS1"
    end

    @testset "units on nodes" begin
        node(name) = get_name(get_bus(get_component(Device, sys, name)))
        @test node("BW02") == "N_BAY"
        @test node("BW01") == "V_MEL" # battery
        @test node("BW04") == "S_DAV"
        @test node("ER01") == "T_PAL"
        @test node("BW03") == node("BW01") # takes the coordinates of BW01 at the same connection point
        @test node("PUMP1") == "N_SYD" # scheduled load
    end

    @testset "loads" begin
        loads = collect(get_components(PowerLoad, sys))
        @test Set(get_name.(loads)) == Set(n * " Load" for n in ["N_SYD", "N_BAY", "V_MEL", "Q_HAL", "S_DAV", "T_PAL"])
        demand = read_demand(db, date_range)
        stamps = collect(date_range)[1:(end - 1)]
        values(load) = with_units_base(sys, "NATURAL_UNITS") do
            PowerSystems.get_time_series_values(SingleTimeSeries, load, "max_active_power")
        end
        for region in ["NSW1", "VIC1", "QLD1", "SA1", "TAS1"]
            total = zeros(length(stamps))
            for load in loads
                get_name(get_area(get_bus(load))) == region && (total .+= values(load))
            end
            @test total ≈ sort(subset(demand, :REGIONID => ByRow(==(region))), :SETTLEMENTDATE).TOTALDEMAND
        end
        by_name = Dict(get_name(l) => values(l) for l in loads)
        @test by_name["N_SYD Load"] ./ by_name["N_BAY Load"] ≈ fill(0.6 / 0.4, length(stamps))
    end

    @testset "validation script" begin
        include(joinpath(@__DIR__, "..", "..", "scripts", "grid_validation", "isp_subregional.jl"))
        V = ISPSubregionalValidation
        path = AustralianElectricityMarkets.AustralianElectricityMarketsCache.isp_cache_path(HiveConfiguration(hive_location = hive, filesystem = "file"))
        limits = V.plexos_line_limits(path, "step_change", Date(2026, 7, 1))
        limit(l, c) = only(r for r in eachrow(limits) if r.line == l && r.condition == c)
        @test limit("Basslink", "peak_demand").max_flow == 500.0 # the latest dated row in force wins over the baseline and the later one
        @test limit("Basslink", "winter_reference").min_flow == -478.0
        @test limit("NSW_INT", "summer_typical").min_flow == -1000.0
        @test limit("NSW-QLD", "peak_demand").min_flow == -1450.0 # the 2041 row is not in force yet
        @test limit("Orphan", "winter_reference").max_flow == 100.0
        @test ismissing(limit("NSW_INT", "peak_demand").max_flow) == false && ismissing(limit("Orphan", "peak_demand").min_flow)
        @test only(r for r in eachrow(V.plexos_line_limits(path, "step_change", Date(2031, 1, 1))) if r.line == "Basslink" && r.condition == "peak_demand").max_flow == 900.0
        props = V.plexos_properties(path, "step_change", "Line", ["Loss Incr"], Date(2026, 7, 1))
        @test only(r for r in eachrow(props) if r.object == "VIC_INT").value == 0.03
        load = V.plexos_properties(path, "step_change", "Node", ["Load"], Date(2026, 7, 1))
        @test only(r for r in eachrow(load) if r.object == "V_MEL").source == "trace"
        @test only(r for r in eachrow(load) if r.object == "N_BAY").value == 400.0 # the band 2 record is ignored
        report = joinpath(mktempdir(), "isp.md")
        V.main(; hive, report, date = Date(2025, 1, 1), configuration = cfg)
        text = read(report, String)
        for heading in ["## Structure", "## Line ratings", "## Node demand", "## Node capacity", "## Line losses", "## IASR reference nodes", "## Held-out node assignment"]
            @test occursin(heading, text)
        end
        @test occursin("| Orphan | N_BAY | V_MEL | 0 |", text) && occursin("NO CROSSING BRANCH", text)
        @test occursin("IASR workbook not found", text) && occursin("Skipped: no IASR workbook.", text)
        @test occursin("not in the release archives", text)
        @test_throws ErrorException V.main(; hive = mktempdir(), report, date = Date(2025, 1, 1))
    end

    @testset "configuration" begin
        default = ISPSubregionalConfiguration()
        @test default.scenario == :step_change && default.security_factor == 0.7 && default.snapshot === nothing
        @test isfile(default.node_overrides) && isfile(default.overrides)
        @test table_requirements(default) == table_requirements(RegionalNetworkConfiguration())
    end
end
