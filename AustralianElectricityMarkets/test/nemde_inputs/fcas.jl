# The effective FCAS offers and regulation ramping limits that nem_system writes, read back against the
# raw bid, telemetry and observed series of the mock NEMDE hive. AEMSim is not loaded here.

const _FW_SYS = nemde_test_system(DateTime(2025, 1, 1, 0, 5):Minute(5):DateTime(2025, 1, 1, 0, 35))

# The raw FCAS bid of `device` for `service` on `side`.
function _fw_bid(device, service::BidType, side::OfferSide)
    AEM = AustralianElectricityMarkets
    cost = AEM.nem_offer_cost(device)
    return only(b for b in get_fcas_bids(cost) if b.service == service && AEM._fcas_bid_side(device, b) == side)
end

_fw_written(device, name::String) = get_time_series_values(SingleTimeSeries, device, name; ignore_scaling_factors = true)

# The observed state of `device` at each of `stamps`, its starting output per-unit of `base`, as the writer reads it.
function _fw_states(device, stamps, base)
    AEM = AustralianElectricityMarkets
    return [AEM.NEMUnitState(s.initial_mw / base, s.dispatch_mode, s.time_in_mode) for s in AEM.observed_unit_states(device, stamps)]
end

# The scaled trapeziums and total band widths of `device`'s offer for `service` on the side of `decremental` over `window`.
function _fw_side(window, device, service::BidType, decremental::Bool)
    AEM = AustralianElectricityMarkets
    market = AEM._fcas_market(window, device, service, fcas_bid_direction(device, service))
    side = decremental ? market.load : market.gen
    traps = [AEM._fcas_scaled_trapezium(market, side, t) for t in eachindex(window.stamps)]
    return (; trapeziums = traps, total_width = [sum(AEM._fcas_band_widths(c, window.base)) for c in side.curves])
end

# The UIGF of `device` over `stamps` in MW, or `nothing` for a unit without one.
function _fw_uigf(device, stamps)
    uigf = get_telemetry(device).uigf
    isnothing(uigf) && return nothing
    uigf isa PowerSystems.IS.StaticTimeSeriesKey || return fill(Float64(uigf), length(stamps))
    return PowerSystems.IS.get_time_series_values(device, uigf; start_time = first(stamps), len = length(stamps))
end

@testset "nem_system writes the effective FCAS offers of contingency markets" begin
    AEM = AustralianElectricityMarkets
    sys = _FW_SYS
    base = get_base_power(sys)
    inactive = FCAS_INACTIVE_LIMIT_MW / base
    checked = 0
    # (device, series, interval, field) of every written value that departs from the rule.
    bad = Tuple{String, String, Int, Symbol}[]
    for device in AEM._bidding_devices(sys), bid_type in FCAS_CONTINGENCY_MARKETS, decremental in (false, true)
        name = fcas_effective_series_name(bid_type, decremental)
        has_time_series(device, SingleTimeSeries, name) || continue
        bid = _fw_bid(device, bid_type, offer_side(decremental))
        stamps = get_time_series_timestamps(SingleTimeSeries, device, PowerSystems.IS.get_name(bid.trapezium))
        n = length(stamps)
        written = _fw_written(device, name)
        length(written) == n || push!(bad, (get_name(device), name, 0, :length))
        points = PowerSystems.IS.get_time_series_values(device, bid.trapezium; start_time = first(stamps), len = n)
        max_avail = PowerSystems.IS.get_time_series_values(device, bid.max_avail; start_time = first(stamps), len = n)
        curves = PowerSystems.IS.get_time_series_values(device, bid.offer_curves; start_time = first(stamps), len = n)
        uigf = _fw_uigf(device, stamps)
        for t in 1:n
            entry = written[t]
            if iszero(entry[1])
                # A disabled offer has zero MaxAvail and no bands, and enablement limits at the inactive limit.
                (entry[2] ≈ -inactive && entry[3] ≈ inactive && all(iszero, entry[4:15])) ||
                    push!(bad, (get_name(device), name, t, :disabled))
                continue
            end
            checked += 1
            # The effective trapezium of an enabled contingency offer is the bid's own, in per-unit of the base,
            # except that a semi-scheduled unit's EnablementMax is limited by its UIGF.
            entry[1] * base ≈ max_avail[t] || push!(bad, (get_name(device), name, t, :max_avail))
            entry[2] * base ≈ points[t][1] || push!(bad, (get_name(device), name, t, :enablement_min))
            maximum_enablement = points[t][4]
            if !isnothing(uigf) && !isnan(uigf[t])
                maximum_enablement = min(maximum_enablement, uigf[t])
            end
            entry[3] * base ≈ maximum_enablement || push!(bad, (get_name(device), name, t, :enablement_max))
            # The band widths are the offer curve's quantities in per-unit of the base, zero-padded.
            xs = get_x_coords(curves[t])
            sum(entry[6:15]) * base ≈ last(xs) - first(xs) || push!(bad, (get_name(device), name, t, :band_widths))
        end
    end
    @test isempty(bad)
    @test checked > 0
end

@testset "the written joint ramping limit equals the §6.1 rule on the observed state" begin
    AEM = AustralianElectricityMarkets
    sys = _FW_SYS
    base = get_base_power(sys)
    inactive = FCAS_INACTIVE_LIMIT_MW / base
    active_rows = 0
    inactive_rows = 0
    bad = Tuple{String, String, Int, Symbol}[]
    for device in nem_dispatch_devices(sys), service in (BidType.RAISEREG, BidType.LOWERREG)
        name = fcas_ramping_series_name(service)
        has_time_series(device, SingleTimeSeries, name) || continue
        stamps = get_time_series_timestamps(SingleTimeSeries, device, name)
        window = AEM._fcas_window(device, stamps, Minute(5), base)
        market = AEM._fcas_market(window, device, service, fcas_bid_direction(device, service))
        caps = replace(market.capability, NaN => 0.0)
        states = _fw_states(device, stamps, window.base)
        upper = service == fcas_upper_regulation_service(device)
        sentinel = upper ? inactive : -inactive
        written = [entry[1] for entry in _fw_written(device, name)]
        for i in eachindex(stamps)
            state = states[i]
            # The evaluator's own enablement is the non-state half of the ramping rule.
            isapprox(last(AEM._fcas_values_at(market, i, state))[1], written[i]; rtol = 1.0e-12) ||
                push!(bad, (get_name(device), name, i, :evaluator))
            if AEM.fcas_ramping_active(caps[i], state) && !AEM.fast_start_ramp_exempt(state, window.fast_start[i]) && !(written[i] ≈ sentinel)
                isapprox(AEM.fcas_ramping_limit(caps[i], upper, state), written[i]; rtol = 1.0e-12) ||
                    push!(bad, (get_name(device), name, i, :active))
                active_rows += 1
            else
                written[i] ≈ sentinel || push!(bad, (get_name(device), name, i, :inactive))
                inactive_rows += 1
            end
        end
    end
    @test isempty(bad)
    @test active_rows > 0
    @test inactive_rows > 0
end

@testset "the written FCAS enablement equals the §5 pre-conditions and the stranded rule on the observed state" begin
    AEM = AustralianElectricityMarkets
    sys = _FW_SYS
    # The §5 pre-conditions of one side other than the stranded one, per interval of `window`.
    function preconditions(window, device, service, decremental)
        side = _fw_side(window, device, service, decremental)
        regulation = service in FCAS_REGULATION_MARKETS
        return map(eachindex(side.trapeziums)) do t
            AEM.fcas_preconditions_ok(
                side.trapeziums[t], side.total_width[t], window.energy_gen[t], window.energy_load[t], window.agc_status[t],
                regulation, decremental, device isa PowerSystems.Storage,
            )
        end
    end
    both_sides = 0
    one_side = 0
    mismatched = String[]
    for device in nem_dispatch_devices(sys)
        for service in unique(b.service for b in get_fcas_bids(AEM.nem_offer_cost(device)))
            direction = fcas_bid_direction(device, service)
            direction == FCASBidDirection.NONE && continue
            decremental = direction == FCASBidDirection.DECREMENTAL
            side = direction == FCASBidDirection.DECREMENTAL ? OfferSide.LOAD : OfferSide.GEN
            bid = AEM.fcas_side_bid(device, service, side)
            stamps = get_time_series_timestamps(SingleTimeSeries, device, PowerSystems.IS.get_name(bid.trapezium))
            has_time_series(device, SingleTimeSeries, fcas_effective_series_name(service, decremental)) || continue
            window = AEM._fcas_window(device, stamps, Minute(5), get_base_power(sys))
            states = _fw_states(device, stamps, window.base)
            active(dec) = Bool[entry[1] > 0.0 for entry in _fw_written(device, fcas_effective_series_name(service, dec))]
            if direction == FCASBidDirection.BOTH
                gen_traps = _fw_side(window, device, service, false).trapeziums
                load_traps = _fw_side(window, device, service, true).trapeziums
                gen_ok = preconditions(window, device, service, false)
                load_ok = preconditions(window, device, service, true)
                derived = [
                    AEM.fcas_both_sides_stranded_ok(gen_traps[i], load_traps[i], gen_ok[i], load_ok[i], states[i])
                        for i in eachindex(stamps)
                ]
                [flag[1] for flag in derived] == active(false) && [flag[2] for flag in derived] == active(true) ||
                    push!(mismatched, "$(get_name(device)) $service")
                both_sides += 1
            else
                traps = _fw_side(window, device, service, decremental).trapeziums
                ok = preconditions(window, device, service, decremental)
                derived = [
                    ok[i] && AEM.fcas_state_stranded_ok(traps[i], states[i], device isa PowerSystems.Storage)
                        for i in eachindex(stamps)
                ]
                derived == active(decremental) || push!(mismatched, "$(get_name(device)) $service")
                one_side += 1
            end
        end
    end
    @test isempty(mismatched)
    @test one_side > 0
end

@testset "the FCAS writer refuses a missing bid, a static bid field and a device without telemetry" begin
    AEM = AustralianElectricityMarkets
    sys = _FW_SYS
    # A generator bids its generation side only, so it has no load-side bid.
    generator = first(
        d for d in AEM._bidding_devices(sys)
            if d isa PowerSystems.ThermalStandard && fcas_bid_direction(d, BidType.RAISE6SEC) == FCASBidDirection.INCREMENTAL
    )
    window = AEM._fcas_window(generator, [DateTime(2025, 1, 1, 0, 5)], Minute(5), get_base_power(sys))
    err = (@test_throws ArgumentError AEM._fcas_bid_series(window, generator, BidType.RAISE6SEC, true)).value
    @test occursin("has no FCAS bid for RAISE6SEC on LOAD", err.msg)
    @test occursin(get_name(generator), err.msg)
    @test_throws ArgumentError AEM._values_on_grid(generator, 5.0, [DateTime(2025, 1, 1, 0, 5)]; field = :trapezium)
    # A device with NEM unit data but no telemetry cannot supply its window inputs.
    bare = first(get_components(PowerSystems.ThermalStandard, first(nem_network(aem_connect(HiveConfiguration(hive_location = AEM_TEST_HIVE_DIR, filesystem = "file")); date_range = MOCK_DATE_RANGE))))
    @test_throws ArgumentError AEM._fcas_window(bare, [DateTime(2025, 1, 1, 0, 5)], Minute(5), 100.0)
end

@testset "a curve with more bands than FCAS_BAND_COUNT is refused" begin
    curve = PowerSystems.PiecewiseStepData(collect(0.0:11.0), fill(10.0, 11))
    @test_throws ArgumentError AustralianElectricityMarkets._fcas_band_widths(curve, 100.0)
end

@testset "joint and BDU ramping limits equal the hand-derived mock values" begin
    sys = _FW_SYS
    ramping(name, bid_type) = _fw_written(get_component(PowerSystems.Device, sys, name), fcas_ramping_series_name(bid_type))[1]
    # ER01 (ThermalStandard) RAISEREG at 00:05: InitialMW 45 MW. The AGC ramp rate is the larger of RAMPUPRATE
    # 9 MW/h and 1.0 MW availability times 12, i.e. 12 MW/h. The §6.1 upper form is 45 + 12 * 5/60 = 46 MW;
    # a unit that is not a BDU has no §6.4 limit.
    @test collect(ramping("ER01", BidType.RAISEREG)) ≈ [46.0 / 100, FCAS_INACTIVE_LIMIT_MW / 100] atol = 1.0e-9
    # BW01 (storage) RAISEREG at 00:05: InitialMW 41 MW. The AGC ramp rate is the larger of RAMPUPRATE 5 MW/h
    # and 0.5 MW availability times 12, i.e. 6 MW/h. The §6.1 upper form is 41 + 6 * 5/60 MW; the §6.4 BDU
    # limit is the AGC ramp capability, 6 * 5/60 MW.
    @test collect(ramping("BW01", BidType.RAISEREG)) ≈ [(41 + 6 * 5 / 60) / 100, (6 * 5 / 60) / 100] atol = 1.0e-9
    # ER01 LOWERREG at 00:05: the AGC ramp rate is the larger of RAMPDOWNRATE 8 MW/h and 1.75 MW availability
    # times 12, i.e. 21 MW/h, so the lower form is 45 - 21 * 5/60 = 43.25 MW; not a BDU.
    @test collect(ramping("ER01", BidType.LOWERREG)) ≈ [(45 - 21 * 5 / 60) / 100, FCAS_INACTIVE_LIMIT_MW / 100] atol = 1.0e-9
end

@testset "load regulation preprocessing applies interval AGC status without replacing bids" begin
    db = damaged_cache(
        AEM_TEST_HIVE_DIR, :DISPATCHLOAD,
        "UPDATE input SET RAISEREGENABLEMENTMIN = 0, RAISEREGENABLEMENTMAX = 0, AGCSTATUS = CASE WHEN SETTLEMENTDATE = TIMESTAMP '2025-01-01 00:05:00' THEN 1 ELSE 0 END WHERE DUID = 'ASLOAD1'",
    )
    start = DateTime(2025, 1, 1, 0, 5)
    date_range = start:Minute(5):(start + Minute(10))
    sys, _ = constrained_system(db; date_range)
    attach_demand!(sys, db, date_range; resolution = Minute(5))
    set_market_bids!(sys, db, date_range; resolution = Minute(5))
    attach_dispatch_limits!(sys, db, date_range)
    AustralianElectricityMarkets._set_nemde_inputs!(sys)
    load = get_component(InterruptiblePowerLoad, sys, "ASLOAD1")
    effective = _fw_written(load, fcas_effective_series_name(BidType.RAISEREG, true))
    @test effective[1][1] ≈ 15.0 / get_base_power(sys)
    @test effective[2][1] == 0.0
    max_avail = AustralianElectricityMarkets.bid_series_name(
        BidType.RAISEREG, :max_avail, AustralianElectricityMarkets.BidDirection.LOAD,
    )
    submitted = _fw_written(load, max_avail)
    @test all(m -> m ≈ 15.0, submitted)
end
