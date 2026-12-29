@testset "RegionModel common" begin
    db = aem_connect(HiveConfiguration(hive_location = AEM_TEST_HIVE_DIR, filesystem = "file"))

    @testset "generator unit of a battery registered as separate generator and load units" begin
        RM = AustralianElectricityMarkets
        bus_df = RM.get_bus_dataframe(read_interconnectors(db, MOCK_DATE_RANGE))
        units = read_units(db, MOCK_DATE_RANGE)
        # BW02 as the generator half of a split battery: a battery energy source, no storage data.
        units.CO2E_ENERGY_SOURCE = [d == "BW02" ? "Battery Storage" : s for (d, s) in zip(units.DUID, units.CO2E_ENERGY_SOURCE)]
        gen_df = RM.get_generators_dataframe(bus_df, RM._map_unit_technology(units))
        @test gen_df.legacy_battery == (gen_df.name .== "BW02")
        for legacy_batteries in (false, true)
            sys = System(100.0)
            RM._add_buses!(sys, bus_df)
            RM._add_generation!(sys, gen_df; legacy_batteries)
            bw02 = get_component(Device, sys, "BW02")
            @test isnothing(bw02) == !legacy_batteries
            legacy_batteries && @test bw02 isa ThermalStandard && get_prime_mover_type(bw02) == PrimeMovers.BA
            @test isnothing(get_component(Device, sys, "BW01"))  # a bidirectional unit is a storage, not a generator
        end
    end

    @testset "a battery registered as separate generator and load units is one storage unit in a regional system" begin
        RM = AustralianElectricityMarkets
        bus_df = RM.get_bus_dataframe(read_interconnectors(db, MOCK_DATE_RANGE))
        units = read_units(db, MOCK_DATE_RANGE)
        # BW02 becomes the generator half and PUMP1 the load half of a split battery; BW01 the bidirectional unit.
        renamed = Dict("BW02" => "HPRG1", "PUMP1" => "HPRL1", "BW01" => "HPR1")
        units.DUID = [get(renamed, d, d) for d in units.DUID]
        allowmissing!(units, [:MAXSTORAGECAPACITY, :STORAGEIMPORTEFFICIENCYFACTOR, :STORAGEEXPORTEFFICIENCYFACTOR])
        units.CO2E_ENERGY_SOURCE = [d == "HPRG1" ? "Battery Storage" : s for (d, s) in zip(units.DUID, units.CO2E_ENERGY_SOURCE)]
        units.MAXCAPACITY = [d == "HPRG1" ? 150.0 : d == "HPRL1" ? 120.0 : c for (d, c) in zip(units.DUID, units.MAXCAPACITY)]
        units[units.DUID .== "HPRG1", [:MAXSTORAGECAPACITY, :STORAGEIMPORTEFFICIENCYFACTOR, :STORAGEEXPORTEFFICIENCYFACTOR]] .= missing
        unit_df = RM._map_unit_technology(units)
        batteries_df, loads_df = RM._with_split_batteries(
            RM.get_batteries_dataframe(bus_df, unit_df), RM.get_scheduled_loads_dataframe(bus_df, unit_df), bus_df, unit_df,
        )
        sys = System(100.0)
        RM._add_buses!(sys, bus_df)
        RM._add_batteries!(sys, batteries_df)
        RM._add_scheduled_loads!(sys, loads_df)

        hprg1 = get_component(EnergyReservoirStorage, sys, "HPRG1")
        @test hprg1 isa EnergyReservoirStorage && get_available(hprg1)
        with_units_base(sys, "NATURAL_UNITS") do
            @test get_input_active_power_limits(hprg1).max ≈ 120.0
            @test get_output_active_power_limits(hprg1).max ≈ 150.0
            @test get_storage_capacity(hprg1) ≈ 194.0
        end
        @test isnothing(get_component(Device, sys, "HPRL1"))
        hpr1 = get_component(EnergyReservoirStorage, sys, "HPR1")
        @test !isnothing(hpr1) && !get_available(hpr1)
        @test !isnothing(get_component(InterruptiblePowerLoad, sys, "PUMP2"))

        without_load = subset(unit_df, :DUID => ByRow(!=("HPRL1")))
        batteries_plain = RM.get_batteries_dataframe(bus_df, without_load)
        loads_plain = RM.get_scheduled_loads_dataframe(bus_df, without_load)
        batteries_out, loads_out = RM._with_split_batteries(batteries_plain, loads_plain, bus_df, without_load)
        @test batteries_out === batteries_plain
        @test loads_out === loads_plain

        only_split, _ = RM._with_split_batteries(
            RM.get_batteries_dataframe(bus_df, unit_df)[1:0, :], RM.get_scheduled_loads_dataframe(bus_df, unit_df), bus_df, unit_df,
        )
        @test only_split.name == ["HPRG1"]
    end

    @testset "nem_system builds a split battery as one storage unit, nem_network as its two units" begin
        hive = AEM_TEST_HIVE_DIR
        renames = ["UPDATE input SET DUID = '$to' WHERE DUID = '$from'" for (from, to) in ("BW02" => "HPRG1", "PUMP1" => "HPRL1", "BW01" => "HPR1")]
        for table in (:DUDETAIL, :DUDETAILSUMMARY, :DUALLOC)
            statements = table == :DUDETAIL ?
                [renames; "UPDATE input SET MAXSTORAGECAPACITY = NULL, STORAGEIMPORTEFFICIENCYFACTOR = NULL, STORAGEEXPORTEFFICIENCYFACTOR = NULL WHERE DUID = 'HPRG1'"] :
                renames
            hive = damaged_cache(hive, table, statements).config.hive_location
        end
        split_db = damaged_cache(hive, :GENUNITS, "UPDATE input SET CO2E_ENERGY_SOURCE = 'Battery Storage' WHERE GENSETID = 'GEN2'")

        regional = nem_system(split_db, RegionalNetworkConfiguration(); date_range = MOCK_DATE_RANGE)
        @test get_component(EnergyReservoirStorage, regional, "HPRG1") isa EnergyReservoirStorage
        @test isnothing(get_component(Device, regional, "HPRL1"))
        @test !get_available(get_component(EnergyReservoirStorage, regional, "HPR1"))

        nemde, _ = nem_network(split_db; date_range = MOCK_DATE_RANGE)
        @test get_component(Device, nemde, "HPRG1") isa ThermalStandard
        @test get_component(Device, nemde, "HPRL1") isa InterruptiblePowerLoad
        @test get_available(get_component(EnergyReservoirStorage, nemde, "HPR1"))
    end

    @testset "read_units keeps units without a GENUNITS row" begin
        units = read_units(db, MOCK_DATE_RANGE)
        # PUMP2 is a scheduled load with no GENUNITS/DUALLOC row, so no technology or fuel.
        pump2 = only(eachrow(subset(units, :DUID => ByRow(==("PUMP2")))))
        @test pump2.DISPATCHTYPE == "LOAD"
        @test ismissing(pump2.CO2E_ENERGY_SOURCE)
    end

    @testset "read_units resolves a genset shared with a legacy DUALLOC DUID" begin
        # PUMP1's genset also maps to PUMP1_OLD, which sorts after it (as OSB01 after OSB-AG).
        pump1 = only(eachrow(subset(read_units(db, MOCK_DATE_RANGE), :DUID => ByRow(==("PUMP1")))))
        @test pump1.CO2E_ENERGY_SOURCE == "Hydro"
    end

    @testset "get_scheduled_loads_dataframe" begin
        bus_df = AustralianElectricityMarkets.get_bus_dataframe(read_interconnectors(db, MOCK_DATE_RANGE))
        df = AustralianElectricityMarkets.get_scheduled_loads_dataframe(bus_df, read_units(db, MOCK_DATE_RANGE))
        # Non-scheduled loads are built unavailable: they carry no energy bid and are only
        # switched on by an FCAS offer.
        @test Dict(df.name .=> df.scheduled) == Dict(
            "PUMP1" => true, "PUMP2" => true, "WDR1" => true, "ASLOAD1" => false, "ASLOAD2" => false,
        )
        @test df.available == df.scheduled
    end

    @testset "get_interfaces_dataframe" begin
        df = AustralianElectricityMarkets.get_interfaces_dataframe(read_interconnectors(db, MOCK_DATE_RANGE))
        # Check Snowy availability logic
        snowy_rows = df[(df.from_area .== "SNOWY1") .| (df.to_area .== "SNOWY1"), :]
        @test all(snowy_rows.available .== false)
    end

    # One regional system, read-only for the two testsets below.
    regional = nem_system(db, RegionalNetworkConfiguration(); date_range = MOCK_DATE_RANGE)

    @testset "nem_system" begin
        system = regional

        areas = get_components(Area, system) |> collect .|> get_name |> sort!
        @test areas == ["NSW1", "QLD1", "SA1", "SNOWY1", "TAS1", "VIC1"]

        # 6 Regions * 2 Buses = 12
        @test length(get_components(ACBus, system)) == 12

        # 6 loads
        @test length(get_components(PowerLoad, system)) == 6

        # Generators: 6 total in mock data.
        # BW01 is Battery
        # BW02 is Hydro
        # BW03 is Solar (RenewableDispatch)
        # BW04 is Wind (RenewableDispatch)
        # ER01, ER02 are ThermalStandard
        @test length.(get_components.((ThermalStandard, HydroDispatch, EnergyReservoirStorage, RenewableDispatch), Ref(system))) == (2, 1, 1, 2)

        # Check battery scaling (fix in a2b1f67)
        bat = get_component(EnergyReservoirStorage, system, "BW01")
        @test get_storage_capacity(bat) == 2.0 # 200.0 / 100.0

        # ER01 has deliberately asymmetric mock MAXRATEOFCHANGEUP=3.0/MAXRATEOFCHANGEDOWN=7.0
        # (REGISTEREDCAPACITY=100.0) - guards against up/down being crossed in get_generators_dataframe.
        thermal = get_component(ThermalStandard, system, "ER01")
        limits = get_ramp_limits(thermal)
        @test limits.up == 0.03 # 3.0 / 100.0
        @test limits.down == 0.07 # 7.0 / 100.0

        # The scheduled load PUMP1 is a controllable load with a market bid slot, in NSW1.
        pump = get_component(InterruptiblePowerLoad, system, "PUMP1")
        asload = get_component(InterruptiblePowerLoad, system, "ASLOAD1")
        @test !get_available(asload)
        @test get_ext(asload)["non_scheduled"] === true
        @test !haskey(get_ext(pump), "non_scheduled")
        # A load with a GENUNITS row is not also a generator: its DUID names exactly one Device.
        @test get_component(Device, system, "PUMP1") isa InterruptiblePowerLoad
        @test !has_nem_unit_data(get_component(Device, system, "PUMP1"))

        # Interconnectors/Interfaces
        @test length(get_components(AreaInterchange, system)) == 6
    end

    @testset "regional system carries the ISP operating costs" begin
        # Values from the ISP cost fill on this mock data, captured before the network builder
        # was split from the cost fill. Units of the mock data: fuel in AUD/GJ, O&M in AUD/MWh.
        sys = regional
        thermal = get_operation_cost(get_component(ThermalStandard, sys, "ER01"))
        fuel = get_variable(thermal)
        @test get_proportional_term(get_value_curve(fuel)) ≈ 9.26
        @test get_constant_term(get_value_curve(fuel)) ≈ 648.0
        # ER01 keeps its station's own Eraring coal price (7.02 AUD/GJ, Step Change 2025-26), not a technology median.
        @test get_fuel_cost(fuel) ≈ 7.02
        @test get_proportional_term(get_vom_cost(fuel)) ≈ 8.0
        @test get_fixed(thermal) ≈ 319.634703196347
        @test get_start_up(thermal) == 100.0
        @test get_shut_down(thermal) == 100.0

        hydro = get_operation_cost(get_component(HydroDispatch, sys, "BW02"))
        @test get_proportional_term(get_value_curve(get_variable(hydro))) ≈ 8.0
        @test get_fixed(hydro) ≈ 319.634703196347

        renewable = get_operation_cost(get_component(RenewableDispatch, sys, "BW03"))
        @test get_proportional_term(get_value_curve(get_variable(renewable))) ≈ 8.0
        @test get_fixed(renewable) ≈ 319.634703196347
    end

    @testset "OPEX fill keeps present values and fills only missing ones" begin
        fill_opex = AustralianElectricityMarkets._fill_opex
        generators = DataFrame(
            name = ["A", "B", "C", "D", "E"],
            kind = fill(:thermal, 5),
            technology = [PrimeMovers.ST, PrimeMovers.ST, PrimeMovers.GT, PrimeMovers.GT, PrimeMovers.CT],
            price_aud = [1.0, missing, 3.0, missing, missing],
            no_load_heat_input_GJ_per_h = fill(missing, 5),
            marginal_heat_rate_GJ_per_MWH = fill(missing, 5),
        )
        variable = DataFrame(
            unit = ["A", "B", "C", "D"], variable_opex_aud_mwh = [4.0, missing, 10.0, missing],
            isp_technology = ["coal", "coal", "gas", "gas"],
        )
        fixed = DataFrame(unit = ["A"], fixed_opex_aud_kw_year = [7.0])
        pm_variable = DataFrame(primemover = [PrimeMovers.GT], variable_opex_aud_mwh_pm = [20.0])
        pm_fixed = DataFrame(primemover = [PrimeMovers.GT], fixed_opex_aud_kw_year_pm = [50.0])
        filled = sort(fill_opex(generators, variable, fixed, pm_variable, pm_fixed), :name)
        # Own value wins (A, C), then the prime-mover median (D), then the (kind, technology) group median (B),
        # then the kind median (E, which has no technology).
        @test filled.variable_opex_aud_mwh == [4.0, 4.0, 10.0, 20.0, 7.0]
        @test filled.fixed_opex_aud_kw_year == [7.0, 7.0, 50.0, 50.0, 28.5]
        @test filled.price_aud == [1.0, 1.0, 3.0, 3.0, 2.0]
        @test all(ismissing, filled.marginal_heat_rate_GJ_per_MWH)
    end

    @testset "ISP technology coverage in PM_MAPPING" begin
        # The ISP readers return
        # raw isp_technology strings (that package does not depend on PowerSystems); the
        # PM_MAPPING lookup, used by _map_primemover!, must have an entry for
        # every isp_technology value present in the bundled ISP2025 data.
        technologies = unique(vcat(read_isp_variable_opex().isp_technology, read_isp_fixed_opex().isp_technology))
        @test isempty(filter(!in(keys(AustralianElectricityMarkets.PM_MAPPING)), technologies))
    end

end
