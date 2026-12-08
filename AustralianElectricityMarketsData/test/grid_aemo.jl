# AEMO equipment list tests: substation and corridor matching, conflation, holdout and overrides.

const _G = AustralianElectricityMarketsData

# Synthetic MMSDM NETWORK CSVs: eight substations and the circuits between them.
function _ag_write_network(dir)
    quoted(s) = "\"" * s * "\""
    subs = [
        ("ALPHA", "Alpha 330kV", "NSW1"), ("BRAVO", "Bravo 330kV", "NSW1"), ("CHARLI", "Charlie 330kV", "NSW1"),
        ("DELTA", "Delta 330kV", "NSW1"), ("ECHO", "Echo 330kV", "NSW1"), ("FOXTRO", "Foxtrot 330kV", "NSW1"),
        ("GOLF", "Golf 330kV", "NSW1"), ("HOTEL", "Hotel 330kV", "NSW1"), ("BLANCH", "Blanch 132kV", "NSW1"),
    ]
    write(
        _G.aemo_network_path(dir, "SUBSTATIONDETAIL"),
        "C,SETP.WORLD,DVD_NETWORK_SUBSTATIONDETAIL,AEMO,PUBLIC\n" *
            "I,NETWORK,SUBSTATIONDETAIL,2,SUBSTATIONID,VALIDFROM,VALIDTO,DESCRIPTION,REGIONID,OWNERID,LASTCHANGED\n" *
            join(
            [
                "D,NETWORK,SUBSTATIONDETAIL,2,$(id),\"2003/04/28 16:51:08.000\",\"9999/12/31 00:00:00.000\",$(quoted(name)),$(region),Owner,\"2003/04/28 16:51:18.000\""
                    for (id, name, region) in subs
            ], "\n"
        ) * "\nC,END OF REPORT,1\n",
    )
    # (equipment id, from, to, rating of each circuit, voltage)
    circuits = [
        ("AB1", "ALPHA", "BRAVO", 1000.0, 330), ("AB2", "ALPHA", "BRAVO", 1000.0, 330),
        ("CD1", "CHARLI", "DELTA", 500.0, 330), ("CD2", "CHARLI", "DELTA", 600.0, 330),
        ("AC1", "ALPHA", "CHARLI", 700.0, 330), ("EF1", "ECHO", "FOXTRO", NaN, 330), ("EF2", "ECHO", "FOXTRO", NaN, 330),
        ("GH1", "GOLF", "HOTEL", 900.0, 330), ("DE1", "DELTA", "ECHO", NaN, 330),
        # A series reactor AEMO files as a line between Echo and Foxtrot: not a circuit.
        ("REACTOR", "ECHO", "FOXTRO", NaN, 330),
    ]
    equipment = String[]
    ratings = String[]
    for (id, a, b, rating, kv) in circuits, s in (a, b)
        push!(
            equipment,
            "D,NETWORK,EQUIPMENTDETAIL,2,$(s),LINE,$(id),\"2003/04/28 16:54:02.000\",\"9999/12/31 00:00:00.000\",$(kv),\"$(id)\",\"2003/04/28 16:54:12.000\",1",
        )
        isnan(rating) || push!(
            ratings,
            "D,NETWORK,STATICRATING,1,$(s),LINE,$(id),NORM,SUMMER,\"2011/04/06 10:05:00\",\"9999/12/31 00:00:00\",$(rating),\"2011/04/06 10:05:00\"",
        )
    end
    # Transformer units: Alpha has two 330/132 kV units rated 300 and 400, Bravo one unrated 330/138.6 kV unit,
    # Charlie one on an unknown grid pair; a unit without a substation and a generator step-up are ignored.
    for (s, id, v) in (
            ("ALPHA", "T1", "330_132"), ("ALPHA", "T2", "330_132_11"), ("BRAVO", "T1", "330_138.6"),
            ("CHARLI", "T1", "275_132"), ("N/A", "X1", "330_132"), ("ALPHA", "G1", "330_22"),
        )
        push!(
            equipment,
            "D,NETWORK,EQUIPMENTDETAIL,2,$(s),TRANS,$(id),\"2003/04/28 16:54:02.000\",\"9999/12/31 00:00:00.000\",$(v),\"$(id)\",\"2003/04/28 16:54:12.000\",1",
        )
    end
    for (id, v) in (("T1", 300.0), ("T2", -400.0))
        push!(
            ratings,
            "D,NETWORK,STATICRATING,1,ALPHA,TRANS,$(id),NORM,SUMMER,\"2011/04/06 10:05:00\",\"9999/12/31 00:00:00\",$(v),\"2011/04/06 10:05:00\"",
        )
    end
    write(
        _G.aemo_network_path(dir, "EQUIPMENTDETAIL"),
        "C,SETP.WORLD,DVD_NETWORK_EQUIPMENTDETAIL,AEMO,PUBLIC\n" *
            "I,NETWORK,EQUIPMENTDETAIL,2,SUBSTATIONID,EQUIPMENTTYPE,EQUIPMENTID,VALIDFROM,VALIDTO,VOLTAGE,DESCRIPTION,LASTCHANGED,ELEMENTID\n" *
            join(equipment, "\n") * "\nC,END OF REPORT,1\n",
    )
    write(
        _G.aemo_network_path(dir, "STATICRATING"),
        "C,SETP.WORLD,DVD_NETWORK_STATICRATING,AEMO,PUBLIC\n" *
            "I,NETWORK,STATICRATING,1,SUBSTATIONID,EQUIPMENTTYPE,EQUIPMENTID,RATINGLEVEL,APPLICATIONID,VALIDFROM,VALIDTO,RATINGVALUE,LASTCHANGED\n" *
            join(ratings, "\n") * "\nC,END OF REPORT,1\n",
    )
    return nothing
end

# Grid with Mike, a named substation no AEMO name matches, between Alpha and Charlie; an Alpha-Bravo double
# circuit and a Charlie-Delta single circuit; a Kilo-Lima line AEMO does not list; Golf and Hotel unconnected.
function _ag_grid(con)
    ids = ["a", "b", "c", "d", "e", "f", "g", "h", "m", "k", "l"]
    names = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel", "Mike", "Kilo", "Lima"]
    lons = [150.0, 150.0, 150.4, 150.4, 151.0, 151.2, 152.0, 152.2, 150.2, 153.0, 153.2]
    lats = [-33.0, -33.2, -33.0, -33.2, -33.0, -33.0, -33.0, -33.0, -33.0, -33.0, -33.0]
    substation = DataFrame(
        substation_id = ids, name = names, osm_feature_id = ids, ga_guid = Vector{Union{Missing, String}}(missing, 11),
        lon = lons, lat = lats, state = fill("NSW", 11), region = fill("NSW1", 11), kind = fill("substation", 11),
    )
    bus = DataFrame(
        bus_id = 1:13, bus_name = vcat(ids .* "_330kV", ["a_132kV", "b_132kV"]), substation_id = vcat(ids, ["a", "b"]),
        voltage_kv = vcat(fill(330.0, 11), [132.0, 132.0]), lon = vcat(lons, lons[1:2]), lat = vcat(lats, lats[1:2]),
        state = fill("NSW", 13), region = fill("NSW1", 13), synchronous_area = fill("MAINLAND", 13),
    )
    segments = [(1, 2, 2), (1, 9, 1), (9, 3, 1), (3, 4, 1), (10, 11, 1), (5, 6, 1)]
    rows = map(enumerate(segments)) do (i, (a, b, n))
        length_km = _G._haversine_km(lons[a], lats[a], lons[b], lats[b])
        p = _G._line_parameters(330.0, length_km, n, false)
        return (
            line_id = "L$(i)", name = missing, from_bus = a, to_bus = b, voltage_kv = 330.0, length_km, circuits = n,
            is_cable = false, r_pu = p.r_pu, x_pu = p.x_pu, b_pu = p.b_pu, rating_mva = p.rating_mva, source = "OSM",
            osm_ids = Int64[i], ga_guid = missing, voltage_source = "OSM", circuits_source = "OSM", rating_source = "INFERRED",
        )
    end
    lines = DataFrame(rows)
    lines.name = Vector{Union{Missing, String}}(missing, nrow(lines))
    lines.ga_guid = Vector{Union{Missing, String}}(missing, nrow(lines))
    lines.in_service_from = Vector{Union{Missing, Date}}(missing, nrow(lines))
    # Buses 12 and 13 are the 132 kV sides of Alpha and Bravo, each behind an inferred 330/132 kV transformer.
    transformer = DataFrame(
        transformer_id = ["T1", "T2"], from_bus = [1, 2], to_bus = [12, 13], primary_kv = [330.0, 330.0],
        secondary_kv = [132.0, 132.0], r_pu = [0.0, 0.0], x_pu = [0.0, 0.0], rating_mva = [0.0, 0.0],
        source = ["INFERRED", "INFERRED"], units = [1, 1], rating_source = ["INFERRED", "INFERRED"],
    )
    report = DataFrame(metric = ["lines"], value = [Float64(nrow(lines))], note = [""])
    for (name, frame) in (
            "NETWORK_SUBSTATION" => substation, "NETWORK_BUS" => bus, "NETWORK_LINE" => lines,
            "NETWORK_TRANSFORMER" => transformer, "NETWORK_BUILD_REPORT" => report,
        )
        _G._write_grid_table!(con, name, frame)
    end
    return nothing
end

_ag_query(con, sql) = DataFrame(DuckDB.execute(con, sql))

@testset "AEMO equipment list" begin
    dir = mktempdir()
    _ag_write_network(dir)
    overrides = joinpath(dir, "overrides.csv")
    write(
        overrides,
        "aemo_from,aemo_to,grid_from,grid_to,voltage_kv,circuits,rating_mva,length_km,note\n" *
            "GOLF,HOTEL,g,h,330,1,900,,listed by AEMO\n" *
            # AEMO lists no such circuit, and a grid substation is unknown: both skipped
            "GOLF,ECHO,g,e,330,1,100,,not listed\n" * "GOLF,HOTEL,g,zz,330,1,900,,unknown substation\n",
    )

    network = _G.read_aemo_network(dir)
    @test nrow(network.circuits) == 9 && nrow(network.substations) == 9
    @test !("REACTOR" in network.circuits.EQUIPMENTID)
    # Units group by substation and snapped pair; the rating is the sum of absolute ratings scaled to all units.
    tx = network.transformers
    @test nrow(tx) == 3 && Set(tx.SUBSTATIONID) == Set(["ALPHA", "BRAVO", "CHARLI"])
    alpha = only(tx[tx.SUBSTATIONID .== "ALPHA", :])
    @test alpha.hv == 330.0 && alpha.lv == 132.0 && alpha.units == 2 && alpha.rated == 2 && alpha.rating_mva == 700.0
    bravo = only(tx[tx.SUBSTATIONID .== "BRAVO", :])
    @test bravo.lv == 132.0 && bravo.units == 1 && bravo.rated == 0 && isnan(bravo.rating_mva)
    @test isnothing(_G.read_aemo_network(mktempdir()))
    cd = only(network.circuits[network.circuits.EQUIPMENTID .== "CD2", :])
    @test cd.rating_mva == 600.0 && cd.from == "CHARLI" && cd.to == "DELTA" && cd.REGIONID == "NSW1"
    @test isnan(only(network.circuits[network.circuits.EQUIPMENTID .== "DE1", :]).rating_mva)

    @testset "matching" begin
        con = DuckDB.DB()
        _ag_grid(con)
        grid = _ag_query(con, "SELECT * FROM NETWORK_SUBSTATION")
        matches = _G.match_aemo_substations(network.substations, grid; aliases = joinpath(dir, "none.csv"))
        @test only(matches[matches.SUBSTATIONID .== "ALPHA", :candidates]) == ["a"]
        @test isempty(only(matches[matches.SUBSTATIONID .== "BLANCH", :candidates]))
        # An alias pairs names the token matcher cannot, and is ignored when its grid substation is absent.
        aliases = joinpath(dir, "aliases.csv")
        write(aliases, "aemo_substation,grid_substation_id,note\nBLANCH,m,spelling\nGOLF,absent,none\n")
        aliased = _G.match_aemo_substations(network.substations, grid; aliases)
        @test only(aliased[aliased.SUBSTATIONID .== "BLANCH", :candidates]) == ["m"]
        @test only(aliased[aliased.SUBSTATIONID .== "GOLF", :candidates]) == ["g"]
        @test _G._aemo_name_similarity("Mt Gambier 132kV", "Mount Gambier Bulk Supply Substation") == 1.0
        DBInterface.close!(con)
    end

    @testset "corridors" begin
        con = DuckDB.DB()
        _ag_grid(con)
        grid = _ag_query(con, "SELECT * FROM NETWORK_SUBSTATION")
        buses = _ag_query(con, "SELECT * FROM NETWORK_BUS")
        lines = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        matches = _G.match_aemo_substations(network.substations, grid; aliases = joinpath(dir, "none.csv"))
        corridors = _G.aemo_corridors(network.circuits, matches, grid, buses, lines)
        corridor(a, b) = only(corridors[(corridors.from .== a) .& (corridors.to .== b), :])
        ab = corridor("ALPHA", "BRAVO")
        @test ab.aemo_circuits == 2 && ab.aemo_rating == 2000.0 && ab.via == "direct" && ab.grid_circuits == 2
        @test ab.holdout && !corridor("CHARLI", "DELTA").holdout
        # Charlie-Delta has two rated circuits, 500 + 600.
        @test corridor("CHARLI", "DELTA").aemo_rating == 1100.0
        # Delta-Echo has a circuit without a rating, so no rating.
        @test corridor("DELTA", "ECHO").aemo_rated == 0 && !corridor("DELTA", "ECHO").found
        # Alpha-Charlie runs through Mike, a named grid substation no AEMO name matches.
        ac = corridor("ALPHA", "CHARLI")
        @test ac.found && ac.via == "relaxed" && length(ac.line_rows) == 2
        plain = _G.aemo_corridors(network.circuits, matches, grid, buses, lines; relaxed = false)
        @test !only(plain[(plain.from .== "ALPHA") .& (plain.to .== "CHARLI"), :found])
        # Golf and Hotel match but are not joined.
        @test corridor("GOLF", "HOTEL").both_matched && !corridor("GOLF", "HOTEL").found
        DBInterface.close!(con)
    end

    @testset "conflation" begin
        con = DuckDB.DB()
        _ag_grid(con)
        before = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        _G._conflate_aemo_equipment!(con, dir; overrides, aliases = joinpath(dir, "none.csv"))
        after = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        metric(name) = only(report[report.metric .== name, :value])
        # Alpha-Bravo: two AEMO circuits of 1000 MVA, like the two OSM circuits, replace the inferred rating.
        @test after.circuits[1] == 2 && after.rating_mva[1] == 2000.0 && after.circuits_source[1] == "AEMO" && after.rating_source[1] == "AEMO"
        @test after.circuits[1] == before.circuits[1] && after.r_pu[1] == before.r_pu[1]
        # Charlie-Delta: one OSM circuit becomes two with 1100 MVA.
        @test after.circuits[4] == 2 && after.rating_mva[4] == 1100.0
        @test after.r_pu[4] ≈ before.r_pu[4] / 2 && after.x_pu[4] ≈ before.x_pu[4] / 2 && after.b_pu[4] ≈ before.b_pu[4] * 2
        # Both Alpha-Mike-Charlie lines carry the one AEMO circuit and its rating.
        @test after.circuits[2:3] == [1, 1] && after.rating_mva[2:3] == [700.0, 700.0]
        # Kilo-Lima is not on an AEMO corridor; unlisted lines keep their values.
        @test after.circuits_source[5] == "OSM" && after.rating_mva[5] == before.rating_mva[5] && after.rating_source[5] == "INFERRED"
        # Echo-Foxtrot has two unrated AEMO circuits: two circuits, the inferred rating per circuit doubled.
        @test after.circuits[6] == 2 && after.rating_mva[6] ≈ 2 * before.rating_mva[6] && after.rating_source[6] == "INFERRED" && after.circuits_source[6] == "AEMO"
        # The override joins Golf and Hotel with AEMO's circuit; the unlisted and unknown overrides are skipped.
        added = after[after.source .== "AEMO", :]
        @test nrow(added) == 1 && added.rating_mva[1] == 900.0 && added.circuits[1] == 1 && added.rating_source[1] == "AEMO"
        @test added.length_km[1] ≈ 1.2 * _G._haversine_km(152.0, -33.0, 152.2, -33.0)
        @test metric("aemo_override_lines_added") == 1 && metric("aemo_override_lines_skipped") == 2
        @test metric("aemo_lines_conflated") == 5 && metric("aemo_corridors_held_out") == 0
        # Transformers: Alpha takes AEMO's two units and 700 MVA, Bravo its unit count only, Charlie's 275/132 kV
        # group has no pair in the grid. The 330/132 kV x on the own rating is 0.14.
        tx = _ag_query(con, "SELECT * FROM NETWORK_TRANSFORMER ORDER BY transformer_id")
        @test tx.units == [2, 1] && tx.source == ["AEMO", "AEMO"] && tx.rating_source == ["AEMO", "INFERRED"]
        @test tx.rating_mva[1] == 700.0 && tx.x_pu[1] ≈ 0.14 * 100 / 700
        @test tx.rating_mva[2] == 280.0 && tx.x_pu[2] ≈ 0.14 * 100 / 280
        @test metric("aemo_transformers_matched") == 2 && metric("aemo_transformers_rated") == 1
        @test metric("aemo_transformers_ambiguous") == 0
        # A second pass leaves the lines as they are.
        _G._conflate_aemo_equipment!(con, dir; overrides, aliases = joinpath(dir, "none.csv"))
        again = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        @test again[1:6, [:circuits, :rating_mva, :r_pu]] == after[1:6, [:circuits, :rating_mva, :r_pu]]
        DBInterface.close!(con)
    end

    @testset "set overrides" begin
        # `action` defaults to `add` when the column is absent.
        legacy = _G._read_line_overrides(overrides)
        @test legacy.action == ["add", "add", "add"]
        sets = joinpath(dir, "sets.csv")
        write(
            sets,
            "aemo_from,aemo_to,grid_from,grid_to,voltage_kv,circuits,rating_mva,length_km,note,action\n" *
                # Kilo-Lima is one OSM circuit; the override makes it two. Alpha-zz has no grid line and is skipped.
                "KILO,LIMA,k,l,330,2,,,second circuit AEMO's list misses,set\n" * "ALPHA,BRAVO,a,zz,330,3,,,no such line,set\n",
        )
        @test _G._read_line_overrides(sets).action == ["set", "set"]
        con = DuckDB.DB()
        _ag_grid(con)
        before = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        _G._conflate_aemo_equipment!(con, dir; overrides = sets, aliases = joinpath(dir, "none.csv"))
        after = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test after.circuits[5] == 2 && after.circuits_source[5] == "AEMO" && after.rating_source[5] == "INFERRED"
        @test after.x_pu[5] ≈ before.x_pu[5] / 2 && after.b_pu[5] ≈ before.b_pu[5] * 2 && after.rating_mva[5] ≈ 2 * before.rating_mva[5]
        @test only(report[report.metric .== "aemo_override_lines_set", :value]) == 1
        # The set lines are the only added or changed ones besides the conflation of the AEMO corridors.
        @test nrow(after) == nrow(before)
        DBInterface.close!(con)
    end

    @testset "parallel circuit with one end listed" begin
        extra = mktempdir()
        _ag_write_network(extra)
        path = _G.aemo_network_path(extra, "EQUIPMENTDETAIL")
        row(s, id, kv) = "D,NETWORK,EQUIPMENTDETAIL,2,$(s),LINE,$(id),\"2003/04/28 16:54:02.000\",\"9999/12/31 00:00:00.000\",$(kv),\"$(id)\",\"2003/04/28 16:54:12.000\",1"
        rows = [
            # ALPBRA_2 lists Alpha only, its sibling ALPBRA_1 lists both ends: Bravo is filled in.
            row("ALPHA", "ALPBRA_1", 330), row("BRAVO", "ALPBRA_1", 330), row("ALPHA", "ALPBRA_2", 330),
            # XX_1 and XX_2 join different pairs, so the stem names no single corridor and XX_3 stays one-ended.
            row("ALPHA", "XX_1", 330), row("BRAVO", "XX_1", 330), row("CHARLI", "XX_2", 330), row("DELTA", "XX_2", 330),
            row("ALPHA", "XX_3", 330),
            # The known end is not on the sibling's pair, or the voltage differs.
            row("ECHO", "YY_1", 330), row("FOXTRO", "YY_1", 330), row("GOLF", "YY_2", 330),
            row("GOLF", "ZZ_1", 330), row("HOTEL", "ZZ_1", 330), row("GOLF", "ZZ_2", 132),
            # A stem that is a voltage prefix is shared by unrelated corridors; a reactor is never a circuit.
            row("ALPHA", "330KV_1", 330), row("BRAVO", "330KV_1", 330), row("ALPHA", "330KV_2", 330),
            row("ECHO", "REACTOR_1", 330), row("FOXTRO", "REACTOR_1", 330), row("ECHO", "REACTOR_2", 330),
        ]
        write(path, replace(read(path, String), "\nC,END OF REPORT,1\n" => "\n" * join(rows, "\n") * "\nC,END OF REPORT,1\n"))
        circuits = _G.read_aemo_network(extra).circuits
        byid = Dict(r.EQUIPMENTID => r for r in eachrow(circuits))
        @test haskey(byid, "ALPBRA_2") && byid["ALPBRA_2"].from == "ALPHA" && byid["ALPBRA_2"].to == "BRAVO"
        @test byid["ALPBRA_2"].end_inferred && byid["ALPBRA_2"].REGIONID == "NSW1" && !byid["ALPBRA_1"].end_inferred
        @test sum(circuits.end_inferred) == 1 && byid["ALPBRA_2"].end_source == "sibling"
        @test !any(in(keys(byid)), ["XX_3", "YY_2", "ZZ_2", "330KV_2", "REACTOR_1", "REACTOR_2"])
    end

    @testset "circuit with one end named in the description" begin
        extra = mktempdir()
        _ag_write_network(extra)
        subs_path = _G.aemo_network_path(extra, "SUBSTATIONDETAIL")
        sub(id, name, region) = "D,NETWORK,SUBSTATIONDETAIL,2,$(id),\"2003/04/28 16:51:08.000\",\"9999/12/31 00:00:00.000\",\"$(name)\",$(region),Owner,\"2003/04/28 16:51:18.000\""
        subs = [
            sub("TUNGKI", "Tungkillo 330kV", "NSW1"), sub("TAILEM", "Tailem Bend 330kV", "NSW1"),
            sub("YASSA", "Yass 330kV", "NSW1"), sub("YASSB", "Yass 330kV", "NSW1"), sub("BRAVO2", "Bravo 132kV", "NSW1"),
            sub("HWTS", "Hazelwood 500kV", "VIC1"), sub("SMTS", "South Morang 500kV", "VIC1"),
        ]
        write(subs_path, replace(read(subs_path, String), "\nC,END OF REPORT,1\n" => "\n" * join(subs, "\n") * "\nC,END OF REPORT,1\n"))
        path = _G.aemo_network_path(extra, "EQUIPMENTDETAIL")
        row(s, id, kv, description) = "D,NETWORK,EQUIPMENTDETAIL,2,$(s),LINE,$(id),\"2003/04/28 16:54:02.000\",\"9999/12/31 00:00:00.000\",$(kv),\"$(description)\",\"2003/04/28 16:54:12.000\",1"
        rows = [
            # Both ends named: Tungkillo is the only 330 kV substation of that name.
            row("ALPHA", "3J", 330, "Alpha-Tungkillo 3J 330kV LINE"),
            # An abbreviated name: `Tailem_Bnd` for Tailem Bend.
            row("GOLF", "3K", 330, "Golf-Tailem_Bnd 3K 330kV LINE"),
            # Two substations are called Yass: no unique match.
            row("CHARLI", "3L", 330, "Charlie-Yass 3L 330kV LINE"),
            # Delta, the known end, is not in the description.
            row("DELTA", "3M", 330, "Foxtrot-Tungkillo 3M 330kV LINE"),
            # A line to a tee point or through a third substation joins no second substation.
            row("ECHO", "3N_T", 330, "Echo-Tungkillo-T 330kV LINE"), row("ECHO", "3O", 330, "Echo-Tungkillo-Tailem Bend 3O 330kV LINE"),
            # A line listed once per end is one circuit.
            row("BRAVO", "3P", 330, "Bravo-Tungkillo 3P 330kV LINE"), row("TUNGKI", "3P/1", 330, "Bravo-Tungkillo 3P 330kV LINE"),
            # Bravo 132 kV and Bravo 330 kV are one site, joined by a transformer.
            row("BRAVO", "3Q", 330, "Bravo-Bravo 3Q 330kV LINE"),
            # AusNet ids carry the codes of both ends.
            row("HWTS", "HWTS_SMTS1_500", 500, "Hazelwood S Morang 1 500kV LINE"),
            # The other end is a substation of another region: not matched.
            row("ALPHA", "3R", 330, "Alpha-Hazelwood 3R 330kV LINE"),
        ]
        write(path, replace(read(path, String), "\nC,END OF REPORT,1\n" => "\n" * join(rows, "\n") * "\nC,END OF REPORT,1\n"))
        circuits = _G.read_aemo_network(extra).circuits
        byid = Dict(r.EQUIPMENTID => r for r in eachrow(circuits))
        @test byid["3J"].end_source == "description" && byid["3J"].end_inferred
        @test (byid["3J"].from, byid["3J"].to) == ("ALPHA", "TUNGKI") && byid["3J"].REGIONID == "NSW1"
        @test (byid["3K"].from, byid["3K"].to) == ("GOLF", "TAILEM")
        @test !any(in(keys(byid)), ["3L", "3M", "3N_T", "3O", "3Q", "3R"])
        @test haskey(byid, "3P") && !haskey(byid, "3P/1") && (byid["3P"].from, byid["3P"].to) == ("BRAVO", "TUNGKI")
        @test (byid["HWTS_SMTS1_500"].from, byid["HWTS_SMTS1_500"].to) == ("HWTS", "SMTS") && byid["HWTS_SMTS1_500"].REGIONID == "VIC1"
        # The declared circuits keep an empty source.
        @test all(s -> s == "", circuits.end_source[.!circuits.end_inferred])
        @test sum(circuits.end_source .== "description") == 4
        # The resolver reports why a circuit stays one-ended.
        index = _G._aemo_substation_index(_G.read_aemo_network(extra).substations)
        status(id, known, description, kv) = _G._aemo_resolve_end(id, known, description, kv, index).status
        @test status("3L", "CHARLI", "Charlie-Yass 3L 330kV LINE", 330.0) == :ambiguous
        @test status("3M", "DELTA", "Foxtrot-Tungkillo 3M 330kV LINE", 330.0) == :known_end_absent
        @test status("3N_T", "ECHO", "Echo-Tungkillo-T 330kV LINE", 330.0) == :tee
        @test status("3Q", "BRAVO", "Bravo-Bravo 3Q 330kV LINE", 330.0) == :same_site
        @test status("3S", "UNKNOWN", "Alpha-Bravo 330kV LINE", 330.0) == :known_unlisted
        # Words: a prefix, a subsequence and an initial stand for a name word.
        @test _G._aemo_word_match("tungk", "tungkillo") && _G._aemo_word_match("bnd", "bend") && _G._aemo_word_match("n", "north")
        @test !_G._aemo_word_match("xyz", "tungkillo") && !_G._aemo_word_match("be", "bend")
    end

    @testset "through circuits" begin
        extra = mktempdir()
        _ag_write_network(extra)
        path = _G.aemo_network_path(extra, "EQUIPMENTDETAIL")
        row(s, id) = "D,NETWORK,EQUIPMENTDETAIL,2,$(s),LINE,$(id),\"2003/04/28 16:54:02.000\",\"9999/12/31 00:00:00.000\",330,\"$(id)\",\"2003/04/28 16:54:12.000\",1"
        # AD1 joins Alpha and Delta; the grid line runs through Charlie, where the Charlie-Delta and Alpha-Charlie circuits end.
        write(path, replace(read(path, String), "\nC,END OF REPORT,1\n" => "\n" * join([row("ALPHA", "AD1"), row("DELTA", "AD1")], "\n") * "\nC,END OF REPORT,1\n"))
        network = _G.read_aemo_network(extra)
        con = DuckDB.DB()
        _ag_grid(con)
        subs, buses, lines = (_ag_query(con, "SELECT * FROM NETWORK_$(t)") for t in ("SUBSTATION", "BUS", "LINE"))
        matches = _G.match_aemo_substations(network.substations, subs; aliases = joinpath(extra, "none.csv"))
        with = _G.aemo_corridors(network.circuits, matches, subs, buses, lines)
        without = _G.aemo_corridors(network.circuits, matches, subs, buses, lines; through = false)
        i = findfirst(==("ALPHA|DELTA|330"), with.key)
        @test with.via[i] == "through" && with.found[i] && length(with.line_rows[i]) == 3
        @test !without.found[i] && without.via[i] == ""
        # The other corridors are found the same way with and without.
        @test with.via[with.key .!= "ALPHA|DELTA|330"] == without.via[without.key .!= "ALPHA|DELTA|330"]
        # The conflation adds the through circuit to the lines it runs along, capped at their OSM tag: Alpha-Mike has one
        # circuit tagged and AEMO lists one on Alpha-Charlie, so it stays at 1; Charlie-Delta takes its two AEMO circuits.
        none = joinpath(extra, "overrides.csv")
        write(none, "aemo_from,aemo_to,grid_from,grid_to,voltage_kv,circuits,rating_mva,length_km,note,action\n")
        _G._conflate_aemo_equipment!(con, extra; overrides = none, aliases = joinpath(extra, "none.csv"))
        after = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        @test after.circuits[2:4] == [1, 1, 2]
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test only(report[report.metric .== "aemo_lines_through", :value]) == 0
        DBInterface.close!(con)

        # A line the OSM tag counts three circuits on, with two AEMO circuits on its own corridor and one through circuit,
        # carries the sum of three, capped at the tag; with a tag of four it is capped at the sum.
        for (tag, expected) in ((3, 3), (4, 3))
            con = DuckDB.DB()
            _ag_grid(con)
            DuckDB.execute(con, "UPDATE NETWORK_LINE SET circuits = $(tag) WHERE line_id = (SELECT line_id FROM NETWORK_LINE ORDER BY line_id OFFSET 3 LIMIT 1)")
            _G._conflate_aemo_equipment!(con, extra; overrides = none, aliases = joinpath(extra, "none.csv"))
            summed = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
            @test summed.circuits[4] == expected && summed.circuits_source[4] == "AEMO"
            report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
            @test only(report[report.metric .== "aemo_lines_through", :value]) == 1
            DBInterface.close!(con)
        end
    end

    @testset "in-service dates" begin
        dates = joinpath(dir, "in_service.csv")
        write(
            dates,
            "grid_from,grid_to,voltage_kv,in_service_from,note\n" *
                # Kilo-Lima (L5) in either direction; no 132 kV line there and an unknown substation: both skipped
                "l,k,330,2026-07-01,reviewed\n" * "k,l,132,2026-07-01,no such voltage\n" * "k,zz,330,2026-07-01,unknown\n",
        )
        con = DuckDB.DB()
        _ag_grid(con)
        @test _G._apply_line_in_service!(con, dates) == 1
        lines = _ag_query(con, "SELECT line_id, in_service_from FROM NETWORK_LINE ORDER BY line_id")
        @test lines.in_service_from[5] == Date(2026, 7, 1) && count(!ismissing, lines.in_service_from) == 1
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test only(report[report.metric .== "lines_with_in_service_date", :value]) == 1
        @test only(report[report.metric .== "in_service_rows_skipped", :value]) == 2
        # A repeat call with an absent file clears the dates and leaves one row per metric.
        @test _G._apply_line_in_service!(con, joinpath(dir, "none.csv")) == 0
        @test all(ismissing, _ag_query(con, "SELECT in_service_from FROM NETWORK_LINE").in_service_from)
        @test count(==("lines_with_in_service_date"), _ag_query(con, "SELECT metric FROM NETWORK_BUILD_REPORT").metric) == 1
        DBInterface.close!(con)
        # The committed file is well formed: dated rows with a note.
        committed = _G.DataFrame(DuckDB.execute(DuckDB.DB(), "SELECT * FROM read_csv('$(_G._LINE_IN_SERVICE_CSV)', header = true, all_varchar = true)"))
        @test names(committed) == ["grid_from", "grid_to", "voltage_kv", "in_service_from", "note"]
        @test all(!isempty, committed.note) && all(d -> Date(d) >= Date(2000), committed.in_service_from)
    end

    @testset "transformers filed under N/A" begin
        subs = _G.DataFrame(
            SUBSTATIONID = ["SMTS", "ELTS", "KILO"], DESCRIPTION = ["South Morang 330kV", "Elliot Tee", "Kilo Lima 220kV"],
            REGIONID = ["VIC1", "NSW1", "VIC1"],
        )
        row(sub, id, v, d) = (SUBSTATIONID = sub, EQUIPMENTTYPE = "TRANS", EQUIPMENTID = id, VOLTAGE = v, DESCRIPTION = d)
        equipment = _G.DataFrame(
            [
                row("SMTS", "H3", "330_220", "S Morang H3 330/220kV XFMR"),
                row("N/A", "N/A", "330_220", "S Morang H1 330/220kV XFMR"),
                row("N/A", "H3", "330_220", "S Morang H3 330/220kV XFMR"),
                row("N/A", "R1", "220_132", "ELTS R1 220/132kV XFMR"),
                row("N/A", "N/A", "330_132", "Nowhere 2 330/132kV XFMR"),
                row("N/A", "N/A", "330_132", "PorcupRgWF 330/132kV XFMR"),
            ]
        )
        fixed, n = _G._aemo_recover_transformer_substations(equipment, subs)
        # Rule 1: a prefix shared with a unit that has one substation; an N/A unit id takes the unit token and a
        # repeated id at the substation takes the description. Rule 2: the prefix is a substation id.
        @test fixed.SUBSTATIONID[2:4] == ["SMTS", "SMTS", "ELTS"]
        @test fixed.EQUIPMENTID[2:4] == ["H1", "S Morang H3 330/220kV XFMR", "R1"]
        # No match: left as N/A.
        @test fixed.SUBSTATIONID[5:6] == ["N/A", "N/A"] && n == 3
        @test _G._aemo_transformer_name("S Morang H1 330/220kV XFMR") == ("S Morang", "H1")
        # The recovered units now count as units of their substation.
        units = _G._aemo_transformers(fixed, _G.DataFrame(RATINGLEVEL = String[], EQUIPMENTTYPE = String[], RATINGVALUE = String[], SUBSTATIONID = String[], EQUIPMENTID = String[]))
        @test only(units[units.SUBSTATIONID .== "SMTS", :units]) == 3
    end

    @testset "normally open transformers" begin
        open_csv = joinpath(dir, "transformer_open.csv")
        # Alpha's 330/132 kV transformer (T1) opens; an unknown substation is skipped.
        write(open_csv, "grid_substation,primary_kv,secondary_kv,note\n" * "a,330,132,reviewed\n" * "zz,330,132,unknown\n")
        con = DuckDB.DB()
        _ag_grid(con)
        @test _G._apply_transformer_open!(con, open_csv) == 1
        @test _ag_query(con, "SELECT transformer_id FROM NETWORK_TRANSFORMER").transformer_id == ["T2"]
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test only(report[report.metric .== "transformers_open", :value]) == 1
        @test only(report[report.metric .== "transformer_open_rows_skipped", :value]) == 1
        # A repeat call returns the same count and leaves one row per metric.
        @test _G._apply_transformer_open!(con, open_csv) == 1
        @test nrow(_ag_query(con, "SELECT * FROM NETWORK_TRANSFORMER")) == 1
        metrics = _ag_query(con, "SELECT metric FROM NETWORK_BUILD_REPORT").metric
        @test count(==("transformers_open"), metrics) == 1 && count(==("transformer_open_rows_skipped"), metrics) == 1
        DBInterface.close!(con)
        # The committed file is well formed: voltage pairs and a note.
        committed = _G.DataFrame(DuckDB.execute(DuckDB.DB(), "SELECT * FROM read_csv('$(_G._TRANSFORMER_OPEN_CSV)', header = true, all_varchar = true)"))
        @test names(committed) == ["grid_substation", "primary_kv", "secondary_kv", "note"]
        @test all(!isempty, committed.note) && all(parse.(Float64, committed.primary_kv) .> parse.(Float64, committed.secondary_kv))
    end

    @testset "normally open lines" begin
        open_csv = joinpath(dir, "line_open.csv")
        # Kilo-Lima (L5) opens, named in either direction; a 132 kV row and an unknown substation are skipped.
        write(open_csv, "grid_from,grid_to,voltage_kv,note\n" * "l,k,330,reviewed\n" * "k,l,132,no such voltage\n" * "k,zz,330,unknown\n")
        con = DuckDB.DB()
        _ag_grid(con)
        n = nrow(_ag_query(con, "SELECT * FROM NETWORK_LINE"))
        @test _G._apply_line_open!(con, open_csv) == 1
        ids = _ag_query(con, "SELECT line_id FROM NETWORK_LINE").line_id
        @test length(ids) == n - 1 && !("L5" in ids)
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test only(report[report.metric .== "lines_open", :value]) == 1
        @test only(report[report.metric .== "line_open_rows_skipped", :value]) == 2
        # A repeat call returns the same count and leaves one row per metric.
        @test _G._apply_line_open!(con, open_csv) == 1
        @test nrow(_ag_query(con, "SELECT * FROM NETWORK_LINE")) == n - 1
        @test count(==("lines_open"), _ag_query(con, "SELECT metric FROM NETWORK_BUILD_REPORT").metric) == 1
        DBInterface.close!(con)
        # The committed file is well formed: a voltage and a note on every row.
        committed = _G.DataFrame(DuckDB.execute(DuckDB.DB(), "SELECT * FROM read_csv('$(_G._LINE_OPEN_CSV)', header = true, all_varchar = true)"))
        @test names(committed) == ["grid_from", "grid_to", "voltage_kv", "note"]
        @test all(!isempty, committed.note) && all(parse.(Float64, committed.voltage_kv) .>= 66)
    end

    @testset "bus splits" begin
        split_csv = joinpath(dir, "bus_split.csv")
        # Alpha's 330 kV bus (with the 330/132 kV transformer T1) splits from the line to Bravo (L1, two circuits).
        write(split_csv, "grid_substation,voltage_kv,secondary_kv,grid_to,note\n" * "a,330,132,b,reviewed\n" * "a,330,132,zz,unknown\n")
        con = DuckDB.DB()
        _ag_grid(con)
        original = only(eachrow(_ag_query(con, "SELECT * FROM NETWORK_LINE WHERE line_id = 'L1'")))
        @test _G._apply_bus_split!(con, split_csv) == 1
        bus = only(eachrow(_ag_query(con, "SELECT * FROM NETWORK_BUS WHERE bus_name = 'a_330kV_split'")))
        @test bus.substation_id == "a" && bus.voltage_kv == 330.0 && bus.bus_id == 14
        @test _ag_query(con, "SELECT to_bus FROM NETWORK_TRANSFORMER WHERE transformer_id = 'T1'").to_bus == [12]
        @test _ag_query(con, "SELECT from_bus FROM NETWORK_TRANSFORMER ORDER BY transformer_id").from_bus == [14, 2]
        line = only(eachrow(_ag_query(con, "SELECT * FROM NETWORK_LINE WHERE line_id = 'L7'")))
        @test line.from_bus == 2 && line.to_bus == 14 && line.circuits == 1 && line.circuits_source == "AEMO"
        @test line.x_pu ≈ original.x_pu * original.circuits && line.rating_mva ≈ original.rating_mva / original.circuits
        @test line.name == "L1 (split)" && line.voltage_kv == 330.0
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        @test only(report[report.metric .== "bus_splits", :value]) == 1
        @test only(report[report.metric .== "bus_split_rows_skipped", :value]) == 1
        # A repeat call returns the same count and adds nothing.
        @test _G._apply_bus_split!(con, split_csv) == 1
        @test nrow(_ag_query(con, "SELECT * FROM NETWORK_BUS")) == 14 && nrow(_ag_query(con, "SELECT * FROM NETWORK_LINE")) == 7
        metrics = _ag_query(con, "SELECT metric FROM NETWORK_BUILD_REPORT").metric
        @test count(==("bus_splits"), metrics) == 1 && count(==("bus_split_rows_skipped"), metrics) == 1
        @test _G._apply_bus_split!(con, joinpath(dir, "none.csv")) == 0
        DBInterface.close!(con)
        # The committed file is well formed: voltage pair and a note.
        committed = _G.DataFrame(DuckDB.execute(DuckDB.DB(), "SELECT * FROM read_csv('$(_G._BUS_SPLIT_CSV)', header = true, all_varchar = true)"))
        @test names(committed) == ["grid_substation", "voltage_kv", "secondary_kv", "grid_to", "note"]
        @test all(!isempty, committed.note) && all(parse.(Float64, committed.voltage_kv) .> parse.(Float64, committed.secondary_kv))
    end

    @testset "holdout" begin
        con = DuckDB.DB()
        _ag_grid(con)
        before = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        _G._conflate_aemo_equipment!(con, dir; holdout = true, overrides, aliases = joinpath(dir, "none.csv"))
        after = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        report = _ag_query(con, "SELECT * FROM NETWORK_BUILD_REPORT")
        # Alpha-Bravo is in the holdout sample: its line keeps the OSM and textbook values.
        @test after.rating_mva[1] == before.rating_mva[1] && after.rating_source[1] == "INFERRED" && after.circuits_source[1] == "OSM"
        @test after.rating_mva[4] == 1100.0
        @test only(report[report.metric .== "aemo_corridors_held_out", :value]) == 1
        # Each transformer group is held out by its hash key; those that are keep the typical-value inference.
        tx = _ag_query(con, "SELECT * FROM NETWORK_TRANSFORMER ORDER BY transformer_id")
        held = [_G.aemo_holdout("$(s)|330|132") for s in ("ALPHA", "BRAVO")]
        @test tx.source == [h ? "INFERRED" : "AEMO" for h in held]
        DBInterface.close!(con)
    end

    @testset "build without NETWORK files" begin
        con = DuckDB.DB()
        _ag_grid(con)
        before = _ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id")
        @test_logs (:warn, r"not conflated") _G._conflate_aemo_equipment!(con, mktempdir())
        @test isequal(_ag_query(con, "SELECT * FROM NETWORK_LINE ORDER BY line_id"), before)
        DBInterface.close!(con)
    end
end
