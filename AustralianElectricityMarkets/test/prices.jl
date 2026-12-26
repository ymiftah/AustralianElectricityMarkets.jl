# Published prices of June 2022, when administered pricing, the Market Price Cap and inter-regional price
# scaling applied together. Each case is one interval of AEMO's DISPATCHPRICE and DISPATCHINTERCONNECTORRES:
# `REGIONID => (ROP, RRP)`, the administered regions, and `INTERCONNECTORID => (MWFLOW, MWLOSSES)`.
const _LINK_ENDS_2022 = Dict(
    "NSW1-QLD1" => ("NSW1", "QLD1", 0.53), "N-Q-MNSP1" => ("NSW1", "QLD1", 0.53),
    "VIC1-NSW1" => ("VIC1", "NSW1", 0.34), "V-SA" => ("VIC1", "SA1", 0.66), "V-S-MNSP1" => ("VIC1", "SA1", 0.72),
)
const _PRICE_CASES_2022 = [
    (
        label = "19:05, 12 June: scaling reaches VIC1 through NSW1, and SA1 is left alone",
        prices = Dict(
            "NSW1" => (610.9, 211.85737), "QLD1" => (1000.01, 300.0), "SA1" => (618.73919, 618.73919),
            "TAS1" => (207.23917, 207.23917), "VIC1" => (559.05766, 206.81692),
        ),
        administered = ["QLD1"],
        links = Dict(
            "N-Q-MNSP1" => (-108.24913, 12.43501), "NSW1-QLD1" => (176.51693, 11.32209),
            "V-S-MNSP1" => (108.0, 2.91678), "V-SA" => (295.42889, 14.71991), "VIC1-NSW1" => (671.70909, 16.11143),
        ),
    ),
    (
        label = "18:55, 12 June: the average loss factor of opposed flows is limited to 1.5",
        prices = Dict(
            "NSW1" => (610.9, 200.0), "QLD1" => (9500.0, 300.0), "SA1" => (570.0787, 570.0787),
            "TAS1" => (431.2392, 431.2392), "VIC1" => (515.00764, 187.3609),
        ),
        administered = ["QLD1"],
        links = Dict(
            "N-Q-MNSP1" => (-145.55594, 25.0451), "NSW1-QLD1" => (248.40318, 17.7376),
            "V-S-MNSP1" => (108.0, 2.91678), "V-SA" => (302.32869, 15.48101), "VIC1-NSW1" => (1101.80304, 71.15791),
        ),
    ),
    (
        label = "17:40, 13 June: SA1 sends no net power to VIC1, which receives some from negative losses",
        prices = Dict(
            "NSW1" => (16295.9361, 200.0), "QLD1" => (453000.00251, 300.0), "SA1" => (14893.93045, 130.58531),
            "TAS1" => (420.24, 420.24), "VIC1" => (15100.00021, 195.87796),
        ),
        administered = ["QLD1"],
        links = Dict(
            "N-Q-MNSP1" => (-122.02795, 16.58759), "NSW1-QLD1" => (137.8138, 8.61848),
            "V-S-MNSP1" => (27.0, -0.82008), "V-SA" => (-26.96085, 0.18322), "VIC1-NSW1" => (581.20568, 12.06329),
        ),
    ),
    (
        label = "18:00, 13 June: NSW1 at the Market Price Cap scales VIC1",
        prices = Dict(
            "NSW1" => (425171.9859, 15100.0), "QLD1" => (453000.00334, 300.0), "SA1" => (14628.16096, 14628.16096),
            "TAS1" => (445.43, 445.43), "VIC1" => (15100.00243, 14570.89643),
        ),
        administered = ["QLD1"],
        links = Dict(
            "N-Q-MNSP1" => (-129.83993, 19.20671), "NSW1-QLD1" => (65.01524, 3.6896),
            "V-S-MNSP1" => (18.0, -0.66148), "V-SA" => (-43.0, 0.44846), "VIC1-NSW1" => (802.0, 28.44089),
        ),
    ),
    (
        label = "09:00, 14 June: administered regions are scaled below their own cap",
        prices = Dict(
            "NSW1" => (17236.27902, 300.0), "QLD1" => (15100.00364, 284.59646), "SA1" => (14412.80216, 283.71674),
            "TAS1" => (200.26, 200.26), "VIC1" => (15100.00318, 290.49064),
        ),
        administered = ["NSW1", "QLD1", "SA1", "VIC1"],
        links = Dict(
            "N-Q-MNSP1" => (-57.0, 2.04339), "NSW1-QLD1" => (-811.879, 43.67256),
            "V-S-MNSP1" => (0.0, 0.0), "V-SA" => (-117.22343, 2.75536), "VIC1-NSW1" => (776.48115, 24.88094),
        ),
    ),
]

@testset "published RRP, $(c.label)" for c in _PRICE_CASES_2022
    links = [PriceScalingLink(_LINK_ENDS_2022[id][1:2]..., flow, losses, _LINK_ENDS_2022[id][3]) for (id, (flow, losses)) in c.links]
    rrp = regional_reference_prices(
        Dict(region => rop for (region, (rop, _)) in c.prices), links;
        market_price_cap = 15100.0, administered_regions = c.administered, administered_price_cap = 300.0,
    )
    for (region, (_, published)) in c.prices
        @test rrp[region] ≈ published atol = 1.0e-3
    end
end

@testset "prices within the limits are left as solved, and a floor scales the importing region" begin
    link = PriceScalingLink("A", "B", 100.0, 10.0, 0.0)
    prices(a, b; kwargs...) = regional_reference_prices(Dict("A" => a, "B" => b), [link]; market_price_cap = 20_300.0, kwargs...)
    @test prices(20_300.0, -1000.0) == Dict("A" => 20_300.0, "B" => -1000.0)
    # 100 MW sent and 90 MW received: a factor of 100/90, below and above the limited price.
    @test prices(30_000.0, 25_000.0)["A"] ≈ 20_300.0 * 90 / 100
    @test prices(-1200.0, -1150.0)["B"] == -1000.0
    floored = prices(-700.0, -900.0; administered_regions = ["A"], administered_price_cap = 600.0)
    @test floored["A"] == -600.0
    @test floored["B"] ≈ -600.0 * 100 / 90
    # An uncapped exporter keeps a price already below the scaled cap.
    @test prices(50.0, 30_000.0) == Dict("A" => 50.0, "B" => 20_300.0)
end

@testset "price scaling ends on a meshed network" begin
    ring = [PriceScalingLink(a, b, 100.0, 1.0, 0.5) for (a, b) in (("A", "B"), ("B", "C"), ("C", "A"))]
    rrp = regional_reference_prices(Dict("A" => 9.0e4, "B" => 9.0e4, "C" => 9.0e4), ring; market_price_cap = 1000.0)
    @test all(p -> 900.0 < p <= 1000.0, values(rrp))
end

@testset "administered price cap and FCAS limits" begin
    # The interval ending at midnight on 1 December 2022 belongs to 30 November.
    @test administered_price_cap(DateTime(2022, 12, 1)) == 300.0
    @test administered_price_cap(DateTime(2022, 12, 1, 0, 5)) == 600.0
    @test_throws ArgumentError administered_price_cap(DateTime(2020, 1, 1))
    @test fcas_reference_price(-1.0; market_price_cap = 100.0) == 0.0
    @test fcas_reference_price(150.0; market_price_cap = 100.0) == 100.0
    @test fcas_reference_price(80.0; market_price_cap = 100.0, administered_price_cap = 60.0) == 60.0
    @test fcas_reference_price(150; market_price_cap = 100) === 100.0
    @test regional_reference_prices(Dict(SubString("A") => 200), PriceScalingLink[]; market_price_cap = 100) == Dict("A" => 100.0)
end

@testset "read_administered_periods runs from the first binding cap to the end of the trading day" begin
    # NSW1 energy binds at 00:10 and VIC1 LOWER6SEC at 00:15; both days' other flags are price scaling.
    db = damaged_cache(
        AEM_TEST_HIVE_DIR, :DISPATCHPRICE,
        [
            "UPDATE input SET APCFLAG = 17 WHERE REGIONID = 'NSW1' AND SETTLEMENTDATE = TIMESTAMP '2025-01-01 00:10'",
            "UPDATE input SET APCFLAG = 16 WHERE REGIONID = 'QLD1'",
            "UPDATE input SET LOWER6SECAPCFLAG = 1 WHERE REGIONID = 'VIC1' AND SETTLEMENTDATE = TIMESTAMP '2025-01-01 00:15'",
        ],
    )
    range(from, to) = DateTime(2025, 1, 1, 0, from):Minute(5):DateTime(2025, 1, 1, 0, to)
    periods = read_administered_periods(db, range(5, 25))
    at(minute) = [(r.REGIONID, r.energy, r.fcas) for r in eachrow(periods) if r.SETTLEMENTDATE == DateTime(2025, 1, 1, 0, minute)]
    @test isempty(at(5))
    @test at(10) == [("NSW1", true, true)]
    @test at(15) == at(20) == [("NSW1", true, true), ("VIC1", false, true)]
    # A later range still sees the binding price earlier in its trading day.
    @test read_administered_periods(db, range(20, 25)) == filter(:SETTLEMENTDATE => ==(DateTime(2025, 1, 1, 0, 20)), periods)
    @test isempty(read_administered_periods(aem_connect(HiveConfiguration(hive_location = AEM_TEST_HIVE_DIR)), range(5, 25)))
end
