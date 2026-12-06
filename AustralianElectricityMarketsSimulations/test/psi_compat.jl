# A NEM dispatch template without tie-breaks, for the energy offer guards.
function _guard_template(sys)
    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true))
    set_nem_dispatch_models!(template, sys; tie_breaks = false)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    return template
end

@testset "energy offer guards: FCAS-only units have no energy bands, one-sided storage offers throw" begin
    # Removes the named device's energy offers on `sides` (their series and bids) before the fixture
    # transforms its series. The removed bid's MAXAVAIL series stays attached but is no longer read.
    without(device_type, name, sides) = (sys, _) -> begin
        device = PSY.get_component(device_type, sys, name)
        bids = AustralianElectricityMarkets.get_energy_bids(AustralianElectricityMarkets.nem_offer_cost(device))
        for side in sides
            name_offer = AustralianElectricityMarkets.energy_offer_series_name(side)
            PSY.has_time_series(device, PSY.SingleTimeSeries, name_offer) &&
                PSY.remove_time_series!(sys, PSY.SingleTimeSeries, device, name_offer)
            filter!(b -> AustralianElectricityMarkets._energy_offer_side(b.direction) != side, bids)
        end
        return
    end
    toy(; loads = Pair{String, Any}[], mutate! = nothing) = nem_toy_system(
        [TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 0.0, ramp_up = 100.0)],
        50.0;
        batteries = [TOY_BATTERY => toy_battery(50.0, 10.0, 50.0, 1.0; initial = 0.0, ramp_up = 100.0)],
        loads = loads, mutate! = mutate!,
    )
    # (a) A battery with no energy offers builds.
    sys = toy(; mutate! = without(EnergyReservoirStorage, TOY_BATTERY, (OfferSide.GEN, OfferSide.LOAD)))
    model = toy_model(sys; template = _guard_template(sys))
    status, log = _toy_build_log(model)
    @test status == PSI.ModelBuildStatus.BUILT

    # (b) A battery with a GEN offer and no LOAD offer fails the build instead of charging for free.
    sys = toy(; mutate! = without(EnergyReservoirStorage, TOY_BATTERY, (OfferSide.LOAD,)))
    status, log = _toy_build_log(toy_model(sys; template = _guard_template(sys)))
    @test status == PSI.ModelBuildStatus.FAILED
    @test occursin("$TOY_BATTERY: the device has an energy offer on the other side but no LOAD energy offer series", log)

    # (c) A scheduled load with no energy offer builds.
    sys = toy(;
        loads = [TOY_LOAD_SERVICE_ONLY => toy_load(50.0, 30.0; initial = 0.0, ramp_up = 100.0)],
        mutate! = without(InterruptiblePowerLoad, TOY_LOAD_SERVICE_ONLY, (OfferSide.LOAD,)),
    )
    model = toy_model(sys; template = _guard_template(sys))
    status, _ = _toy_build_log(model)
    @test status == PSI.ModelBuildStatus.BUILT
end

@testset "padded energy bands never clear" begin
    # A one-band unit beside a three-band one: its two padded bands have zero width and price.
    sys = nem_toy_system(
        [
            TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 0.0, ramp_up = 100.0),
            TOY_EXPENSIVE => toy_unit(100.0, [(20.0, 30.0), (20.0, 40.0), (20.0, 50.0)]; initial = 0.0, ramp_up = 100.0),
        ],
        130.0,
    )
    out = solve_toy(sys)
    @test out.dispatch_mw[TOY_EXPENSIVE] ≈ 30.0 atol = 1.0e-6
    bands = PSI.get_variable(out.container, EnergyOfferBandVariable(), ThermalStandard, "gen")
    base_power = PSY.get_base_power(sys)
    cleared(name, b) = PSI.JuMP.value(bands[name, string(b), 1]) * base_power
    @test [cleared(TOY_CHEAP, b) for b in 1:3] ≈ [100.0, 0.0, 0.0] atol = 1.0e-6
end

@testset "a battery with its LOAD price below its GEN price does not circulate" begin
    sys = nem_toy_system(
        [TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 0.0, ramp_up = 100.0)],
        50.0;
        batteries = [TOY_BATTERY => toy_battery(50.0, 30.0, 50.0, 20.0; initial = 0.0, ramp_up = 100.0)],
    )
    out = solve_toy(sys)
    @test out.battery_out_mw[TOY_BATTERY] * out.battery_in_mw[TOY_BATTERY] ≈ 0.0 atol = 1.0e-6
end

@testset "an energy offer on a side the device type does not bid fails the build" begin
    offer = (sys, stamps) -> PSY.PiecewiseStepData([0.0, 10.0], [5.0])
    function stray(device_type, name, side, series)
        return (sys, stamps) -> begin
            device = PSY.get_component(device_type, sys, name)
            AustralianElectricityMarkets.replace_single_series!(
                sys, device,
                AustralianElectricityMarkets.single_series(series, TOY_START, fill(offer(sys, stamps), length(stamps)), TOY_RESOLUTION),
            )
            return
        end
    end
    toy(mutate!) = nem_toy_system(
        [TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 0.0, ramp_up = 100.0)], 50.0;
        loads = [TOY_LOAD_SERVICE_ONLY => toy_load(50.0, 30.0; initial = 0.0, ramp_up = 100.0)], mutate!,
    )
    sys = toy(stray(ThermalStandard, TOY_CHEAP, OfferSide.LOAD, "energy_offer_decremental"))
    status, log = _toy_build_log(toy_model(sys; template = _guard_template(sys)))
    @test status == PSI.ModelBuildStatus.FAILED
    @test occursin("$TOY_CHEAP: the device carries an unpriced LOAD energy offer series", log)

    sys = toy(stray(InterruptiblePowerLoad, TOY_LOAD_SERVICE_ONLY, OfferSide.GEN, "energy_offer"))
    status, log = _toy_build_log(toy_model(sys; template = _guard_template(sys)))
    @test status == PSI.ModelBuildStatus.FAILED
    @test occursin("$TOY_LOAD_SERVICE_ONLY: the device carries an unpriced GEN energy offer series", log)
end

@testset "the parameter container shim stores NEM float parameters as Float64 and applies coefficient targets after a value update" begin
    sig(T) = Tuple{
        PSI.OptimizationContainer, PSI.ParameterKey{T, ThermalStandard}, PSI.TimeSeriesAttributes{PSY.SingleTimeSeries},
        Vector{String}, Vector{String}, Tuple{}, UnitRange{Int},
    }
    @test parentmodule(which(PSI._add_param_container!, sig(TieBreakScaleParameter))) === AEMS
    # Two tied first bands, so the tie-break scale parameter has rows for both units.
    sys = nem_toy_system(
        [
            TOY_CHEAP => toy_unit(100.0, [(60.0, 20.0), (0.0, 15_000.0)]; initial = 30.0, ramp_up = 100.0),
            TOY_EXPENSIVE => toy_unit(100.0, [(40.0, 20.0), (0.0, 15_000.0)]; initial = 30.0, ramp_up = 100.0),
        ],
        50.0,
    )
    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true))
    set_nem_dispatch_models!(template, sys)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    model = toy_model(sys; template)
    PSI.get_optimization_container(model).built_for_recurrent_solves = true
    PSI.build!(model; output_dir = mktempdir())
    container = PSI.get_optimization_container(model)
    widths = PSI.get_parameter(container, PSI.ParameterKey(EnergyBandWidthParameter, ThermalStandard, "gen"))
    @test eltype(PSI.get_parameter_array(widths)) == PSI.JuMP.VariableRef
    key = PSI.ParameterKey(TieBreakScaleParameter, ThermalStandard, AEMS._tie_break_meta(1, false))
    param_container = PSI.get_parameter(container, key)
    @test eltype(PSI.get_parameter_array(param_container)) == Float64
    tg = first(AEMS._targets(TieBreakScaleParameter, container, key))
    param = PSI.get_parameter_array_data(param_container)
    mult = PSI.get_multiplier_array_data(param_container)
    param[tg.param_row, tg.time_step] *= 2
    AEMS._apply_targets!(container, key)
    @test PSI.JuMP.normalized_coefficient(tg.constraint, tg.variable) ≈
        tg.scale * param[tg.param_row, tg.time_step] * mult[tg.multiplier_row, tg.time_step]
end
