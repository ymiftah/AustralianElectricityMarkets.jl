import AustralianElectricityMarkets as AEM
using Dates: DateTime, Minute
const _IS = PowerSystems.IS

function _offer_key(name::String)
    return _IS.StaticTimeSeriesKey(;
        time_series_type = PowerSystems.SingleTimeSeries, name,
        initial_timestamp = DateTime(2025, 1, 1), resolution = Minute(5), length = 12,
        features = Dict{String, Any}(),
    )
end

_curves() = PowerSystems.PiecewiseStepData([0.0, 10.0, 20.0], [5.0, 50.0])

# An energy bid with every optional field set to a static value.
function _static_energy_bid(direction)
    return AEM.NEMEnergyBid(;
        direction, offer_curves = _curves(), max_avail = 100.0, roc_up = 1.5, roc_down = 2.5,
        fixed_load = 3.0, minimum_load = 4.0, fast_start_profile = (t1 = 1.0, t2 = 2.0, t3 = 3.0, t4 = 4.0),
    )
end

# An energy bid with every field held as a time series, and an optional one unset.
function _keyed_energy_bid(direction)
    return AEM.NEMEnergyBid(;
        direction, offer_curves = _offer_key("curves_$direction"), max_avail = _offer_key("max_$direction"),
        roc_up = _offer_key("up_$direction"), roc_down = _offer_key("down_$direction"),
        fixed_load = _offer_key("fixed_$direction"), minimum_load = nothing,
        fast_start_profile = _offer_key("t_$direction"),
    )
end

_static_fcas_bid(service, direction) = AEM.NEMFCASBid(;
    service, direction, offer_curves = _curves(), max_avail = 10.0,
    trapezium = (enablement_min = 0.0, low_breakpoint = 1.0, high_breakpoint = 2.0, enablement_max = 3.0),
)

_keyed_fcas_bid(service, direction) = AEM.NEMFCASBid(;
    service, direction, offer_curves = _offer_key("c_$(service)_$direction"),
    max_avail = _offer_key("m_$(service)_$direction"), trapezium = _offer_key("t_$(service)_$direction"),
)

@testset "NEMOfferCost replaces bids of the same direction" begin
    cost = NEMOfferCost()

    AEM._set_energy_bid!(cost, _static_energy_bid(AEM.BidDirection.GEN))
    AEM._set_energy_bid!(cost, _static_energy_bid(AEM.BidDirection.GEN))
    @test length(get_energy_bids(cost)) == 1
    AEM._set_energy_bid!(cost, _static_energy_bid(AEM.BidDirection.LOAD))
    @test length(get_energy_bids(cost)) == 2

    AEM._set_fcas_bid!(cost, _static_fcas_bid(BidType.RAISE6SEC, AEM.BidDirection.GEN))
    AEM._set_fcas_bid!(cost, _static_fcas_bid(BidType.RAISE6SEC, AEM.BidDirection.GEN))
    @test length(get_fcas_bids(cost)) == 1
    AEM._set_fcas_bid!(cost, _static_fcas_bid(BidType.RAISE6SEC, AEM.BidDirection.LOAD))
    AEM._set_fcas_bid!(cost, _static_fcas_bid(BidType.LOWER6SEC, AEM.BidDirection.BIDIRECTIONAL))
    @test length(get_fcas_bids(cost)) == 3
end

@testset "bid_value returns the static value, or the window in the static type" begin
    @test AEM.bid_value(nothing, _static_energy_bid(AEM.BidDirection.GEN), :max_avail, DateTime(2025), 3) == 100.0
    @test isnothing(AEM.bid_value(nothing, _keyed_energy_bid(AEM.BidDirection.GEN), :minimum_load, DateTime(2025), 3))
end

@testset "NEMOfferCost serializes static and key-backed bids" begin
    cost = NEMOfferCost(;
        energy = [_static_energy_bid(AEM.BidDirection.GEN), _keyed_energy_bid(AEM.BidDirection.LOAD)],
        fcas = [_static_fcas_bid(BidType.RAISE6SEC, AEM.BidDirection.LOAD), _keyed_fcas_bid(BidType.LOWER6SEC, AEM.BidDirection.GEN)],
    )
    restored = _IS.deserialize(NEMOfferCost, _IS.serialize(cost))
    @test restored == cost
end

@testset "$(nameof(typeof(priced))) band_prices compare by value and round-trip as a ten-tuple" for (bid, priced) in (
        _static_energy_bid(AEM.BidDirection.GEN) => AEM.NEMEnergyBid(;
            direction = AEM.BidDirection.GEN, offer_curves = _curves(), max_avail = 100.0, roc_up = 1.5, roc_down = 2.5,
            fixed_load = 3.0, minimum_load = 4.0, fast_start_profile = (t1 = 1.0, t2 = 2.0, t3 = 3.0, t4 = 4.0),
            band_prices = (5.0, 50.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0),
        ),
        _static_fcas_bid(BidType.RAISE6SEC, AEM.BidDirection.GEN) => AEM.NEMFCASBid(;
            service = BidType.RAISE6SEC, direction = AEM.BidDirection.GEN, offer_curves = _curves(), max_avail = 10.0,
            trapezium = (enablement_min = 0.0, low_breakpoint = 1.0, high_breakpoint = 2.0, enablement_max = 3.0),
            band_prices = (5.0, 12.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0),
        ),
    )
    @test priced != bid && hash(priced) != hash(bid)
    restored = _IS.deserialize(typeof(priced), _IS.serialize(priced))
    @test restored == priced
    @test hash(restored) == hash(priced)
    @test restored.band_prices isa NTuple{10, Float64}
end

@testset "keyed NEM parameters satisfy equality-implies-hash with distinct Dict features" begin
    k1 = _IS.StaticTimeSeriesKey(SingleTimeSeries, "max_avail", DateTime(2025, 1, 1), Minute(5), 2, Dict{String, Any}("a" => 1))
    k2 = _IS.StaticTimeSeriesKey(SingleTimeSeries, "max_avail", DateTime(2025, 1, 1), Minute(5), 2, Dict{String, Any}("a" => 1))
    @test k1.features !== k2.features
    b1 = AEM.NEMEnergyBid(; direction = AEM.BidDirection.GEN, offer_curves = k1, max_avail = k1, roc_up = 1.0, roc_down = 1.0)
    b2 = AEM.NEMEnergyBid(; direction = AEM.BidDirection.GEN, offer_curves = k2, max_avail = k2, roc_up = 1.0, roc_down = 1.0)
    @test b1 == b2
    @test hash(b1) == hash(b2)
    s1 = AEM.NEMObservedState(; initial_mw = k1, dispatch_mode = 0)
    s2 = AEM.NEMObservedState(; initial_mw = k2, dispatch_mode = 0)
    @test s1 == s2
    @test hash(s1) == hash(s2)
end

@testset "energy_bid finds the bid of a side and is nothing without an offer" begin
    cost = AEM.NEMOfferCost(; energy = [_static_energy_bid(AEM.BidDirection.GEN)])
    @test AEM.energy_bid(cost, AEM.OfferSide.GEN) === only(AEM.get_energy_bids(cost))
    @test isnothing(AEM.energy_bid(cost, AEM.OfferSide.LOAD))
    @test isnothing(AEM.energy_bid(nothing, AEM.OfferSide.GEN))
end
