# The mock hive carries the pricing run only. Each test copies the rows of one interval (00:10)
# into the physical run with changed values, so 00:05 keeps run 0 alone and 00:10 has both runs.
# A single read must then return run 1 at 00:10 and run 0 at 00:05.

const _PRICING_STAMP = DateTime(2025, 1, 1, 0, 5)
const _PHYSICAL_STAMP = DateTime(2025, 1, 1, 0, 10)
const _RUN_WINDOW = (_PRICING_STAMP, DateTime(2025, 1, 1, 0, 15))

_physical_copy(change) = "INSERT INTO input SELECT * REPLACE (1 AS INTERVENTION, $change) FROM input WHERE SETTLEMENTDATE = TIMESTAMP '2025-01-01 00:10'"

# Asserts that `reader` over the window returns run 0 with intervention 0, and with intervention 1
# the physical values (`value + shift`) at 00:10 and the pricing values at 00:05, with the same keys.
function _check_runs(reader, base_db, db, ids, value, shift)
    cells(df) = Dict(Tuple(row[c] for c in [:SETTLEMENTDATE, ids...]) => row[value] for row in eachrow(df))
    pricing = cells(reader(base_db, _RUN_WINDOW; intervention = 0))
    @test any(c -> c[1] == _PHYSICAL_STAMP, keys(pricing)) && any(c -> c[1] == _PRICING_STAMP, keys(pricing))
    @test cells(reader(db, _RUN_WINDOW; intervention = 0)) == pricing
    physical = cells(reader(db, _RUN_WINDOW; intervention = 1))
    @test Set(keys(physical)) == Set(keys(pricing))
    @test all(physical[cell] ≈ (cell[1] == _PHYSICAL_STAMP ? v + shift : v) for (cell, v) in pricing)
    return
end

@testset "Intervention run is chosen per interval" begin
    hive = joinpath(mktempdir(), "hive")
    cp(AEM_TEST_HIVE_DIR, hive)
    write_mock_interconnector_results(hive)
    base_db = aem_connect(HiveConfiguration(hive_location = hive))
    price_change = "TRY_CAST(RRP AS DOUBLE) + 3.0 AS RRP, TRY_CAST(ROP AS DOUBLE) + 3.0 AS ROP, " *
        "TRY_CAST(RAISEREGRRP AS DOUBLE) + 3.0 AS RAISEREGRRP, TRY_CAST(RAISEREGROP AS DOUBLE) + 3.0 AS RAISEREGROP"

    # (table, physical-run change, reader, key columns, shifted column, shift).
    for (table, change, reader, ids, value, shift) in [
            (:DISPATCHLOAD, "TRY_CAST(INITIALMW AS DOUBLE) + 7.0 AS INITIALMW", read_dispatch_limits, [:DUID], :INITIALMW, 7.0),
            (:DISPATCHLOAD, "TRY_CAST(UIGF AS DOUBLE) + 6.0 AS UIGF", read_uigf, [:DUID], :UIGF, 6.0),
            (:DISPATCHREGIONSUM, "TRY_CAST(TOTALDEMAND AS DOUBLE) + 500.0 AS TOTALDEMAND", read_demand, [:REGIONID], :TOTALDEMAND, 500.0),
            (:DISPATCHPRICE, price_change, read_prices, [:REGIONID], :RRP, 3.0),
            (:DISPATCHCONSTRAINT, "TRY_CAST(RHS AS DOUBLE) + 5.0 AS RHS", read_invoked_constraints, [:GENCONID], :RHS, 5.0),
            (:DISPATCH_FCAS_REQ, "TRY_CAST(MARGINALVALUE AS DOUBLE) + 1.0 AS MARGINALVALUE", read_fcas_requirements, [:REGIONID, :BIDTYPE, :GENCONID], :MARGINALVALUE, 1.0),
            (:DISPATCHINTERCONNECTORRES, "TRY_CAST(METEREDMWFLOW AS DOUBLE) + 4.0 AS METEREDMWFLOW", read_interconnector_limits, [:INTERCONNECTORID], :METEREDMWFLOW, 4.0),
        ]
        db = damaged_cache(hive, table, _physical_copy(change))
        _check_runs(reader, base_db, db, ids, value, shift)
    end

    @testset "read_demand charging rows follow the run of their interval" begin
        # Run 0 charges BW01 by 10 MW at 00:05 and run 1 charges it by 30 MW at 00:10. The run-0
        # charge at 00:05 must still count for intervention 1, which has no run-1 rows there.
        db = damaged_cache(
            AEM_TEST_HIVE_DIR, :DISPATCHLOAD,
            [
                "UPDATE input SET INITIALMW = -10.0 WHERE DUID = 'BW01' AND SETTLEMENTDATE = TIMESTAMP '2025-01-01 00:05'",
                _physical_copy("CASE WHEN DUID = 'BW01' THEN -30.0 ELSE TRY_CAST(INITIALMW AS DOUBLE) END AS INITIALMW"),
            ],
        )
        lossdemand(df) = Dict((row.SETTLEMENTDATE, row.REGIONID) => row.LOSSDEMAND for row in eachrow(df))
        base_loss = lossdemand(read_demand(base_db, _RUN_WINDOW; intervention = 0))
        # The LOSSDEMAND change against the pricing-run cache, where it differs.
        shifts(df) = Dict(k => v - base_loss[k] for (k, v) in lossdemand(df) if !isapprox(v, base_loss[k]))
        pricing = shifts(read_demand(db, _RUN_WINDOW; intervention = 0))
        physical = shifts(read_demand(db, _RUN_WINDOW; intervention = 1))
        @test collect(values(pricing)) ≈ [-10.0]
        @test all(k[1] == _PRICING_STAMP for k in keys(pricing))
        @test [v for (_, v) in sort(collect(physical))] ≈ [-10.0, -30.0]
    end

    @testset "published prices and FCAS prices stay on run 0" begin
        published_db = damaged_cache(hive, :DISPATCHPRICE, _physical_copy(price_change))
        steps = _PRICING_STAMP:Minute(5):_PHYSICAL_STAMP
        published = read_published_interval(published_db, steps; intervention = 1)
        pricing = read_published_interval(base_db, steps)
        @test !isequal(read_fcas_prices(published_db, _RUN_WINDOW; intervention = 1), read_fcas_prices(base_db, _RUN_WINDOW))
        @test isequal(published.prices, pricing.prices)
        @test isequal(published.fcas_prices, pricing.fcas_prices)
    end

    @test_throws ArgumentError read_prices(base_db, _RUN_WINDOW; intervention = 2)
end
