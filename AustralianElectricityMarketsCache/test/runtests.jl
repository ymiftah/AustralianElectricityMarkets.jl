using AustralianElectricityMarketsCache
using Aqua
using Test
using Dates
using DataFrames
using DBInterface

const Cache = AustralianElectricityMarketsCache

@testset "Cache infrastructure" begin
    root = mktempdir()
    db = aem_connect(HiveConfiguration(hive_location = root))
    source = get_table(db, :DISPATCHPRICE)
    @test source.path == joinpath(root, "DISPATCHPRICE")
    @test Cache.parse_hive_root(HiveConfiguration(hive_location = "bucket/prefix", filesystem = "s3")) == "s3://bucket/prefix"
    @test Cache.parse_hive_root(HiveConfiguration(hive_location = "bucket/prefix", filesystem = "gs")) == "gs://bucket/prefix"
    @test Cache.parse_hive_root(HiveConfiguration(hive_location = "~/hive")) == joinpath(homedir(), "hive")
end

@testset "a remote hive_location with or without its scheme" begin
    with_scheme = HiveConfiguration(hive_location = "s3://bucket/prefix", filesystem = "s3")
    @test with_scheme == HiveConfiguration(hive_location = "bucket/prefix", filesystem = "s3")
    @test with_scheme.hive_location == "bucket/prefix"
    @test Cache.parse_hive_root(with_scheme) == "s3://bucket/prefix"
    # The scheme alone selects the filesystem.
    gs = HiveConfiguration(hive_location = "gs://bucket/prefix")
    @test gs.filesystem == "gs" && Cache.parse_hive_root(gs) == "gs://bucket/prefix"
    @test !Cache.islocal(gs)
    @test_throws ArgumentError HiveConfiguration(hive_location = "gs://bucket/prefix", filesystem = "s3")
    @test HiveConfiguration(hive_location = "/tmp/hive").filesystem == "file"
end

@testset "close releases the DuckDB connection" begin
    db = aem_connect(HiveConfiguration(hive_location = mktempdir()))
    @test close(db) === nothing
    # DuckDB aborts the process on a query to a closed handle, so closing twice stands in for it.
    @test close(db) === nothing
end

# Parquet stubs under `root/<table>/archive_month=<month>/`; an empty month directory holds none.
function make_partitions(root, table, months; empty_months = String[])
    for month in months
        dir = joinpath(root, table, "archive_month=$month")
        mkpath(dir)
        write(joinpath(dir, "part-0.parquet"), UInt8[])
    end
    for month in empty_months
        mkpath(joinpath(root, table, "archive_month=$month"))
    end
    return
end

@testset "partitions: local listing and date range" begin
    root = mktempdir()
    db = aem_connect(HiveConfiguration(hive_location = root))
    source = get_table(db, :DISPATCHPRICE)
    @test Cache.cached_months(source) == Date[]
    @test Cache.cached_date_range(source) === nothing

    make_partitions(
        root, "DISPATCHPRICE", ["2024-01-01", "2024-03-01"]; empty_months = ["2024-05-01"]
    )
    mkpath(joinpath(root, "DISPATCHPRICE", "not_a_partition"))
    @test Cache.cached_months(source) == [Date(2024, 1, 1), Date(2024, 3, 1)]
    @test Cache.cached_date_range(source) == (Date(2024, 1, 1), Date(2024, 3, 31))
    @test Cache._partition_has_data(joinpath(source.path, "archive_month=2024-03-01"))
    @test !Cache._partition_has_data(joinpath(source.path, "archive_month=2024-05-01"))
end

@testset "partitions: one glob query lists months, parsed from the paths" begin
    root = mktempdir()
    make_partitions(root, "T", ["2023-12-01", "2024-02-01"]; empty_months = ["2024-03-01"])
    write(joinpath(root, "T", "archive_month=2024-02-01", "part-1.parquet"), UInt8[])
    write(joinpath(root, "T", "archive_month=2024-02-01", "notes.txt"), UInt8[])

    conn = Cache.new_duckdb_connection()
    try
        files = Cache._glob_partition_files(conn, joinpath(root, "T"))
        @test length(files) == 3  # two parquet files in February, one in December, no .txt
        @test Cache._months_from_paths(files) == [Date(2023, 12, 1), Date(2024, 2, 1)]
    finally
        DBInterface.close!(conn)
    end

    s3_files = [
        "s3://bucket/T/archive_month=2024-02-01/a.parquet",
        "s3://bucket/T/archive_month=2024-02-01/b.parquet",
        "s3://bucket/T/archive_month=2024-04-01/a.parquet",
        "s3://bucket/T/archive_month=2024-04-01/readme.txt",
    ]
    @test Cache._months_from_paths(s3_files) == [Date(2024, 2, 1), Date(2024, 4, 1)]
end

@testset "sql_quote escapes SQL string literals and glob paths with quotes" begin
    @test Cache.sql_quote("plain/path") == "'plain/path'"
    @test Cache.sql_quote("it's/a'path") == "'it''s/a''path'"
    @test Cache.sql_quote("") == "''"
    @test Cache.sql_quote("'") == "''''"

    root = joinpath(mktempdir(), "o'reilly")
    make_partitions(root, "T", ["2024-01-01"])
    conn = Cache.new_duckdb_connection()
    try
        files = Cache._glob_partition_files(conn, joinpath(root, "T"))
        @test length(files) == 1
        @test Cache._months_from_paths(files) == [Date(2024, 1, 1)]
    finally
        DBInterface.close!(conn)
    end
end

@testset "partitions: a supplied connection is reused, not closed" begin
    root = mktempdir()
    make_partitions(root, "T", ["2024-01-01"])
    conn = Cache.new_duckdb_connection()
    try
        @test Cache._with_connection(c -> c === conn, conn, get_table(aem_connect(HiveConfiguration(hive_location = root)), :DISPATCHPRICE))
        # Still open: a query on it succeeds.
        @test DataFrame(DBInterface.execute(conn, "SELECT 1 AS x")).x == [1]
    finally
        DBInterface.close!(conn)
    end
end

@testset "display: Base.show on open local, closed, and remote AEMDB" begin
    root = mktempdir()
    make_partitions(root, "DISPATCHPRICE", ["2024-01-01", "2024-02-01"])
    db = aem_connect(HiveConfiguration(hive_location = root))
    @test isopen(db)
    compact = sprint(show, db)
    @test occursin("AEMDB(", compact) && occursin("filesystem=\"file\"", compact)

    plain = sprint(show, MIME("text/plain"), db)
    @test occursin("DISPATCHPRICE", plain)
    @test occursin("2024-01-01 … 2024-02-29", plain)

    # Closed AEMDB never queries DuckDB on display.
    close(db)
    @test !isopen(db)
    closed_plain = sprint(show, MIME("text/plain"), db)
    @test occursin("status: closed", closed_plain)
    @test !occursin("DISPATCHPRICE", closed_plain)

    # Remote AEMDB skips synchronous remote glob queries on display.
    remote_db = AEMDB(;
        db = Cache.new_duckdb_connection("file"),
        config = HiveConfiguration(hive_location = "bucket/prefix/", filesystem = "s3"),
    )
    try
        @test get_table(remote_db, :DISPATCHPRICE).path == "s3://bucket/prefix/DISPATCHPRICE"
        remote_plain = sprint(show, MIME("text/plain"), remote_db)
        @test occursin("remote cache", remote_plain)
    finally
        close(remote_db)
    end

    # Windows backslash partition paths parse the same as POSIX paths.
    win_files = ["C:\\cache\\T\\archive_month=2024-03-01\\part-0.parquet"]
    @test Cache._months_from_paths(win_files) == [Date(2024, 3, 1)]
end

@testset "Aqua" begin
    Aqua.test_all(Cache; ambiguities = false, persistent_tasks = false)
end
