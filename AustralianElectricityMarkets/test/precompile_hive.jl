using AustralianElectricityMarkets: PRECOMPILE_HIVE

# The partitions of the hive at `root`, as `TABLE/archive_month=...` paths.
_hive_partitions(root) = sort([relpath(dir, root) for (dir, _, files) in walkdir(root) if any(endswith(".parquet"), files)])

# The rows of one partition of `a` missing from the same partition of `b`, counting duplicates.
function _missing_rows(a, b, partition)
    conn = DuckDB.DB()
    try
        source(root) = "read_parquet('$(joinpath(root, partition))/*.parquet')"
        result = DataFrame(DuckDB.execute(conn, "SELECT count(*) AS n FROM (SELECT * FROM $(source(a)) EXCEPT ALL SELECT * FROM $(source(b)))"))
        return only(result.n)
    finally
        DuckDB.close(conn)
    end
end

@testset "the shipped precompile hive matches the mock fixture" begin
    # On failure, regenerate the snapshot with `julia --project=AustralianElectricityMarkets/test scripts/precompile_hive.jl`.
    fixture = nemde_test_hive()
    @test isdir(PRECOMPILE_HIVE)
    partitions = _hive_partitions(fixture)
    @test _hive_partitions(PRECOMPILE_HIVE) == partitions
    for partition in intersect(partitions, _hive_partitions(PRECOMPILE_HIVE))
        @test _missing_rows(fixture, PRECOMPILE_HIVE, partition) == 0
        @test _missing_rows(PRECOMPILE_HIVE, fixture, partition) == 0
    end
end
