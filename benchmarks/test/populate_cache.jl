isdefined(@__MODULE__, :CachePopulation) || include(joinpath(@__DIR__, "..", "runner", "populate_cache.jl"))
using .CachePopulation

@testset "the download plan covers the period and skips tables AEMO does not publish in it" begin
    months(plan) = Dict(plan)
    regulated = months(cache_plan(Date(2026, 10, 1), Date(2026, 11, 29)))
    @test regulated[:DISPATCHLOAD] == [Date(2026, 10), Date(2026, 11)]
    @test regulated[:GENCONDATA] == Date(2009, 7):Month(1):Date(2026, 11)
    retired = (:DISPATCH_FCAS_REQ, :MNSP_DAYOFFER, :MNSP_BIDOFFERPERIOD, :DISPATCH_MNSPBIDTRK)
    @test issetequal(keys(regulated), setdiff(table_requirements(NEMDEConfiguration()), retired))

    # The trading day of 30 November ends on 1 December.
    @test last(months(cache_plan(Date(2026, 11, 30), Date(2026, 11, 30)))[:DISPATCHLOAD]) == Date(2026, 12)

    mnsp = months(cache_plan(Date(2025, 5, 1), Date(2025, 5, 2)))
    @test mnsp[:MNSP_DAYOFFER] == [Date(2025, 4), Date(2025, 5)]
    @test mnsp[:DISPATCH_FCAS_REQ] == [Date(2025, 5)]
    @test !haskey(mnsp, :DISPATCH_FCAS_REQ_CONSTRAINT)
    @test_throws ArgumentError cache_plan(Date(2026, 11, 2), Date(2026, 11, 1))
end

@testset "only uncached months are pending" begin
    # Partition folders as `populate` names them.
    hive = mktempdir()
    for table in ("DISPATCHLOAD", "DISPATCHPRICE")
        touch(joinpath(mkpath(joinpath(hive, table, "archive_month=2025-01-01")), "data_0.parquet"))
    end
    db = aem_connect(HiveConfiguration(hive_location = hive, filesystem = "file"))
    plan = [:DISPATCHLOAD => [Date(2025, 1), Date(2025, 2)], :DISPATCHPRICE => [Date(2025, 1)]]
    @test uncached_months(db, plan) == [:DISPATCHLOAD => [Date(2025, 2)]]
    # A fully cached plan downloads nothing, so check it is one before running it.
    cached = plan[2:2]
    @test isempty(uncached_months(db, cached)) && isempty(populate_plan!(db, cached))
    @test uncached_months(db, Pair{Symbol, Vector{Date}}[]) isa Vector{Pair{Symbol, Vector{Date}}}
end

@testset "the download command validates its options" begin
    for args in (
            String[], ["--first", "2026-10-01"], ["--first", "x", "--last", "2026-10-01"], ["--unknown", "x"], ["--first"],
            ["--first", "2026-10-01", "--last", "2026-10-02", "--dry-run", "maybe"],
        )
        @test_throws ArgumentError CachePopulation.main(args)
    end
end
