# A NEM dispatch template without tie-breaks, for the energy offer guards.
function _guard_template(sys)
    template = PSI.ProblemTemplate(PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true))
    set_nem_dispatch_models!(template, sys; tie_breaks = false)
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    return template
end

@testset "per-step update methods only for the closed-loop model and the shared/float containers" begin
    # An open-loop run keeps PowerSimulations' own per-step updates; only a closed-loop model recomputes state inputs.
    # The shared generic constraint containers and the coefficient/bound/upper-bound parameters have their own container update.
    @test all(methods(PSI.update_container_parameter_values!)) do m
        s = string(m.sig)
        parentmodule(m) !== AEMS || occursin("GenericConstraint", s) || occursin("AbstractNEMFloatTimeSeriesParameter", s)
    end
    @test !any(m -> parentmodule(m) === AEMS, methods(PSI._update_parameter_values!))
    ours = [m for m in methods(PSI.update_parameter_values!) if parentmodule(m) === AEMS]
    @test !isempty(ours) && all(m -> occursin("NEMClosedLoopDispatchProblem", string(m.sig)), ours)
    # Closed-loop initial conditions match PSI's rebuild_model=true Float64 container type.
    @test Vector{Union{PSI.InitialCondition{NEMInitialPower, Float64}, PSI.InitialCondition{NEMInitialPower, Nothing}}} <: AEMS._NEMInitialPowerICs
    @test Vector{Union{PSI.InitialCondition{NEMInitialFlow, Float64}, PSI.InitialCondition{NEMInitialFlow, Nothing}}} <: AEMS._NEMInitialFlowICs
end

@testset "PowerSimulations resolves the area-balance dual to an Area-keyed container" begin
    # `hasmethod` can't tell the two apart: a generic `NetworkModel{T} where T<:PM.AbstractPowerModel` method also
    # matches `AreaBalancePowerModel` and resolves to a bus-keyed container, so check which method dispatch selects.
    m1 = which(
        PSI.add_constraint_dual!,
        Tuple{PSI.OptimizationContainer, PSY.System, PSI.NetworkModel{PSI.AreaBalancePowerModel}},
    )
    @test occursin("AreaBalancePowerModel", string(m1.sig))

    m2 = which(
        PSI.assign_dual_variable!,
        Tuple{
            PSI.OptimizationContainer,
            Type{PSI.CopperPlateBalanceConstraint},
            PSY.System,
            PSI.NetworkModel{PSI.AreaBalancePowerModel},
        },
    )
    @test occursin("AreaBalancePowerModel", string(m2.sig))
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
    @test parentmodule(which(PSI._add_param_container!, sig(EnergyBandWidthParameter))) === AEMS
    @test parentmodule(which(PSI._add_param_container!, sig(InitialPowerTimeSeriesParameter))) === PSI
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
    initial_power = PSI.get_parameter(container, PSI.ParameterKey(InitialPowerTimeSeriesParameter, ThermalStandard))
    @test eltype(PSI.get_parameter_array(initial_power)) == PSI.JuMP.VariableRef
    widths_key = PSI.ParameterKey(EnergyBandWidthParameter, ThermalStandard, "gen")
    widths = PSI.get_parameter(container, widths_key)
    @test eltype(PSI.get_parameter_array(widths)) == Float64
    ub_tg = first(AEMS._targets(EnergyBandWidthParameter, container, widths_key))
    w_param = PSI.get_parameter_array_data(widths)
    w_mult = PSI.get_multiplier_array_data(widths)
    w_param[ub_tg.param_row, ub_tg.additional_index, ub_tg.time_step] *= 0.5
    AEMS._apply_targets!(container, widths_key)
    @test PSI.JuMP.upper_bound(ub_tg.variable) ≈
        ub_tg.scale * w_param[ub_tg.param_row, ub_tg.additional_index, ub_tg.time_step] *
        w_mult[ub_tg.multiplier_row, ub_tg.additional_index, ub_tg.time_step]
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
@testset "a NEM dispatch model has no primal starts or numerical-bounds check, and its JSON export is written" begin
    units = [
        TOY_CHEAP => toy_unit(100.0, [(100.0, 20.0)]; initial = 50.0, ramp_up = 100.0),
        TOY_EXPENSIVE => toy_unit(100.0, [(100.0, 80.0)]; initial = 0.0, ramp_up = 100.0),
    ]
    sys = nem_toy_system(
        units, 100.0;
        mutate! = function (s, stamps)
            add_toy_generic_constraint!(s, stamps, TOY_CHEAP, 60.0; name = "N_TOY_INVOKED")
            add_toy_generic_constraint!(s, stamps, TOY_CHEAP, 70.0; invoked = 0.0, name = "N_TOY_FREE")
            return
        end,
    )
    build(; kwargs...) = PSI.DecisionModel(
        AEMS.NEMDispatchProblem, problem_template(sys), sys; optimizer = HiGHS.Optimizer, initial_time = TOY_START, kwargs...,
    )
    err = _caught(() -> build(; check_numerical_bounds = true))
    @test err isa ArgumentError && occursin("check_numerical_bounds", err.msg)
    @test PSI.get_warm_start(PSI.get_settings(build(; warm_start = true)))

    # An unbuilt model has no output directory to serialize into.
    @test_throws ArgumentError PSI.serialize_optimization_model(build())

    model = build(; export_optimization_model = PSI.OptimizationModelExportFormat.MOF)
    settings = PSI.get_settings(model)
    @test !PSI.get_warm_start(settings) && !PSI.get_check_numerical_bounds(settings)
    output_dir = mktempdir()
    @test PSI.build!(model; output_dir) == PSI.ModelBuildStatus.BUILT
    # The solve writes the per-step export and the model file, which the JSON writer refuses for an infinite bound.
    @test PSI.solve!(model) == PSI.RunStatus.SUCCESSFULLY_FINALIZED
    exported = only(readdir(joinpath(output_dir, "optimization_model_exports"); join = true))
    for path in (exported, joinpath(output_dir, "jump_model.json"))
        @test occursin("LessThan", read(path, String))
    end
    # The method with a format writes the same JSON, and leaves the other formats to PowerSimulations.
    json = joinpath(output_dir, "by_format.json")
    PSI.serialize_optimization_model(model, json, PSI.OptimizationModelExportFormat.MOF)
    @test read(json, String) == read(joinpath(output_dir, "jump_model.json"), String)
    lp = joinpath(output_dir, "by_format.lp")
    PSI.serialize_optimization_model(model, lp, PSI.OptimizationModelExportFormat.LP)
    PSI.wait_for_serialization!(model)
    @test startswith(lowercase(read(lp, String)), "minimize")
end

@testset "the internals copied from PowerSimulations are those of the version they were checked against" begin
    # `psi_compat.jl` and `problems/solve.jl` copy and call private PowerSimulations code. Re-check both, then move this.
    @test pkgversion(PSI) == v"0.38.5"
end

@testset "integer variables relaxed and fixed by a failed pricing run are restored" begin
    jump_model = PSI.JuMP.Model()
    PSI.JuMP.@variable(jump_model, plain, Bin)
    PSI.JuMP.@variable(jump_model, 0 <= bounded <= 1, Bin)
    PSI.JuMP.@variable(jump_model, 2 <= count <= 7, Int)
    PSI.JuMP.@variable(jump_model, pinned, Bin)
    PSI.JuMP.fix(pinned, 1.0)
    PSI.JuMP.@variable(jump_model, 0 <= continuous <= 5)
    integers = AEMS._integer_variables(jump_model)
    @test Set(i.variable for i in integers) == Set([plain, bounded, count, pinned])
    @test !AEMS._restore_integers!(integers)

    # What PowerSimulations leaves behind when the linear program of its pricing run fails.
    PSI.JuMP.unset_binary.([plain, bounded, pinned])
    PSI.JuMP.unset_integer(count)
    PSI.JuMP.fix.([plain, bounded, count, pinned], [1.0, 0.0, 3.0, 1.0]; force = true)
    @test AEMS._restore_integers!(integers)
    @test all(PSI.JuMP.is_binary, [plain, bounded, pinned]) && PSI.JuMP.is_integer(count)
    @test !PSI.JuMP.is_fixed(plain) && !PSI.JuMP.has_lower_bound(plain) && !PSI.JuMP.has_upper_bound(plain)
    @test !PSI.JuMP.is_fixed(bounded) && PSI.JuMP.lower_bound(bounded) == 0 && PSI.JuMP.upper_bound(bounded) == 1
    @test !PSI.JuMP.is_fixed(count) && PSI.JuMP.lower_bound(count) == 2 && PSI.JuMP.upper_bound(count) == 7
    @test PSI.JuMP.is_fixed(pinned) && PSI.JuMP.fix_value(pinned) == 1.0
    @test PSI.JuMP.lower_bound(continuous) == 0 && PSI.JuMP.upper_bound(continuous) == 5
    @test !AEMS._restore_integers!(integers)
end

@testset "a failed pricing run fails the solve and leaves the model integer" begin
    # PowerSimulations builds a new optimizer for the linear program of each pricing run: the first optimizer
    # solves the integer model, the later ones stop before any iteration.
    built = Ref(0)
    optimizer = PSI.MOI.OptimizerWithAttributes() do
        built[] += 1
        solver = HiGHS.Optimizer()
        PSI.JuMP.MOI.set(solver, PSI.JuMP.MOI.Silent(), true)
        if built[] > 1
            for (option, value) in ("presolve" => "off", "solver" => "simplex", "simplex_iteration_limit" => 0)
                PSI.JuMP.MOI.set(solver, PSI.JuMP.MOI.RawOptimizerAttribute(option), value)
            end
        end
        return solver
    end
    sys = loss_sentinel_system()
    model = PSI.DecisionModel(
        AEMS.NEMDispatchProblem, problem_template(sys), sys; optimizer, initial_time = TOY_START, allow_fails = true,
    )
    @test PSI.build!(model; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    container = PSI.get_optimization_container(model)
    jump_model = PSI.get_jump_model(container)
    n_binary = PSI.JuMP.num_constraints(jump_model, PSI.JuMP.VariableRef, PSI.JuMP.MOI.ZeroOne)
    @test PSI.is_milp(container) && n_binary > 0
    PSI.solve!(model)
    @test built[] == 2
    @test PSI.get_run_status(model) == PSI.RunStatus.FAILED
    @test PSI.is_milp(container)
    @test PSI.JuMP.num_constraints(jump_model, PSI.JuMP.VariableRef, PSI.JuMP.MOI.ZeroOne) == n_binary
    @test !any(PSI.JuMP.is_fixed, PSI.JuMP.constraint_object(c).func for c in PSI.JuMP.all_constraints(jump_model, PSI.JuMP.VariableRef, PSI.JuMP.MOI.ZeroOne))

    # Without `allow_fails` the same failure is an error of the solve, not a success on the relaxed model.
    built[] = 0
    strict = PSI.DecisionModel(AEMS.NEMDispatchProblem, problem_template(sys), sys; optimizer, initial_time = TOY_START)
    @test PSI.build!(strict; output_dir = mktempdir()) == PSI.ModelBuildStatus.BUILT
    @test PSI.solve!(strict) == PSI.RunStatus.FAILED
    @test PSI.is_milp(PSI.get_optimization_container(strict))
end

@testset "psi_compat wrappers for model filename and network use_slacks" begin
    @test AEMS._psi_jump_model_filename() == PSI._JUMP_MODEL_FILENAME
    nm = PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true)
    AEMS._psi_set_use_slacks!(nm, false)
    @test !PSI.get_use_slacks(nm)
    AEMS._psi_set_use_slacks!(nm, true)
    @test PSI.get_use_slacks(nm)
end
