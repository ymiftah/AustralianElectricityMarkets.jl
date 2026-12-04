import XLSX

# A synthetic workbook with the three IASR sheets, a few rows each and shifted away from the real layout.
function write_mock_iasr(path::AbstractString)
    pad(row...) = Any[missing; collect(row)...]
    blank = pad()
    XLSX.openxlsx(path; mode = "w") do xf
        cap = xf[1]
        XLSX.rename!(cap, "Network capability")
        cap_rows = [
            pad("Go to Assumptions Summary"), blank, blank,
            pad("Flow path transfer capability (MW)"), blank,
            pad("Flow Paths", "Forward direction capability approximation (MW)", missing, missing, "Reverse direction capability approximation (MW)"),
            pad(missing, "Peak demand", "Summer typical", "Winter refernce", "Peak demand", "Summer typical", "Winter refernce"),
            pad("CQ-NQ", 1200, 1200, 1400, 800, 800, 800),
            pad("NNSW-SQ (Terranora)", 0, 50, 50, 130, 150, 200),
            pad("SNSW-CNSW", "2700\n(Snowy 2.0 generation\n or pump load <= 660)", 2700, 2950, "2,320\n", 2320, 2590),
            pad("CNSW-SNW-NTH", 4490, 4490, 4730, "n/a", 4490, 4730),
            pad("Additional table notes:"),
            blank,
            pad("Interconnector transfer capability (MW)"),
            pad("Flow Paths", "Forward direction capability approximation (MW)", missing, missing, "Reverse direction capability approximation (MW)"),
            pad(missing, "Peak demand", "Summer typical", "Winter refernce", "Peak demand", "Summer typical", "Winter refernce"),
            pad("CQ-NQ", 1, 1, 1, 1, 1, 1),
        ]
        for (i, r) in enumerate(cap_rows), (j, v) in enumerate(r)
            ismissing(v) || (cap[XLSX.CellRef(i, j)] = v)
        end
        losses = XLSX.addsheet!(xf, "Network losses")
        loss_rows = [
            pad("Network loss equations"), blank, blank, blank,
            pad("Existing Flow Paths"),
            pad("This table describes the loss equations"),
            pad("Flow Path", "Interconnector/Flow path Name", "From region/sub-region", "To region/Subregion", "Loss Equation", "MLF Equation", "From region loss proportion", "To region loss proportion", "Notes"),
            pad("SQ-CQ", "Southern Queensland (SQ) to Central Queensland (CQ)", "SQ", "CQ", "'= -0.0441 *SQ-CQt + 4.4756e-05*SQ-CQt^2", "'= 0.9559 + 8.9513e-05*SQ-CQt ", 0.3183, 0.6817),
            pad("TAS – SEV", "Basslink", "TAS", "SEV", "P(send) = P(receive) + [ (-3.92x10-3) * P(receive) ]", "prose", 0.5, 0.5),
            blank,
            pad("Committed/Anticipated Projects"),
            pad("Flow Path", "Development Option", "From region", "To region", "Loss Equation", "MLF Equation"),
            pad("SNSW-CNSW", "Humelink", "SNSW", "CNSW", "'= -0.0371 *SNSW-CNSWt + 2.5934e-05*SNSW-CNSWt^2", "x"),
        ]
        for (i, r) in enumerate(loss_rows), (j, v) in enumerate(r)
            ismissing(v) || (losses[XLSX.CellRef(i, j)] = v)
        end
        repr = XLSX.addsheet!(xf, "Network representation")
        repr_rows = [
            blank, blank, blank, blank, blank, blank,
            pad("Flow path definition", "Definition of interconnector or flow path boundaries"),
            pad("CQ-NQ", "Bouldercombe-Nebo 275 kV (1 circuit)\nBroadsound-Nebo 275 kV (3 circuits)"),
            pad("WNV-CSA (Murraylink)", "Red Cliffs-Monash HVDC cable"),
            blank,
            pad("Sub-regional Reference Nodes"), blank,
            pad("NEM region", "ISP sub-region", "Sub-regional reference node"),
            pad("Queensland", "Northern Queensland (NQ)", "Ross 275 kV"),
            pad(missing, "Central Queensland (CQ)", "Broadsound 275 kV"),
            pad("New South Wales", "Southern NSW (SNSW)", "Canberra 330 kV"),
            blank,
            pad("Regional topology representation"),
        ]
        for (i, r) in enumerate(repr_rows), (j, v) in enumerate(r)
            ismissing(v) || (repr[XLSX.CellRef(i, j)] = v)
        end
    end
    return path
end

@testset "IASR workbook readers" begin
    mktempdir() do dir
        path = write_mock_iasr(joinpath(dir, "iasr.xlsx"))

        t = read_iasr_transfer_capability(path)
        @test unique(t.flow_path) == ["CQ-NQ", "NNSW-SQ (Terranora)", "SNSW-CNSW", "CNSW-SNW-NTH"]
        @test nrow(t) == 4 * 6
        row(path, dir, c) = only(eachrow(t[(t.flow_path .== path) .& (t.direction .== dir) .& (t.condition .== c), :]))
        @test row("CQ-NQ", "forward", "winter_reference").limit_mw == 1400
        @test row("CQ-NQ", "reverse", "peak_demand").limit_mw == 800
        @test ismissing(row("CQ-NQ", "reverse", "peak_demand").note)
        @test row("SNSW-CNSW", "forward", "peak_demand").limit_mw == 2700
        @test occursin("Snowy 2.0", row("SNSW-CNSW", "forward", "peak_demand").note)
        @test row("SNSW-CNSW", "reverse", "peak_demand").limit_mw == 2320
        @test ismissing(row("CNSW-SNW-NTH", "reverse", "peak_demand").limit_mw)
        @test row("CNSW-SNW-NTH", "reverse", "peak_demand").note == "n/a"

        l = read_iasr_loss_equations(path)
        @test l.flow_path == ["SQ-CQ", "TAS-SEV"]
        @test l.from_node == ["SQ", "TAS"] && l.to_node == ["CQ", "SEV"]
        @test l.linear_coefficient[1] ≈ -0.0441
        @test l.quadratic_coefficient[1] ≈ 4.4756e-5
        @test l.constant[1] == 0
        @test l.from_loss_proportion[1] ≈ 0.3183
        @test all(ismissing, (l.linear_coefficient[2], l.quadratic_coefficient[2], l.constant[2]))
        @test startswith(l.loss_equation[2], "P(send)")

        f = read_iasr_flow_paths(path)
        @test f.flow_path == ["CQ-NQ", "WNV-CSA (Murraylink)"]
        @test startswith(f.definition[1], "Bouldercombe-Nebo 275 kV")

        r = read_iasr_reference_nodes(path)
        @test r.region == ["Queensland", "Queensland", "New South Wales"]
        @test r.isp_node == ["NQ", "CQ", "SNSW"]
        @test r.subregion_name[3] == "Southern NSW"
        @test r.reference_node == ["Ross 275 kV", "Broadsound 275 kV", "Canberra 330 kV"]

        @test_throws ArgumentError read_iasr_flow_paths(joinpath(dir, "missing.xlsx"))
    end
end

@testset "populate_iasr" begin
    mktempdir() do root
        model = write_isp_cache_fixture(joinpath(root, "model"))
        config = HiveConfiguration(; hive_location = joinpath(root, "cache"))
        workbook = write_mock_iasr(joinpath(root, "iasr.xlsx"))
        @test_throws ArgumentError populate_iasr(config, workbook) # no ISP cache yet
        path = build_isp_cache(config, model)
        @test populate_iasr(config, workbook) == path
        query(sql) = begin
            db = DuckDB.DB(path; readonly = true)
            try
                return DataFrame(DuckDB.execute(db, sql))
            finally
                DuckDB.close(db)
            end
        end
        @test query("SELECT count(*) AS n FROM iasr.transfer_capability").n == [24]
        @test query("SELECT flow_path FROM iasr.loss_equations ORDER BY flow_path").flow_path == ["SQ-CQ", "TAS-SEV"]
        @test query("SELECT count(*) AS n FROM iasr.flow_paths").n == [2]
        @test query("SELECT isp_node FROM iasr.reference_nodes ORDER BY isp_node").isp_node == ["CQ", "NQ", "SNSW"]
        links = query("SELECT * FROM iasr.line_flow_paths")
        @test sort(links.flow_path[links.plexos_line .== "CNSW-SNW"]) == ["CNSW-SNW-NTH", "CNSW-SNW-STH"]
        @test !("Marinus" in links.plexos_line)
        @test links == iasr_line_flow_paths()
        meta = query("SELECT * FROM cache_meta.iasr_source")
        @test meta.workbook == ["iasr.xlsx"] && length(only(meta.sha256)) == 64
        @test query("SELECT layout_version FROM cache_meta.cache").layout_version == [2] # the layout check still passes
        @test build_isp_cache(config, model) == path

        # Idempotent: an existing schema is kept, without reading the workbook, unless force_new.
        @test populate_iasr(config, joinpath(root, "absent.xlsx")) == path
        @test nrow(query("SELECT * FROM cache_meta.iasr_source")) == 1
        @test_throws ArgumentError populate_iasr(config, joinpath(root, "absent.xlsx"); force_new = true)
        @test query("SELECT count(*) AS n FROM iasr.flow_paths").n == [2]
        populate_iasr(config, workbook; force_new = true)
        @test nrow(query("SELECT * FROM cache_meta.iasr_source")) == 1

        # A failure inside the transaction leaves the cache unchanged.
        bad = write_mock_iasr(joinpath(root, "bad.xlsx"))
        db = DuckDB.DB(path)
        DuckDB.execute(db, "DROP SCHEMA iasr CASCADE")
        DuckDB.execute(db, "DELETE FROM cache_meta.iasr_source")
        DuckDB.close(db)
        @test !AustralianElectricityMarketsData._has_iasr_schema(path)
        populate_iasr(config, bad)
        @test AustralianElectricityMarketsData._has_iasr_schema(path)
    end
end
