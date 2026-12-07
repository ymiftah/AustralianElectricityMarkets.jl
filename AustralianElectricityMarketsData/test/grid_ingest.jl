# Grid ingestion tests (Overpass JSON, GA GeoJSON, raw tables).

import AustralianElectricityMarketsData as AEMData
using DataFrames: DataFrame, nrow
using Logging: NullLogger, with_logger

ingest_fixtures = joinpath(@__DIR__, "fixtures", "grid")
ingest_osm_paths = Dict("QLD" => joinpath(ingest_fixtures, "osm_QLD.json"), "NSW" => joinpath(ingest_fixtures, "osm_NSW.json"))
ingest_ga_paths = Dict(layer => joinpath(ingest_fixtures, "ga_$(layer).geojson") for layer in 0:2)

# Column name => DuckDB type of a table written from `frame`.
function ingest_column_types(frame::DataFrame, table::String)
    db = DuckDB.DB()
    conn = DuckDB.connect(db)
    AEMData._write_grid_frame!(conn, frame, table)
    described = DataFrame(DuckDB.execute(conn, "DESCRIBE $(table)"))
    DuckDB.disconnect(conn)
    return Dict(String(r.column_name) => String(r.column_type) for r in eachrow(described))
end

@testset "Overpass query and download" begin
    places_query = AEMData._overpass_places_query(("ACT", "TAS"))
    @test occursin("\"ISO3166-2\"=\"AU-ACT\"", places_query) && occursin("\"ISO3166-2\"=\"AU-TAS\"", places_query)
    @test occursin("node(area.a)[\"place\"~\"^(city|town|suburb|village|hamlet)\$\"]", places_query)
    query = AEMData._overpass_query("ACT")
    @test occursin("[out:json][timeout:600]", query)
    @test occursin("\"ISO3166-2\"=\"AU-ACT\"", query)
    @test occursin("power\"~\"^(line|cable)\$", query)
    @test occursin("nwr(area.a)[\"power\"=\"substation\"]", query)
    @test occursin("nwr(area.a)[\"power\"=\"plant\"]", query)
    @test occursin("out body geom;", query)

    calls = []
    answers = [(status = 504, body = UInt8[]), (status = 429, body = UInt8[]), (status = 200, body = Vector{UInt8}("{}"))]
    fake_post = function (url, headers, body; kwargs...)
        push!(calls, (url, headers, body))
        return popfirst!(answers)
    end
    sleeps = Float64[]
    mktempdir() do dir
        dest = joinpath(dir, "sub", "osm_SA.json")
        @test AEMData._download_overpass(
            "SA", dest; endpoint = "https://example.test/api", post = fake_post, sleep_fn = s -> push!(sleeps, s)
        ) == dest
        @test read(dest, String) == "{}"
    end
    @test length(calls) == 3
    posted = String[]
    mktempdir() do dir
        ok_post = (url, headers, body; kwargs...) -> (push!(posted, body); (status = 200, body = Vector{UInt8}("{}")))
        @test AEMData._download_places(joinpath(dir, "osm_places.json"); post = ok_post) == joinpath(dir, "osm_places.json")
    end
    @test only(posted) == "data=" * AEMData.HTTP.URIs.escapeuri(AEMData._overpass_places_query())
    @test calls[1][1] == "https://example.test/api"
    @test any(h -> h.first == "User-Agent" && h.second == "AustralianElectricityMarkets.jl", calls[1][2])
    @test startswith(calls[1][3], "data=") && occursin("AU-SA", calls[1][3])
    @test length(sleeps) == 2 && sleeps[2] > sleeps[1]

    failing = (url, headers, body; kwargs...) -> (status = 429, body = UInt8[])
    mktempdir() do dir
        @test_throws AEMData.TransientDownloadError AEMData._download_overpass(
            "SA", joinpath(dir, "x.json"); post = failing, sleep_fn = _ -> nothing, max_attempts = 2
        )
        notfound = (url, headers, body; kwargs...) -> (status = 400, body = UInt8[])
        @test_throws AEMData.MissingDataError AEMData._download_overpass(
            "SA", joinpath(dir, "x.json"); post = notfound
        )
    end
end

@testset "GA and facility downloads" begin
    urls = String[]
    feature(i) = """{"type":"Feature","geometry":{"type":"Point","coordinates":[1,2]},"properties":{"ga_guid":"G$i"}}"""
    fake_get = function (url; kwargs...)
        push!(urls, url)
        count = length(urls) == 1 ? AEMData.GA_PAGE_SIZE : 3
        body = """{"type":"FeatureCollection","features":[""" * join((feature(i) for i in 1:count), ",") * "]}"
        return (status = 200, body = Vector{UInt8}(body))
    end
    mktempdir() do dir
        dest = joinpath(dir, "ga_2.geojson")
        AEMData._download_ga_layer(2, dest; http_get = fake_get)
        merged = AEMData.JSON3.read(read(dest))
        @test merged.type == "FeatureCollection"
        @test length(merged.features) == AEMData.GA_PAGE_SIZE + 3
    end
    @test length(urls) == 2
    @test startswith(
        urls[1], "https://services.ga.gov.au/gis/rest/services/National_Electricity_Infrastructure/MapServer/2/query?where=1%3D1"
    )
    @test occursin("resultOffset=0&resultRecordCount=1000", urls[1])
    @test occursin("resultOffset=1000&resultRecordCount=1000", urls[2])
    @test occursin("outSR=4326&f=geojson", urls[1])

    refused = (url; kwargs...) -> (status = 403, body = UInt8[])
    mktempdir() do dir
        @test_throws AEMData.MissingDataError AEMData._download_ga_layer(0, joinpath(dir, "x"); http_get = refused)
    end

    fetched = String[]
    fake_fetch = function (url; dest = nothing, kwargs...)
        push!(fetched, url)
        return (status = 200, body = UInt8[])
    end
    mktempdir() do dir
        AEMData._download_facilities(joinpath(dir, "f.parquet"); http_get = fake_fetch)
    end
    @test fetched == ["https://github.com/ymiftah/nemdb/releases/download/data-v2/facilities_nem.parquet"]
end

@testset "OSM tables" begin
    @test AEMData._parse_output_mw("150 MW") == 150.0
    @test AEMData._parse_output_mw("1.2 GW") ≈ 1200.0
    @test AEMData._parse_output_mw("500 kW") ≈ 0.5
    @test AEMData._parse_output_mw("150") == 150.0
    @test ismissing(AEMData._parse_output_mw("yes"))
    @test ismissing(AEMData._parse_output_mw(missing))

    tables = AEMData._osm_tables(ingest_osm_paths)
    lines = tables.OSM_LINE
    @test nrow(lines) == 3
    @test sort(lines.osm_id) == [1001, 1002, 2001]
    first_line = only(eachrow(lines[lines.osm_id .== 1001, :]))
    @test first_line.voltage == "275000;132000"
    @test first_line.circuits == "2;1"
    @test first_line.name == "Two Voltage Line"
    @test first_line.state == "QLD"
    @test first_line.node_ids == [11, 12, 13]
    @test first_line.lons == [150.0, 150.1, 150.2]
    @test first_line.lats == [-27.0, -27.1, -27.2]
    cable = only(eachrow(lines[lines.osm_id .== 1002, :]))
    @test cable.power == "cable" && cable.location == "underground" && cable.cables == "3"
    @test ismissing(cable.name)
    @test only(lines[lines.osm_id .== 2001, :state]) == "NSW"

    substations = tables.OSM_SUBSTATION
    @test sort(substations.feature_id) == ["n1004", "r1005", "w1003"]
    ring = only(eachrow(substations[substations.feature_id .== "w1003", :]))
    @test length(ring.ring_lons) == 5
    @test ring.lon ≈ 150.001 && ring.lat ≈ -27.001
    @test ring.substation == "transmission" && ring.state == "QLD"
    node = only(eachrow(substations[substations.feature_id .== "n1004", :]))
    @test isempty(node.ring_lons) && isempty(node.ring_lats)
    @test node.lon == 151.5 && node.lat == -26.5 && node.ref == "NS1"
    relation = only(eachrow(substations[substations.feature_id .== "r1005", :]))
    @test length(relation.ring_lons) == 6
    @test relation.ring_lons[1] == relation.ring_lons[end]
    @test relation.lon ≈ (151.0 + 151.002 + 151.002 + 151.002 + 151.0) / 5
    @test relation.substation == "converter"

    plants = tables.OSM_PLANT
    @test sort(plants.feature_id) == ["n2004", "n2005", "w1006"]
    big = only(eachrow(plants[plants.feature_id .== "w1006", :]))
    @test big.output_mw ≈ 1200.0 && big.source == "coal"
    @test only(plants[plants.feature_id .== "n2004", :output_mw]) ≈ 0.5
    @test ismissing(only(plants[plants.feature_id .== "n2005", :output_mw]))

    types = ingest_column_types(lines, "OSM_LINE")
    @test types["osm_id"] == "BIGINT"
    @test types["node_ids"] == "BIGINT[]"
    @test types["lons"] == "DOUBLE[]" && types["lats"] == "DOUBLE[]"
    @test types["voltage"] == "VARCHAR"
    types = ingest_column_types(substations, "OSM_SUBSTATION")
    @test types["ring_lons"] == "DOUBLE[]" && types["lon"] == "DOUBLE"
    types = ingest_column_types(plants, "OSM_PLANT")
    @test types["output_mw"] == "DOUBLE" && types["source"] == "VARCHAR"

    only_nsw = AEMData._osm_tables(Dict("NSW" => ingest_osm_paths["NSW"]))
    @test only(only_nsw.OSM_LINE[only_nsw.OSM_LINE.osm_id .== 1001, :state]) == "NSW"
end

@testset "GA tables" begin
    tables = AEMData._ga_tables(ingest_ga_paths)
    @test nrow(tables.GA_LINE) == 2
    @test tables.GA_LINE.part == [1, 2]
    @test tables.GA_LINE.ga_guid == ["L-1", "L-1"]
    @test tables.GA_LINE.capacitykv == [275.0, 275.0]
    @test tables.GA_LINE.lons[2] == [150.1, 150.2, 150.3]
    @test tables.GA_LINE.lats[2] == [-27.1, -27.2, -27.3]
    substation = only(eachrow(tables.GA_SUBSTATION))
    @test substation.ga_guid == "S-1" && substation.voltagekv == 330.0
    @test substation.lon == 150.5 && substation.lat == -33.5 && substation.state == "NSW"
    station = only(eachrow(tables.GA_POWERSTATION))
    @test station.generationmw == 1400.5 && station.primaryfueltype == "Coal"

    types = ingest_column_types(tables.GA_LINE, "GA_LINE")
    @test types["part"] == "INTEGER" && types["lons"] == "DOUBLE[]" && types["capacitykv"] == "DOUBLE"

    empty_tables = AEMData._ga_tables(Dict{Int, String}())
    @test nrow(empty_tables.GA_LINE) == 0 && nrow(empty_tables.GA_SUBSTATION) == 0
    @test nrow(empty_tables.GA_POWERSTATION) == 0
    types = ingest_column_types(empty_tables.GA_LINE, "GA_LINE")
    @test types["lons"] == "DOUBLE[]" && types["part"] == "INTEGER"
    @test names(empty_tables.GA_POWERSTATION) ==
        ["ga_guid", "name", "generationtype", "primaryfueltype", "generationmw", "operationalstatus", "state", "lon", "lat"]
end

@testset "OE_FACILITY and metadata build" begin
    mktempdir() do dir
        db = DuckDB.DB()
        conn = DuckDB.connect(db)
        AEMData._write_oe_facility!(conn, dir)
        described = DataFrame(DuckDB.execute(conn, "DESCRIBE OE_FACILITY"))
        @test String.(described.column_name) ==
            ["facility_code", "unit_code", "facility_name", "fueltech", "status", "capacity_mw", "lon", "lat", "osm_way_id", "boundary"]
        @test only(DataFrame(DuckDB.execute(conn, "SELECT count(*) AS n FROM OE_FACILITY")).n) == 0

        parquet = joinpath(dir, "facilities_nem.parquet")
        DuckDB.execute(
            conn,
            """
            COPY (SELECT 'FAC' AS facility_code, 'DUID1' AS code, 'Fac' AS name, 'coal_black' AS fueltech_id,
                         'operating' AS status_id, 100.5 AS capacity_registered, 150.0 AS longitude, -27.0 AS latitude
                  UNION ALL
                  SELECT 'NOCOORD', 'DUID2', 'Nowhere', 'solar_utility', 'operating', 10.0, NULL, NULL)
            TO '$(parquet)' (FORMAT parquet)
            """,
        )
        DuckDB.execute(conn, "DROP TABLE OE_FACILITY")
        AEMData._write_oe_facility!(conn, dir)
        facilities = DataFrame(DuckDB.execute(conn, "SELECT * FROM OE_FACILITY"))
        @test nrow(facilities) == 1
        @test facilities.unit_code == ["DUID1"] && facilities.fueltech == ["coal_black"]
        @test facilities.capacity_mw == [100.5] && facilities.lon == [150.0] && facilities.lat == [-27.0]
        DuckDB.disconnect(conn)
    end
end

@testset "build_grid_cache and populate_grid" begin
    if isdefined(AEMData, :build_network!) && isdefined(AEMData, :build_load_participation!)
        mktempdir() do dir
            config = HiveConfiguration(; hive_location = dir)
            raw = joinpath(dir, "raw_in")
            mkpath(raw)
            for (state, path) in ingest_osm_paths
                cp(path, joinpath(raw, "osm_$(state).json"))
            end
            for (layer, path) in ingest_ga_paths
                cp(path, joinpath(raw, "ga_$(layer).geojson"))
            end
            snapshot = Date(2026, 12, 3)
            path = build_grid_cache(config, raw; snapshot)
            @test path == grid_cache_path(config; snapshot)
            @test grid_snapshots(config) == [snapshot]
            @test isempty(filter(contains(".building-"), readdir(dirname(path))))
            db = grid_cache(config; snapshot)
            tables = DataFrame(DuckDB.execute(db.db, "SELECT upper(table_name) AS t FROM information_schema.tables"))
            @test all(t -> t in tables.t, AustralianElectricityMarketsData.AustralianElectricityMarketsCache.GRID_TABLES)
            metadata = Dict(DataFrame(DuckDB.execute(db.db, "SELECT * FROM GRID_METADATA")) |> d -> zip(d.key, d.value))
            @test metadata["osm_snapshot"] == "2026-12-03T03:00:00Z"
            @test metadata["ga_fetched"] == "true" && metadata["min_voltage_kv"] == "66.0"
            @test occursin("330=1.2", metadata["resistance_scale"]) && occursin("transformer=0.5", metadata["resistance_scale"])
            DBInterface.close!(db.db)

            fetch = (
                overpass = (state, dest) -> cp(ingest_osm_paths[state], dest),
                ga = (layer, dest) -> cp(ingest_ga_paths[layer], dest),
                facilities = dest -> error("offline"),
            )
            populated = @test_logs (:warn, r"OpenElectricity") match_mode = :any populate_grid(
                config; states = ("QLD", "NSW"), fetch, force_new = true
            )
            @test populated == path
            @test isfile(joinpath(dirname(path), "raw", "osm_QLD.json"))
        end
    else
        @test_skip isdefined(AEMData, :build_network!)
    end
end

@testset "postcode areas" begin
    urls = String[]
    feature(i) = """{"type":"Feature","geometry":{"type":"Polygon","coordinates":[[[0,0],[1,0],[1,1],[0,0]]]},"properties":{"poa_code_2021":"$(2000 + i)"}}"""
    fake_get = function (url; kwargs...)
        push!(urls, url)
        count = length(urls) == 1 ? AEMData.POSTCODE_PAGE_SIZE : 2
        body = """{"type":"FeatureCollection","features":[""" * join((feature(i) for i in 1:count), ",") * "]}"
        return (status = 200, body = Vector{UInt8}(body))
    end
    mktempdir() do dir
        dest = AEMData._download_postcodes(joinpath(dir, "postcodes.geojson"); http_get = fake_get)
        @test length(AEMData.JSON3.read(read(dest)).features) == AEMData.POSTCODE_PAGE_SIZE + 2
    end
    @test length(urls) == 2
    @test startswith(urls[1], "https://geo.abs.gov.au/arcgis/rest/services/ASGS2021/POA/MapServer/0/query?where=")
    @test occursin("POA_CODE_2021%20%3E%3D%20%272000%27", urls[1])
    @test occursin("resultOffset=2000", urls[2]) && occursin("f=geojson", urls[1])
    refused = (url; kwargs...) -> (status = 500, body = UInt8[])
    mktempdir() do dir
        @test_throws AEMData.MissingDataError AEMData._download_postcodes(joinpath(dir, "x"); http_get = refused)
    end

    census = "DATAFLOW,SEXP,PCHAR,REGION,REGION_TYPE,STATE,TIME_PERIOD,OBS_VALUE\nABS:C21_G01_POA(1.0.0),3,P_1,2000,POA,1,2021,1500\n"
    asked = String[]
    census_get = (url; kwargs...) -> (push!(asked, url); (status = 200, body = Vector{UInt8}(census)))
    mktempdir() do dir
        dest = AEMData._download_population(joinpath(dir, "population.csv"); http_get = census_get)
        @test read(dest, String) == census
        @test only(asked) == AEMData.POPULATION_URL
        @test AEMData._postcode_population(dest) == Dict("2000" => 1500.0)
        @test isempty(AEMData._postcode_population(joinpath(dir, "absent.csv")))
        @test_throws AEMData.MissingDataError AEMData._download_population(joinpath(dir, "x"); http_get = refused)
        html = (url; kwargs...) -> (status = 200, body = Vector{UInt8}("<html></html>"))
        @test_throws AEMData.MissingDataError AEMData._download_population(joinpath(dir, "y"); http_get = html)
    end

    mktempdir() do dir
        # 2000: a one-degree square. 3000: a square with a hole, plus a second, distant part.
        write(
            joinpath(dir, "postcodes.geojson"),
            """{"type":"FeatureCollection","features":[
            {"type":"Feature","properties":{"POA_CODE_2021":"2000"},"geometry":{"type":"Polygon",
             "coordinates":[[[150,-34],[151,-34],[151,-33],[150,-33],[150,-34]]]}},
            {"type":"Feature","properties":{"POA_CODE_2021":"3000"},"geometry":{"type":"MultiPolygon",
             "coordinates":[[[[144,-38],[145,-38],[145,-37],[144,-37],[144,-38]],
                             [[144.4,-37.6],[144.6,-37.6],[144.6,-37.4],[144.4,-37.4],[144.4,-37.6]]],
                            [[[140,-38],[140.1,-38],[140.1,-37.9],[140,-38]]]]}}]}""",
        )
        db = DuckDB.DB()
        DuckDB.execute(
            db, "CREATE TABLE NETWORK_BUS AS SELECT * FROM (VALUES (1, 150.5, -33.5), (2, 151.05, -33.5), " *
                "(3, 152.5, -33.5), (4, 144.5, -37.5), (5, 144.2, -37.2)) t(bus_id, lon, lat)",
        )
        AEMData.build_postcode_buses!(db, dir)
        areas = DataFrame(DuckDB.execute(db, "SELECT * FROM POSTCODE_AREA ORDER BY postcode"))
        @test areas.postcode == ["2000", "3000"]
        @test all(isnan, areas.population)
        write(
            joinpath(dir, "postcode_population.csv"),
            "DATAFLOW,SEXP,PCHAR,REGION,REGION_TYPE,STATE,TIME_PERIOD,OBS_VALUE\n" *
                "ABS:C21_G01_POA(1.0.0),3,P_1,2000,POA,1,2021,1500\nABS:C21_G01_POA(1.0.0),3,P_1,800,POA,7,2021,9\n",
        )
        AEMData.build_postcode_buses!(db, dir)
        areas = DataFrame(DuckDB.execute(db, "SELECT * FROM POSTCODE_AREA ORDER BY postcode"))
        @test areas.population == [1500.0, 0.0]
        @test isapprox(areas.area_km2[1], 111.2 * 111.2 * cosd(33.5); rtol = 0.02)
        @test isapprox(areas.lon[1], 150.5; atol = 0.01) && isapprox(areas.lat[1], -33.5; atol = 0.01)
        links = DataFrame(DuckDB.execute(db, "SELECT * FROM POSTCODE_BUS ORDER BY postcode, bus_id"))
        @test collect(zip(links.postcode, links.bus_id)) == [("2000", 1), ("2000", 2), ("3000", 4), ("3000", 5)]
        @test links.distance_km[1] == 0.0 && links.distance_km[4] == 0.0
        @test isapprox(links.distance_km[2], 0.05 * 111.2 * cosd(33.5); rtol = 0.02)
        # Bus 4 sits in the hole of 3000: its distance is to the hole's edge, not zero.
        @test isapprox(links.distance_km[3], 0.1 * 111.2 * cosd(37.5); rtol = 0.03)
        # Persons sit at the weighted centre of the places inside the postcode: a town of population
        # 3000 and a village (rank weight 1) in 2000; the city outside 2000 and the untagged node count for nothing.
        write(
            joinpath(dir, "osm_places.json"),
            """{"elements":[
            {"type":"node","lat":-33.2,"lon":150.2,"tags":{"place":"town","population":"3,000"}},
            {"type":"node","lat":-33.8,"lon":150.8,"tags":{"place":"village"}},
            {"type":"node","lat":-33.5,"lon":152.0,"tags":{"place":"city"}},
            {"type":"node","lat":-33.9,"lon":150.1,"tags":{"name":"no place"}}]}""",
        )
        @test length(AEMData._read_places(joinpath(dir, "osm_places.json"))) == 3
        AEMData.build_postcode_buses!(db, dir)
        areas = DataFrame(DuckDB.execute(db, "SELECT * FROM POSTCODE_AREA ORDER BY postcode"))
        @test isapprox(areas.lon[1], (3 * 150.2 + 150.8) / 4; atol = 1.0e-9) && isapprox(areas.lat[1], (3 * -33.2 - 33.8) / 4; atol = 1.0e-9)
        @test isapprox(areas.lon[2], 144.5; atol = 0.2)
        rm(joinpath(dir, "osm_places.json"))

        empty_dir = mktempdir()
        AEMData.build_postcode_buses!(db, empty_dir)
        @test only(DataFrame(DuckDB.execute(db, "SELECT count(*) AS n FROM POSTCODE_BUS")).n) == 0
        described = DataFrame(DuckDB.execute(db, "DESCRIBE POSTCODE_AREA"))
        @test String.(described.column_name) == ["postcode", "lon", "lat", "area_km2", "population"]
        DBInterface.close!(db)
    end
end

@testset "OpenElectricity API facilities and plant boundaries" begin
    # F1 has a point and a boundary, F2 a boundary only, F3 neither.
    answer = """{"version":"4","success":true,"data":[
    {"code":"F1","name":"Farm One","network_id":"NEM","network_region":"NSW1","osm_way_id":"123",
     "location":{"lat":-33.5,"lng":150.5},
     "boundary":{"type":"Polygon","coordinates":[[[150.4,-33.6],[150.6,-33.6],[150.6,-33.4],[150.4,-33.4],[150.4,-33.6]]]},
     "units":[{"code":"U1","fueltech_id":"wind","status_id":"operating","capacity_registered":100.0,"dispatch_type":"GENERATOR"},
              {"code":"U2","fueltech_id":"wind","status_id":"operating","capacity_registered":50.0,"dispatch_type":"GENERATOR"}]},
    {"code":"F2","name":"Farm Two","network_id":"NEM","network_region":"VIC1","osm_way_id":"456",
     "boundary":{"type":"MultiPolygon","coordinates":[[[[144,-38],[144.2,-38],[144.2,-37.8],[144,-37.8],[144,-38]]]]},
     "units":[{"code":"U3","fueltech_id":"solar_utility","status_id":"operating","capacity_registered":20.0,"dispatch_type":"GENERATOR"}]},
    {"code":"F3","name":"Nowhere","network_id":"NEM","network_region":"QLD1",
     "units":[{"code":"U4","fueltech_id":"gas_ocgt","status_id":"operating","dispatch_type":"GENERATOR"}]}]}"""
    requests = []
    fake_get = function (url; headers = [], kwargs...)
        push!(requests, (url, Dict(headers)))
        return (status = 200, body = Vector{UInt8}(answer))
    end
    @test_throws ArgumentError AEMData._download_oe_facilities(joinpath(mktempdir(), "x.json"), " "; http_get = fake_get)
    mktempdir() do dir
        dest = AEMData._download_oe_facilities(joinpath(dir, "oe_facilities.json"), "secret"; http_get = fake_get)
        @test read(dest, String) == answer
        @test requests[1][1] == "https://api.openelectricity.org.au/v4/facilities/?network_id=NEM"
        @test requests[1][2]["Authorization"] == "Bearer secret"

        db = DuckDB.DB()
        conn = DuckDB.connect(db)
        AEMData._write_oe_facility!(conn, dir)
        facilities = DataFrame(DuckDB.execute(conn, "SELECT * FROM OE_FACILITY ORDER BY unit_code"))
        @test facilities.unit_code == ["U1", "U2", "U3"]
        @test facilities.facility_code == ["F1", "F1", "F2"] && facilities.osm_way_id == ["123", "123", "456"]
        @test facilities.lon[1] == 150.5 && facilities.lat[1] == -33.5 && facilities.capacity_mw == [100.0, 50.0, 20.0]
        # F2 has no point: its boundary centroid stands in.
        @test isapprox(facilities.lon[3], 144.1; atol = 1.0e-3) && isapprox(facilities.lat[3], -37.9; atol = 1.0e-3)
        @test occursin("MultiPolygon", facilities.boundary[3])

        DuckDB.execute(
            conn, "CREATE TABLE NETWORK_BUS AS SELECT * FROM (VALUES (1, 150.5, -33.5), (2, 150.65, -33.5), " *
                "(3, 151.5, -33.5), (4, 144.1, -37.9)) t(bus_id, lon, lat)",
        )
        DuckDB.disconnect(conn)
        AEMData.build_facility_buses!(db)
        links = DataFrame(DuckDB.execute(db, "SELECT * FROM FACILITY_BUS ORDER BY facility_code, bus_id"))
        @test collect(zip(links.facility_code, links.bus_id)) == [("F1", 1), ("F1", 2), ("F2", 4)]
        @test links.distance_km[1] == 0.0 && links.distance_km[3] == 0.0
        @test isapprox(links.distance_km[2], 0.05 * 111.2 * cosd(33.5); rtol = 0.02)
        DBInterface.close!(db)
    end

    # populate_grid prefers the API with a key and falls back to the published snapshot.
    mktempdir() do dir
        config = HiveConfiguration(; hive_location = dir)
        published = String[]
        fetch = (
            overpass = (state, dest) -> cp(ingest_osm_paths[state], dest),
            ga = (layer, dest) -> cp(ingest_ga_paths[layer], dest),
            facilities = dest -> (push!(published, dest); error("offline")),
            postcodes = dest -> error("offline"),
            oe_facilities = (dest, key) -> (write(dest, answer); dest),
        )
        path = with_logger(NullLogger()) do
            populate_grid(config; states = ("QLD", "NSW"), fetch, oe_api_key = "secret")
        end
        @test isfile(joinpath(dirname(path), "raw", "oe_facilities.json")) && isempty(published)
        db = grid_cache(config)
        @test only(DataFrame(DuckDB.execute(db.db, "SELECT count(*) AS n FROM OE_FACILITY")).n) == 3
        DBInterface.close!(db.db)
        failing = merge(fetch, (oe_facilities = (dest, key) -> error("401"),))
        @test_logs (:warn, r"OpenElectricity API facilities unavailable") match_mode = :any populate_grid(
            config; states = ("QLD", "NSW"), fetch = failing, oe_api_key = "bad", force_new = true
        )
        @test length(published) == 1
    end
end

@testset "load participation by population and industrial loads" begin
    db = DuckDB.DB()
    DuckDB.execute(
        db, """CREATE TABLE NETWORK_SUBSTATION AS SELECT * FROM (VALUES
        ('a', 'Alpha', 'f1', 150.0, -33.0, 'substation'), ('b', 'Bravo', 'f2', 151.0, -33.0, 'substation'),
        ('w', 'Wind Farm', 'f3', 150.1, -33.0, 'substation'), ('j', NULL, NULL, 150.05, -33.0, 'junction'),
        ('g', 'George Town Substation', 'f4', 147.0, -41.1, 'substation'), ('h', 'Hobart', 'f5', 147.3, -42.9, 'substation'))
        t(substation_id, name, osm_feature_id, lon, lat, kind)""",
    )
    DuckDB.execute(
        db, """CREATE TABLE NETWORK_BUS AS SELECT * FROM (VALUES
        (1, 'a', 330.0, 'NSW1'), (2, 'a', 132.0, 'NSW1'), (3, 'b', 66.0, 'NSW1'), (4, 'w', 132.0, 'NSW1'),
        (5, 'j', 132.0, 'NSW1'), (6, 'g', 220.0, 'TAS1'), (7, 'g', 110.0, 'TAS1'), (8, 'h', 110.0, 'TAS1'),
        (9, 'a', 500.0, 'VIC1')) t(bus_id, substation_id, voltage_kv, region)""",
    )
    DuckDB.execute(db, "CREATE TABLE NETWORK_TRANSFORMER (to_bus INTEGER, rating_mva DOUBLE)")
    DuckDB.execute(
        db, """CREATE TABLE OSM_SUBSTATION AS SELECT * FROM (VALUES
        ('f1', 'transmission'), ('f2', 'zone'), ('f3', 'generation'), ('f4', 'transmission'), ('f5', 'zone'))
        t(feature_id, substation)""",
    )
    DuckDB.execute(
        db, """CREATE TABLE POSTCODE_AREA AS SELECT * FROM (VALUES
        ('2001', 150.08, -33.0, 1.0, 300.0), ('2002', 150.9, -33.0, 1.0, 100.0), ('2003', 150.11, -33.0, 1.0, 0.0),
        ('7000', 147.31, -42.9, 1.0, 200.0), ('7250', 147.0, -41.2, 1.0, 50.0))
        t(postcode, lon, lat, area_km2, population)""",
    )
    AEMData.build_load_participation!(db)
    part = DataFrame(DuckDB.execute(db, "SELECT * FROM LOAD_PARTICIPATION ORDER BY bus_id"))
    weight = Dict(zip(part.bus_id, part.weight))
    method = Dict(zip(part.bus_id, part.method))
    # NSW: the wind farm switchyard is closest to 2001 but serves no load; 2003 has no persons.
    @test sort(collect(keys(weight))) == [2, 3, 6, 7, 8, 9]
    @test weight[2] ≈ 0.75 && weight[3] ≈ 0.25 && method[2] == "population"
    # TAS: Bell Bay's share is at George Town's highest bus; the persons nearest it at its lowest.
    share = 300.0 / AEMData.REGION_MEAN_DEMAND_MW["TAS1"]
    @test method[6] == "industrial" && weight[6] ≈ share
    @test method[7] == "population" && weight[7] ≈ (1 - share) * 50 / 250
    @test weight[8] ≈ (1 - share) * 200 / 250
    # VIC has no persons near its buses: it falls back to an equal share at its lowest voltage.
    @test weight[9] ≈ 1.0 && method[9] == "equal"
    sums = combine(groupby(part, :region), :weight => sum => :total)
    @test all(≈(1.0), sums.total)
    DBInterface.close!(db)
end

@testset "load participation at a transmission substation that steps down to distribution" begin
    db = DuckDB.DB()
    DuckDB.execute(
        db, """CREATE TABLE NETWORK_SUBSTATION AS SELECT * FROM (VALUES
        ('k', 'Karri', 'f1', 141.4, -32.0, 'substation'), ('l', 'Larch', 'f2', 141.5, -32.0, 'substation'),
        ('m', 'Myrtle', 'f3', 143.0, -34.0, 'substation'))
        t(substation_id, name, osm_feature_id, lon, lat, kind)""",
    )
    DuckDB.execute(
        db, """CREATE TABLE NETWORK_BUS AS SELECT * FROM (VALUES
        (1, 'k', 220.0, 'NSW1'), (2, 'l', 220.0, 'NSW1'), (3, 'm', 132.0, 'NSW1')) t(bus_id, substation_id, voltage_kv, region)""",
    )
    DuckDB.execute(db, "CREATE TABLE NETWORK_TRANSFORMER (to_bus INTEGER, rating_mva DOUBLE)")
    DuckDB.execute(
        db, """CREATE TABLE OSM_SUBSTATION AS SELECT * FROM (VALUES
        ('f1', 'transmission', '220000;22000'), ('f2', 'transmission', '220000;33000'), ('f3', 'zone', '132000;11000'))
        t(feature_id, substation, voltage)""",
    )
    DuckDB.execute(
        db, """CREATE TABLE POSTCODE_AREA AS SELECT * FROM (VALUES
        ('2880', 141.49, -32.0, 1.0, 300.0), ('2715', 143.0, -34.0, 1.0, 100.0)) t(postcode, lon, lat, area_km2, population)""",
    )
    AEMData.build_load_participation!(db)
    part = DataFrame(DuckDB.execute(db, "SELECT * FROM LOAD_PARTICIPATION ORDER BY bus_id"))
    # Karri's 22 kV side serves the persons beside Larch, whose 33 kV side is a collector, not distribution.
    @test part.bus_id == [1, 3]
    @test part.weight ≈ [0.75, 0.25]
    DBInterface.close!(db)
end

# A template 5.4 workbook: one subtransmission substation, then zone substations, the last unnamed.
function _rin_test_workbook(path, zones)
    strings = String[]
    sid(s) = (i = findfirst(==(s), strings); isnothing(i) ? (push!(strings, s); length(strings) - 1) : i - 1)
    rows = String[]
    cell(ref, v::AbstractString) = "<c r=\"$ref\" t=\"s\"><v>$(sid(v))</v></c>"
    cell(ref, v::Real) = "<c r=\"$ref\"><v>$v</v></c>"
    r = 10
    addrow(cells...) = (r += 1; push!(rows, "<row r=\"$r\">" * join(cell("$(c[1])$r", c[2]) for c in cells) * "</row>"))
    addrow(("B", "NETWORK LEVEL"), ("C", "SUBSTATION"), ("D", "FORECASTING ELEMENTS"), ("G", "2023-24"))
    block(level, name, mw) = begin
        first = [("D", "Substation Rating"), ("E", "MVA"), ("F", "Non-Coincident"), ("G", 50.0)]
        isnothing(level) || pushfirst!(first, ("B", level))
        isnothing(name) || push!(first, ("C", name))
        addrow(first...)
        addrow(("F", "Coincident"), ("G", 45.0))
        addrow(("D", "Raw Adjusted MD"), ("E", "MW"), ("F", "Non-Coincident"), ("G", mw + 5))
        addrow(("F", "Coincident"), ("G", mw))
    end
    block("SUBTRANSMISSION SUBSTATION", "Bulk & Co", 900.0)
    addrow(("B", "NETWORK LEVEL"), ("C", "SUBSTATION"))
    for (k, (name, mw)) in enumerate(zones)
        block(k == 1 ? "ZONE SUBSTATION" : nothing, name, mw)
    end
    sheet = """<?xml version="1.0"?><worksheet><sheetData>$(join(rows))</sheetData></worksheet>"""
    shared = """<?xml version="1.0"?><sst>""" * join("<si><t>$(replace(s, "&" => "&amp;"))</t></si>" for s in strings) * "</sst>"
    AEMData.ZipWriter(path) do w
        AEMData.zip_writefile(w, "xl/workbook.xml", codeunits("""<workbook><sheets><sheet name="Cover" r:id="rId1"/><sheet name="5.4 MD &amp; utilisation-Spatial" r:id="rId2"/></sheets></workbook>"""))
        AEMData.zip_writefile(w, "xl/_rels/workbook.xml.rels", codeunits("""<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="worksheets/sheet2.xml"/></Relationships>"""))
        AEMData.zip_writefile(w, "xl/sharedStrings.xml", codeunits(shared))
        AEMData.zip_writefile(w, "xl/worksheets/sheet1.xml", codeunits("<worksheet><sheetData/></worksheet>"))
        AEMData.zip_writefile(w, "xl/worksheets/sheet2.xml", codeunits(sheet))
    end
    return path
end

@testset "AER RIN zone substation demand" begin
    mktempdir() do dir
        path = _rin_test_workbook(joinpath(dir, "rin_ausgrid.xlsx"), [("Alpha 132_11kV", 30.0), ("Bravo", 20.0), (nothing, 5.0)])
        cells = AEMData._xlsx_cells(path, "5.4", ("B", "C"))
        @test cells[12]["C"] == "Bulk & Co"
        demand = AEMData._rin_zone_demand(path)
        # The subtransmission substation and the unnamed zone substation are left out.
        @test demand.name == ["Alpha 132_11kV", "Bravo"] && demand.mw == [30.0, 20.0]
        @test AEMData._rin_tokens("Alpha 132_11kV Zone Substation") == Set(["alpha"])

        pages = String[]
        fake = function (url; kwargs...)
            push!(pages, url)
            body = endswith(url, ".xlsx") ? read(path) :
                Vector{UInt8}("""<a href="/system/files/x/Other.xlsx">x</a><a href="/system/files/x/Ausgrid%20Category%20Analysis.xlsx">y</a>""")
            occursin("evoenergy", url) && return (status = 403, body = UInt8[])
            return (status = 200, body)
        end
        out = mktempdir()
        written = @test_logs (:warn, r"evoenergy") match_mode = :any AEMData._download_rin(out; http_get = fake)
        @test length(written) == length(AEMData.RIN_DNSPS) - 1
        @test read(joinpath(out, "rin_ausgrid.xlsx")) == read(path)
        @test "https://www.aer.gov.au/system/files/x/Ausgrid%20Category%20Analysis.xlsx" in pages

        _rin_test_workbook(joinpath(dir, "rin_citipower.xlsx"), [("AP", 40.0), ("ZZ", 10.0)])
        db = DuckDB.DB()
        DuckDB.execute(
            db, """CREATE TABLE OSM_SUBSTATION AS SELECT * FROM (VALUES
            ('f1', 'Alpha Zone Substation', NULL, 'Ausgrid', 'NSW', 151.0, -33.8),
            ('f2', 'Alpha Bravo Zone Substation', NULL, 'Ausgrid', 'NSW', 151.1, -33.8),
            ('f3', 'Bravo Zone Substation', NULL, 'Endeavour', 'NSW', 150.9, -33.7),
            ('f4', 'Albert Park Zone Substation', 'AP', 'CitiPower', 'VIC', 144.95, -37.85),
            ('f5', 'Ap Somewhere', 'AP', 'AusNet', 'VIC', 146.0, -37.0))
            t(feature_id, name, ref, operator, state, lon, lat)""",
        )
        AEMData.build_dnsp_substations!(db, dir)
        zones = DataFrame(DuckDB.execute(db, "SELECT * FROM DNSP_SUBSTATION ORDER BY dnsp, name"))
        located = Dict(zip(zones.name, zones.osm_feature_id))
        # Alpha: the substation holding all its words with the fewest others; Bravo: the only one; AP: own operator.
        @test located["Alpha 132_11kV"] == "f1" && located["Bravo"] == "f3" && located["AP"] == "f4"
        @test located["ZZ"] == "" && isnan(only(zones.lon[zones.name .== "ZZ"]))
        @test Set(zones.region) == Set(["NSW1", "VIC1"])
        AEMData.build_dnsp_substations!(db, mktempdir())
        @test isempty(DataFrame(DuckDB.execute(db, "SELECT * FROM DNSP_SUBSTATION")))
        DBInterface.close!(db)
    end
end

@testset "load participation blends zone substation demand and population" begin
    db = DuckDB.DB()
    DuckDB.execute(
        db, """CREATE TABLE NETWORK_SUBSTATION AS SELECT * FROM (VALUES
        ('a', 'Alpha', 151.0, -33.8, 'substation'), ('b', 'Bravo', 150.0, -33.0, 'substation'))
        t(substation_id, name, lon, lat, kind)""",
    )
    DuckDB.execute(db, "ALTER TABLE NETWORK_SUBSTATION ADD COLUMN osm_feature_id VARCHAR")
    DuckDB.execute(
        db, "CREATE TABLE NETWORK_BUS AS SELECT * FROM (VALUES (1, 'a', 132.0, 'NSW1'), (2, 'b', 66.0, 'NSW1')) " *
            "t(bus_id, substation_id, voltage_kv, region)",
    )
    DuckDB.execute(db, "CREATE TABLE NETWORK_TRANSFORMER (to_bus INTEGER, rating_mva DOUBLE)")
    DuckDB.execute(
        db, "CREATE TABLE POSTCODE_AREA AS SELECT * FROM (VALUES ('2000', 151.0, -33.8, 1.0, 100.0), " *
            "('2800', 150.0, -33.0, 1.0, 300.0)) t(postcode, lon, lat, area_km2, population)",
    )
    # 80 of the 100 reported MW are located, all at Alpha.
    DuckDB.execute(
        db, "CREATE TABLE DNSP_SUBSTATION AS SELECT * FROM (VALUES ('ausgrid', 'NSW1', 'Alpha', 80.0, 'f1', 151.01, -33.8), " *
            "('ausgrid', 'NSW1', 'Lost', 20.0, '', 'NaN'::DOUBLE, 'NaN'::DOUBLE)) t(dnsp, region, name, mw, osm_feature_id, lon, lat)",
    )
    AEMData.build_load_participation!(db)
    part = DataFrame(DuckDB.execute(db, "SELECT * FROM LOAD_PARTICIPATION ORDER BY bus_id"))
    @test part.method == ["dnsp", "population"]
    @test part.weight[1] ≈ 0.8 + 0.2 * 100 / 400
    @test part.weight[2] ≈ 0.2 * 300 / 400
    DBInterface.close!(db)
end
