const _CL_SYS = nemde_test_system()

# With the observed starting output, the closed-loop inputs of an interval are the series nem_system wrote.
@testset "closed-loop inputs equal the written series for the observed state" begin
    sys = _CL_SYS
    AEM_ = AustralianElectricityMarkets
    base = PowerSystems.get_base_power(sys)
    checked = Dict{Symbol, Int}()
    mismatched = Tuple{String, String, DateTime}[]
    for device in AEM_.nem_dispatch_devices(sys)
        observed = AEM_.get_observed_state(device)
        observed.initial_mw isa PowerSystems.IS.StaticTimeSeriesKey || continue
        for key in PowerSystems.get_time_series_keys(device)
            key isa PowerSystems.IS.StaticTimeSeriesKey || continue
            name = key.name
            is_state_dependent_input(name) || continue
            for t in dispatch_intervals(sys)
                initial = only(AEM_._initial_mw_series(device, [t]))
                value = closed_loop_input(device, name, t, initial, base)
                isnothing(value) && continue
                written = only(PowerSystems.get_time_series_values(PowerSystems.SingleTimeSeries, device, name; start_time = t, len = 1))
                all(isapprox.(collect(value), collect(written); atol = 1.0e-12)) || push!(mismatched, (get_name(device), name, t))
                family = AEM_.closed_loop_family(name).kind
                checked[family] = get(checked, family, 0) + 1
            end
        end
    end
    @test isempty(mismatched)
    @test get(checked, :fcas_offer, 0) > 0
    @test get(checked, :fcas_ramping, 0) > 0
    @test get(checked, :ramp, 0) > 0
end

@testset "a different starting output changes a storage ramp rate and an FCAS ramping limit" begin
    sys = _CL_SYS
    AEM_ = AustralianElectricityMarkets
    base = PowerSystems.get_base_power(sys)
    t = first(dispatch_intervals(sys))
    # The FCAS ramping limit is the starting output plus or minus the AGC capability.
    moved = false
    for device in AEM_.nem_dispatch_devices(sys), name in (fcas_ramping_series_name(BidType.RAISEREG), fcas_ramping_series_name(BidType.LOWERREG))
        PowerSystems.has_time_series(device, PowerSystems.SingleTimeSeries, name) || continue
        a = closed_loop_input(device, name, t, 10.0, base)
        b = closed_loop_input(device, name, t, 30.0, base)
        (isnothing(a) || a == b) && continue
        moved = true
        break
    end
    @test moved
    # Storage ramp rate depends on starting output when gen and load bid ramp rates differ (unclamped by SCADA).
    sys_asym = deepcopy(sys)
    battery = first(collect(get_components(EnergyReservoirStorage, sys_asym)))
    grid = PowerSystems.get_time_series_timestamps(PowerSystems.SingleTimeSeries, battery, NEM_SERIES.ramp_up_rate)
    replace_series_and_forecast!(sys_asym, battery, single_series(NEM_TELEMETRY_SERIES.ramp_up_limit, grid, fill(600.0, length(grid))))
    replace_series_and_forecast!(sys_asym, battery, single_series(AEM_.bid_series_name(BidType.ENERGY, :roc_up, AEM_.BidDirection.GEN), grid, fill(2.0, length(grid))))
    replace_series_and_forecast!(sys_asym, battery, single_series(AEM_.bid_series_name(BidType.ENERGY, :roc_down, AEM_.BidDirection.LOAD), grid, fill(6.0, length(grid))))
    ramp_neg = closed_loop_input(battery, NEM_SERIES.ramp_up_rate, t, -40.0, base)
    ramp_pos = closed_loop_input(battery, NEM_SERIES.ramp_up_rate, t, 40.0, base)
    @test ramp_neg ≈ 6.0 / base && ramp_pos ≈ 2.0 / base
end

@testset "closed_loop_unit_state takes the carried mode through AEMO's fast-start pre-processing" begin
    AEM_ = AustralianElectricityMarkets
    base = PowerSystems.get_base_power(_CL_SYS)
    device = get_component(Device, _CL_SYS, "BW04")
    inputs = AEM_.closed_loop_inputs(device, base)
    t = first(dispatch_intervals(_CL_SYS))
    observed = first(AEM_.observed_unit_states(device, [t]))
    @test AEM_.closed_loop_unit_state(inputs, t, 40.0) == NEMUnitState(40.0, observed.dispatch_mode, observed.time_in_mode)
    profile = first(AEM_._fast_start_inputs!(inputs).profiles)
    @test AEM_.is_fast_start(profile)
    @test AEM_.closed_loop_unit_state(inputs, t, 40.0, 3, 1.0) == NEMUnitState(40.0, 3, min(1.0, profile.t3))
    # The time in mode is capped at the length of the mode in the interval's offer.
    @test AEM_.closed_loop_unit_state(inputs, t, 40.0, 4, 999.0) == NEMUnitState(40.0, 4, profile.t4)
    # A unit the previous interval dispatched as a slow-start one enters mode 4.
    @test AEM_.closed_loop_unit_state(inputs, t, 40.0, 0, 0.0) == NEMUnitState(40.0, 4, profile.t4)
    @test AEM_.closed_loop_unit_state(inputs, t, 0.0, 0, 0.0) == NEMUnitState(0.0, 0, 0.0)
end
