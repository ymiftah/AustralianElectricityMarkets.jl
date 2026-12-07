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
    cfg_thermal = ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, line_limits = :thermal, losses = :reduced)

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

    @testset "lines not yet in service" begin
        late = joinpath(mktempdir(), "hive")
        cp(AEM_TEST_HIVE_DIR, late)
        write_mock_grid(late; snapshot = Date(2026, 12, 3), parallel_vic_line = true, in_service = Dict("L7" => Date(2025, 6, 1)))
        write_mock_isp(late)
        db_late = aem_connect(HiveConfiguration(hive_location = late, filesystem = "file"))
        before = with_logger(NullLogger()) do
            isp_line_equivalents(db, cfg; date_range)
        end
        after = with_logger(NullLogger()) do
            isp_line_equivalents(db_late, cfg; date_range)
        end
        @test only(before[before.isp_line .== "TAS_INT", :n_branches]) == 1
        @test only(after[after.isp_line .== "TAS_INT", :n_branches]) == 0 && ismissing(only(after[after.isp_line .== "TAS_INT", :x_pu]))
        @test isequal(after[after.isp_line .!= "TAS_INT", :], before[before.isp_line .!= "TAS_INT", :])
    end

    logger = Test.TestLogger(min_level = Logging.Warn)
    sys = with_logger(logger) do
        nem_system(db, cfg_thermal; date_range)
    end
    warnings = [string(r.message) for r in logger.logs if r.level == Logging.Warn]
    @test any(contains("Orphan"), warnings)
    @test any(contains("1 nodal branch(es) cross between ISP nodes that no ISP line joins"), warnings)

    @testset "network" begin
        @test sys isa System
        @test length(get_components(ACBus, sys)) == 8
        @test length(get_components(Line, sys)) == 5 # Orphan has neither a branch nor a DC link and is not built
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
        @test isnothing(get_component(Line, sys, "Orphan")) && isnothing(get_component(TwoTerminalGenericHVDCLine, sys, "Orphan"))
        hvdc = get_component(TwoTerminalGenericHVDCLine, sys, "Basslink")
        @test get_active_power_limits_from(hvdc) == (min = -5.0, max = 5.0) # IC2 limits 500 MW
        @test (get_name(get_from(get_arc(hvdc))), get_name(get_to(get_arc(hvdc)))) == ("T_PAL", "V_MOO")
        @test get_name(get_area(get_component(ACBus, sys, "T_PAL"))) == "TAS1"
    end

    @testset "IASR limits and losses" begin
        function build(c)
            captured = Test.TestLogger(min_level = Logging.Warn)
            built = with_logger(captured) do
                nem_system(db, c; date_range)
            end
            return built, [string(r.message) for r in captured.logs if r.level == Logging.Warn]
        end
        flows(l) = (get(get_ext(l), "flow_limit_from_to_mw", missing), get(get_ext(l), "flow_limit_to_from_mw", missing))
        with_condition(c) = ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, condition = c)
        iasr_sys, warned = build(cfg)

        # Summer typical: the larger direction rates the line, no security factor, both directions are kept.
        nsw_vic = get_component(Line, iasr_sys, "NSW-VIC")
        @test get_rating(nsw_vic) == 16.0
        @test flows(nsw_vic) == (1600.0, 1000.0)
        @test get_ext(nsw_vic)["limit_source"] == "iasr" && get_ext(nsw_vic)["loss_source"] == "iasr"
        # A line over two flow paths sums their limits.
        nsw_int = get_component(Line, iasr_sys, "NSW_INT")
        @test get_rating(nsw_int) == 10.0 && flows(nsw_int) == (1000.0, 750.0)
        @test get_x(nsw_int) == 0.01 # the reactance stays the reduced one

        # r = b * base power (100 MVA), the linear term is recorded.
        @test get_r(nsw_vic) ≈ 4.0e-5 * 100.0
        @test get_r(nsw_int) ≈ 2.0e-5 * 100.0
        @test get_ext(nsw_vic)["loss_linear_coefficient"] == -0.02

        # Prose loss equation, or no loss row: reduced r, IASR limit.
        vic = get_component(Line, iasr_sys, "VIC_INT")
        @test get_r(vic) == 1 / (1 / 0.001 + 1 / 0.002) && get_ext(vic)["loss_source"] == "reduced"
        @test get_rating(vic) == 22.0 && get_ext(vic)["limit_source"] == "iasr"
        tas = get_component(Line, iasr_sys, "TAS_INT")
        @test get_rating(tas) == 4.0 && get_r(tas) == 0.001 && get_ext(tas)["loss_source"] == "reduced"

        # An unmapped line keeps the thermal rating and the reduced resistance, and one warning lists such lines.
        qld = get_component(Line, iasr_sys, "NSW-QLD")
        @test get_ext(qld)["limit_source"] == "thermal" && get_ext(qld)["loss_source"] == "reduced"
        old = get_component(Line, sys, "NSW-QLD")
        @test get_rating(qld) == get_rating(old) && get_r(qld) == get_r(old)
        keep = only(filter(contains("no IASR value"), warned))
        @test contains(keep, "NSW-QLD (limit)") && contains(keep, "NSW-QLD (loss)") && !contains(keep, "Orphan")
        @test contains(keep, "TAS_INT (loss)") && !contains(keep, "NSW-VIC") && !contains(keep, "Basslink (loss)")

        # DC link: forward limit for from-to flow and reverse limit for to-from flow, loss untouched.
        hvdc = get_component(TwoTerminalGenericHVDCLine, iasr_sys, "Basslink")
        @test get_active_power_limits_from(hvdc) == (min = -4.78, max = 5.94)
        @test get_active_power_limits_to(hvdc) == (min = -4.78, max = 5.94)

        # Conditions: limits per condition and direction. At peak demand VIC_INT has no reverse limit and falls back.
        peak, peak_warned = build(with_condition(:peak_demand))
        @test flows(get_component(Line, peak, "NSW-VIC")) == (1500.0, 900.0) && get_rating(get_component(Line, peak, "NSW-VIC")) == 15.0
        @test get_ext(get_component(Line, peak, "VIC_INT"))["limit_source"] == "thermal"
        @test any(w -> contains(w, "VIC_INT (limit)"), peak_warned)
        winter, _ = build(with_condition(:winter_reference))
        @test flows(get_component(Line, winter, "NSW-VIC")) == (1700.0, 1100.0)
        @test get_rating(get_component(Line, winter, "NSW_INT")) == 11.0
        @test get_active_power_limits_from(get_component(TwoTerminalGenericHVDCLine, winter, "Basslink")).max == 5.94

        # The old keywords reproduce the thermal ratings and reduced resistances, and need no IASR schema.
        thermal = get_component(Line, sys, "NSW-VIC")
        @test get_rating(thermal) ≈ 0.7 * 2000.0 / 100.0 && !haskey(get_ext(thermal), "flow_limit_from_to_mw")
        @test get_ext(thermal)["limit_source"] == "thermal"
        mixed, _ = build(ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, losses = :reduced))
        @test get_r(get_component(Line, mixed, "NSW-VIC")) == 0.001 && get_rating(get_component(Line, mixed, "NSW-VIC")) == 16.0

        # Invalid options are refused; a cache without the schema is refused with the loader named.
        for bad in (
                ISPSubregionalConfiguration(; condition = :autumn), ISPSubregionalConfiguration(; line_limits = :rating),
                ISPSubregionalConfiguration(; losses = :none),
            )
            @test_throws ArgumentError nem_system(db, bad; date_range)
        end
        bare = joinpath(mktempdir(), "hive")
        cp(AEM_TEST_HIVE_DIR, bare)
        write_mock_grid(bare; snapshot = Date(2026, 12, 3), parallel_vic_line = true)
        write_mock_isp(bare; iasr = false)
        bare_db = aem_connect(HiveConfiguration(hive_location = bare, filesystem = "file"))
        @test ismissing(read_iasr_line_limits(bare_db)) && ismissing(read_iasr_line_losses(bare_db))
        err = try
            nem_system(bare_db, cfg; date_range)
            nothing
        catch e
            e
        end
        @test err isa ArgumentError && contains(err.msg, "populate_iasr")
        @test nem_system(bare_db, cfg_thermal; date_range) isa System
    end

    @testset "IASR readers" begin
        limits = read_iasr_line_limits(db)
        row(line, c) = only(eachrow(limits[(limits.line .== line) .& (limits.condition .== c), :]))
        @test row("NSW_INT", "summer_typical").forward_mw == 1000.0 && row("NSW_INT", "summer_typical").reverse_mw == 750.0
        @test row("NSW_INT", "summer_typical").flow_paths == "NSW_INT-NTH + NSW_INT-STH"
        @test ismissing(row("VIC_INT", "peak_demand").reverse_mw) && row("VIC_INT", "peak_demand").forward_mw == 2200.0
        @test row("Basslink", "winter_reference").forward_mw == 594.0
        @test !("NSW-QLD" in limits.line) && !("Orphan" in limits.line)
        losses = read_iasr_line_losses(db)
        loss(line) = only(eachrow(losses[losses.line .== line, :]))
        @test loss("NSW_INT").flow_path == "NSW_INT" && loss("NSW_INT").quadratic_coefficient == 2.0e-5 # the path named like the line
        @test loss("NSW-VIC").linear_coefficient == -0.02
        @test ismissing(loss("VIC_INT").quadratic_coefficient) && loss("VIC_INT").flow_path == "VIC_INT"
        @test ismissing(loss("TAS_INT").quadratic_coefficient) && ismissing(loss("TAS_INT").flow_path)
        @test !("NSW-QLD" in losses.line)
    end

    @testset "parallel ISP lines and DC attachment" begin
        hive2 = joinpath(mktempdir(), "hive")
        cp(AEM_TEST_HIVE_DIR, hive2)
        write_mock_grid(hive2; snapshot = Date(2026, 12, 3), parallel_vic_line = true, qld_tie = true)
        write_mock_isp(hive2; extra_lines = true)
        db2 = aem_connect(HiveConfiguration(hive_location = hive2, filesystem = "file"))
        cutsets(rows) = begin
            path = joinpath(mktempdir(), "cutsets.csv")
            write(path, "isp_line,substation_id,note\n" * join(["$l,$sub,x" for (l, sub) in rows], "\n") * "\n")
            return path
        end
        function build2(line_cutsets)
            captured = Test.TestLogger(min_level = Logging.Warn)
            c = ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, line_cutsets, line_limits = :thermal, losses = :reduced)
            built = with_logger(captured) do
                nem_system(db2, c; date_range)
            end
            return built, [string(r.message) for r in captured.logs if r.level == Logging.Warn], c
        end
        eq2(c) = with_logger(NullLogger()) do
            isp_line_equivalents(db2, c; date_range)
        end
        row2(eq, name) = only(eachrow(eq[eq.isp_line .== name, :]))

        # Disjoint cut-sets: L4 (Sydney West to Halys, s5) and L9 (Sydney West 132 to Tarong, s9) go to their own line.
        built, warned, c = build2(cutsets(["NSW-QLD" => "s5", "NSW-QLD2" => "s9"]))
        eq = eq2(c)
        @test row2(eq, "NSW-QLD").n_branches == 1 && row2(eq, "NSW-QLD").x_pu == 0.01 && row2(eq, "NSW-QLD").rating_mva == 800.0
        @test row2(eq, "NSW-QLD2").n_branches == 1 && row2(eq, "NSW-QLD2").x_pu == 0.02 && row2(eq, "NSW-QLD2").rating_mva == 300.0
        @test get_x(get_component(Line, built, "NSW-QLD2")) == 0.02
        @test get_rating(get_component(Line, built, "NSW-QLD2")) ≈ 0.7 * 300.0 / 100.0
        @test !any(contains("match none"), warned)

        # One line without a cut-set entry takes the branches that match no cut-set.
        eq = eq2(ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, line_cutsets = cutsets(["NSW-QLD2" => "s9"])))
        @test row2(eq, "NSW-QLD").x_pu == 0.01 && row2(eq, "NSW-QLD2").x_pu == 0.02

        # Every line has a cut-set and a branch matches none: it stays on the first line, with a warning.
        _, warned, c = build2(cutsets(["NSW-QLD" => "s6", "NSW-QLD2" => "s9"]))
        @test any(contains("match none of their cut-sets"), warned) && any(contains("s1-s5"), warned)
        @test row2(eq2(c), "NSW-QLD").x_pu == 0.01

        # Without a cut-set file the branches are ambiguous and both stay on the first line.
        eq = eq2(ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, line_cutsets = joinpath(mktempdir(), "none.csv")))
        @test row2(eq, "NSW-QLD").n_branches == 2 && row2(eq, "NSW-QLD2").n_branches == 0

        # The DC link of interconnector IC2 joins the line named IC2, not Aaa (first by name) or Basslink.
        @test !isnothing(get_component(TwoTerminalGenericHVDCLine, built, "IC2"))
        @test isnothing(get_component(TwoTerminalGenericHVDCLine, built, "Aaa")) && isnothing(get_component(TwoTerminalGenericHVDCLine, built, "Basslink"))
        @test isnothing(get_component(Line, built, "Aaa")) && isnothing(get_component(Line, built, "Basslink"))
        @test any(w -> contains(w, "not built") && contains(w, "Aaa") && contains(w, "Basslink") && contains(w, "Orphan"), warned)
        @test row2(eq2(c), "IC2").n_dc_links == 1 && row2(eq2(c), "Aaa").n_dc_links == 0
    end

    @testset "MNSP lines are HVDC" begin
        function mnsp_hive(; dc_link::Bool)
            h = joinpath(mktempdir(), "hive")
            cp(AEM_TEST_HIVE_DIR, h)
            write_mock_grid(h; snapshot = Date(2026, 12, 3), tas_tie = true)
            write_mock_isp(h; extra_lines = true)
            if !dc_link
                grid = DuckDB.DB(joinpath(h, "GRID", "2026-12-03", "grid.duckdb"))
                DuckDB.execute(grid, "DELETE FROM NETWORK_DCLINK")
                DuckDB.close(grid)
            end
            return aem_connect(HiveConfiguration(hive_location = h, filesystem = "file"))
        end
        csv(rows) = begin
            path = joinpath(mktempdir(), "cutsets.csv")
            write(path, "isp_line,substation_id,note\n" * join(["$l,$sub,x" for (l, sub) in rows], "\n") * "\n")
            return path
        end
        function mnsp_build(db3, line_cutsets)
            captured = Test.TestLogger(min_level = Logging.Warn)
            c = ISPSubregionalConfiguration(; overrides, node_overrides, connection_points = no_cp, line_cutsets, line_limits = :thermal, losses = :reduced)
            built = with_logger(captured) do
                nem_system(db3, c; date_range)
            end
            eq = with_logger(NullLogger()) do
                isp_line_equivalents(db3, c; date_range)
            end
            return built, eq, [string(r.message) for r in captured.logs if r.level == Logging.Warn]
        end
        row3(eq, name) = only(eachrow(eq[eq.isp_line .== name, :]))

        # IC2 is an MNSP: the branch L10 that its cut-set claims is absorbed, it is HVDC, and no AC line is built for it.
        db3 = mnsp_hive(dc_link = true)
        built, eq, warned = mnsp_build(db3, csv(["IC2" => "s8"]))
        @test row3(eq, "IC2").mnsp && row3(eq, "IC2").n_absorbed == 1 && row3(eq, "IC2").n_branches == 0 && ismissing(row3(eq, "IC2").x_pu)
        @test !row3(eq, "Aaa").mnsp && row3(eq, "Aaa").n_branches == 0 && row3(eq, "Aaa").n_absorbed == 0
        @test !isnothing(get_component(TwoTerminalGenericHVDCLine, built, "IC2")) && isnothing(get_component(Line, built, "IC2"))
        @test isnothing(get_component(Line, built, "Aaa"))
        @test !any(w -> contains(w, "match none") && contains(w, "s8"), warned)

        # An unmatched branch never lands on the MNSP line: it goes to the first AC line (Aaa and Basslink are both open).
        _, eq, warned = mnsp_build(db3, joinpath(mktempdir(), "none.csv"))
        @test row3(eq, "IC2").n_branches == 0 && row3(eq, "IC2").n_absorbed == 0 && row3(eq, "Aaa").n_branches == 1
        @test any(w -> contains(w, "match none") && contains(w, "s8"), warned)
        # With a single AC line left on the pair, an unmatched branch goes to it without a warning.
        _, eq, warned = mnsp_build(db3, csv(["IC2" => "s6", "Aaa" => "s6"]))
        @test row3(eq, "Aaa").n_branches == 1 || row3(eq, "Basslink").n_branches == 1
        @test row3(eq, "IC2").n_branches == 0

        # An MNSP line without a nodal DC link is still HVDC, limited by its interconnector (IC2: 500 MW).
        built, eq, _ = mnsp_build(mnsp_hive(dc_link = false), csv(["IC2" => "s8"]))
        hvdc = get_component(TwoTerminalGenericHVDCLine, built, "IC2")
        @test !isnothing(hvdc) && get_active_power_limits_from(hvdc) == (min = -5.0, max = 5.0)
        @test row3(eq, "IC2").n_dc_links == 0 && row3(eq, "IC2").n_absorbed == 1
        @test (get_name(get_from(get_arc(hvdc))), get_name(get_to(get_arc(hvdc)))) == ("T_PAL", "V_MOO")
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
        include(joinpath(@__DIR__, "..", "..", "..", "scripts", "grid_validation", "isp_subregional.jl"))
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
        @test occursin("| Orphan | N_BAY | V_MEL | 0 |", text) && occursin("NOT BUILT: NO CROSSING BRANCH", text)
        @test occursin("system_source", text) && occursin("| NSW-VIC | summer_typical | iasr | 1600.0 | 1600.0 | 1000.0 |", text)
        thermal_report = joinpath(mktempdir(), "isp-thermal.md")
        V.main(; hive, report = thermal_report, date = Date(2025, 1, 1), configuration = cfg_thermal)
        @test occursin("| NSW-VIC | summer_typical | thermal | 1400.0 |", read(thermal_report, String))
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
