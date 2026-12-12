# The forecast windows of a NEMDE System, its dispatch intervals, and the date-range rules of `nem_system`.
# Runs on the mock NEMDE hive; the rule `_check_nemde_range` is also called on bare ranges.


@testset "dispatch_intervals and the forecast windows of a NEMDE System" begin
    db = nemde_test_db()
    t = DateTime(2025, 1, 1, 0, 5)
    sys = nemde_test_system()
    @test dispatch_intervals(sys) == collect(t:Minute(5):(t + Minute(15)))
    @test_throws ArgumentError nem_system(db, NEMDEConfiguration(); date_range = t:Minute(5):t)
    @test_throws ArgumentError dispatch_intervals(PowerSystems.System(100.0))

    single = nem_system(db, NEMDEConfiguration(); date_range = t:Minute(5):(t + Minute(5)))
    @test dispatch_intervals(single) == [t]

    directory = mktempdir()
    try
        on_disk = nem_system(
            db, NEMDEConfiguration(); date_range = t:Minute(5):(t + Minute(15)),
            time_series_in_memory = false, time_series_directory = directory,
        )
        @test dispatch_intervals(on_disk) == collect(t:Minute(5):(t + Minute(10)))
    finally
        rm(directory; recursive = true, force = true)
    end
end

@testset "the run date-range rules" begin
    check = AustralianElectricityMarkets._check_nemde_range
    day(a, b) = a:Minute(5):(b + Minute(5))

    @test check(day(DateTime(2026, 6, 4, 4, 5), DateTime(2026, 6, 5, 4, 0))) === nothing      # exclusive end stamp at 04:05
    @test_throws ArgumentError check(day(DateTime(2026, 6, 4, 4, 0), DateTime(2026, 6, 4, 4, 5)))   # crosses trading day
    @test check(day(DateTime(2026, 6, 30, 4, 5), DateTime(2026, 7, 1, 0, 0))) === nothing
    @test_throws ArgumentError check(day(DateTime(2026, 6, 30, 23, 55), DateTime(2026, 7, 1, 0, 5))) # crosses financial year

    @test check(DateTime(2026, 6, 4, 4, 5):Minute(5):DateTime(2026, 6, 4, 4, 10)) === nothing      # two stamps, one interval
    @test_throws ArgumentError check(DateTime(2026, 6, 4, 4, 5):Minute(5):DateTime(2026, 6, 4, 4, 5)) # one stamp
    @test_throws ArgumentError check(DateTime(2026, 6, 4, 4, 5):Minute(10):DateTime(2026, 6, 4, 4, 25)) # not five minutes
end
