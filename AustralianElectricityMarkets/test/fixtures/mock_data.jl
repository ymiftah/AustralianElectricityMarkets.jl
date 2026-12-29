# The values of `gc`'s series in `field` (`:rhs` or `:invoked`), read through its key.
_constraint_series(gc, field::Symbol) = PowerSystems.IS.get_time_series_values(gc, getproperty(gc, field))

# The `StaticTimeSeriesKey` of `component`'s `SingleTimeSeries` named `name`.
function _series_key(component, name::AbstractString)
    keys = PowerSystems.get_time_series_keys(component)
    return only(k for k in keys if k isa PowerSystems.IS.StaticTimeSeriesKey && PowerSystems.IS.get_name(k) == name)
end

# Removes `device`'s series `name` with the forecast windows the NEMDE input stage transformed from it.
function remove_series_and_forecast!(sys, device, name)
    PowerSystems.has_time_series(device, PowerSystems.DeterministicSingleTimeSeries, name) &&
        PowerSystems.remove_time_series!(sys, PowerSystems.DeterministicSingleTimeSeries, device, name)
    PowerSystems.has_time_series(device, PowerSystems.SingleTimeSeries, name) &&
        PowerSystems.remove_time_series!(sys, PowerSystems.SingleTimeSeries, device, name)
    return
end

# Replaces `device`'s series of the name of `ts` with `ts`, dropping the forecast windows transformed from the old one.
function replace_series_and_forecast!(sys, device, ts)
    remove_series_and_forecast!(sys, device, PowerSystems.get_name(ts))
    return PowerSystems.add_time_series!(sys, device, ts)
end

using DataFrames
using Dates
using DuckDB

"""
    create_mock_data(hive_root::String; complete_inputs = false)

Writes the mock Hive-partitioned cache under `hive_root`. With `complete_inputs`, the invoked
constraints whose terms cannot all resolve (`N_PHANTOM_TEST`, `N_ONE_PHANTOM_TERM`) are removed and
`PUMP2` is inactive in `DISPATCHLOAD`, so a strict run can run on it. Every interconnector also
gets a `LOSSMODEL`.
"""
# The half-open range of interval-ending stamps the mock cache covers.
const MOCK_DATE_RANGE = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 1, 4, 5)

# The one-interval range starting at `t`, for reading versioned tables as of `t`.
mock_range_at(t) = DateTime(t):Minute(5):(DateTime(t) + Minute(5))

function create_mock_data(hive_root::String; complete_inputs::Bool = false)
    db = DuckDB.DB()
    conn = DuckDB.connect(db)
    DuckDB.execute(conn, "SET preserve_identifier_case=true")

    # Helper to save a DataFrame as Hive-partitioned parquet
    function save_hive(df, table_name)
        DuckDB.register_data_frame(conn, df, "tmp_table")
        table_dir = joinpath(hive_root, string(table_name))
        mkpath(table_dir)
        DuckDB.execute(conn, "COPY (SELECT * FROM tmp_table) TO '$table_dir' (FORMAT 'PARQUET', PARTITION_BY (archive_month))")
        return DuckDB.unregister_table(conn, "tmp_table")
    end

    n = 6
    regions = ["VIC1", "NSW1", "QLD1", "SA1", "TAS1", "SNOWY1"]
    duids = ["BW01", "BW02", "BW03", "BW04", "ER01", "ER02"]
    stations = ["Bayswater", "Bayswater", "Bayswater", "Bayswater", "Eraring", "Eraring"]
    station_ids = ["BAYSW", "BAYSW", "BAYSW", "BAYSW", "ERARING", "ERARING"]

    test_date = Date(2025, 1, 1)
    base_datetime = DateTime(2025, 1, 1, 0, 0)

    # 1. INTERCONNECTOR
    save_hive(
        DataFrame(
            INTERCONNECTORID = ["IC$i" for i in 1:n],
            REGIONFROM = regions,
            REGIONTO = circshift(regions, 1),
            archive_month = fill("2025-01", n)
        ), :INTERCONNECTOR
    )

    # 2. INTERCONNECTORCONSTRAINT
    save_hive(
        DataFrame(
            INTERCONNECTORID = ["IC$i" for i in 1:n],
            EFFECTIVEDATE = fill(base_datetime, n),
            VERSIONNO = fill(1, n),
            MAXMWIN = fill(500.0, n),
            MAXMWOUT = fill(500.0, n),
            FROMREGIONLOSSSHARE = fill(0.1, n),
            LOSSCONSTANT = fill(0.01, n),
            LOSSFLOWCOEFFICIENT = fill(0.001, n),
            ICTYPE = [i == 2 ? "MNSP" : "REGULATED" for i in 1:n],
            archive_month = fill("2025-01", n)
        ), :INTERCONNECTORCONSTRAINT
    )

    # 2b. LOSSMODEL: IC1..IC5 only, so an interconnector with loss parameters but no breakpoints
    # exercises `interconnector_loss_models`'s skip-and-warn path. With `complete_inputs` IC6 is
    # modelled too, since a NEMDE build throws on an unmodelled interconnector. IC1 additionally
    # carries a superseded EFFECTIVEDATE, so version resolution is exercised rather than assumed.
    let ics = ["IC$i" for i in 1:(complete_inputs ? n : 5)], breaks = [-500.0, -250.0, 0.0, 250.0, 500.0]
        nb = length(breaks)
        current = DataFrame(
            INTERCONNECTORID = repeat(ics; inner = nb),
            EFFECTIVEDATE = fill(base_datetime, length(ics) * nb),
            VERSIONNO = fill(1, length(ics) * nb),
            LOSSSEGMENT = repeat(1:nb, length(ics)),
            MWBREAKPOINT = repeat(breaks, length(ics)),
            archive_month = fill("2025-01", length(ics) * nb),
        )
        superseded = DataFrame(
            INTERCONNECTORID = fill("IC1", nb),
            EFFECTIVEDATE = fill(DateTime(2024, 1, 1), nb),
            VERSIONNO = fill(1, nb),
            LOSSSEGMENT = collect(1:nb),
            MWBREAKPOINT = [-100.0, -50.0, 0.0, 50.0, 100.0],
            archive_month = fill("2024-01", nb),
        )
        save_hive(vcat(current, superseded), :LOSSMODEL)
    end

    # 2c. LOSSFACTORMODEL: one demand coefficient per (interconnector, connected region).
    save_hive(
        DataFrame(
            INTERCONNECTORID = repeat(["IC$i" for i in 1:n]; inner = 2),
            EFFECTIVEDATE = fill(base_datetime, 2n),
            VERSIONNO = fill(1, 2n),
            REGIONID = collect(Iterators.flatten(zip(regions, circshift(regions, 1)))),
            DEMANDCOEFFICIENT = repeat([1.0e-5, -2.0e-5], n),
            archive_month = fill("2025-01", 2n)
        ), :LOSSFACTORMODEL
    )

    # 3. DISPATCHREGIONSUM (49 intervals of 5 minutes = 4 hours)
    intervals = 0:48
    df_demand = DataFrame()
    for i in intervals
        t = base_datetime + Minute(5 * i)
        append!(
            df_demand, DataFrame(
                SETTLEMENTDATE = fill(t, n),
                REGIONID = regions,
                TOTALDEMAND = fill(1000.0 + 10 * i, n),
                INITIALSUPPLY = fill(990.0 + 10 * i, n),
                DEMANDFORECAST = fill(25.0, n),
                SS_SOLAR_AVAILABILITY = fill(100.0 + i, n),
                SS_WIND_AVAILABILITY = fill(200.0 - i, n),
                SS_SOLAR_UIGF = fill(120.0 + i, n),
                SS_WIND_UIGF = fill(220.0 - i, n),
                INTERVENTION = fill(0, n),
                archive_month = fill("2025-01", n)
            )
        )
    end
    save_hive(df_demand, :DISPATCHREGIONSUM)

    # 4. DUDETAIL
    # Scheduled loads (DISPATCHTYPE LOAD) in NSW1, their rows last in each table. PUMP1 has
    # GENUNITS/DUALLOC rows (Hydro), like Wivenhoe's PUMP2 in real data, so it must not also be
    # built as a generator; it bids LOAD and has DISPATCHLOAD rows. PUMP2 has no GENUNITS row and
    # no bid, like most real scheduled loads. WDR1 bids GEN, like a wholesale demand response unit.
    # ASLOAD1 and ASLOAD2 are non-scheduled loads (no energy bid); only ASLOAD1 offers FCAS.
    save_hive(
        vcat(
            DataFrame(
                DUID = duids,
                EFFECTIVEDATE = fill(base_datetime, n),
                VERSIONNO = fill(1, n),
                STATIONID = station_ids,
                REGIONID = regions,
                REGISTEREDCAPACITY = fill(100.0, n),
                MINCAPACITY = fill(10.0, n),
                MAXCAPACITY = fill(100.0, n),
                # ER01 (index 5) carries deliberately asymmetric ramp rates - guards against
                # up/down being crossed when mapped into PSY ramp_limits (see test/network_models/common.jl).
                MAXRATEOFCHANGEDOWN = [1.0, 1.0, 1.0, 1.0, 7.0, 1.0],
                MAXRATEOFCHANGEUP = [1.0, 1.0, 1.0, 1.0, 3.0, 1.0],
                MAXSTORAGECAPACITY = fill(200.0, n),
                STORAGEIMPORTEFFICIENCYFACTOR = fill(0.9, n),
                STORAGEEXPORTEFFICIENCYFACTOR = fill(0.9, n),
                archive_month = fill("2025-01", n)
            ), DataFrame(
                DUID = ["PUMP1", "PUMP2", "WDR1", "ASLOAD1", "ASLOAD2"], EFFECTIVEDATE = fill(base_datetime, 5), VERSIONNO = fill(1, 5),
                STATIONID = fill("PUMPST", 5), REGIONID = fill("NSW1", 5), REGISTEREDCAPACITY = fill(100.0, 5),
                MINCAPACITY = fill(missing, 5), MAXCAPACITY = fill(100.0, 5),
                MAXRATEOFCHANGEDOWN = fill(missing, 5), MAXRATEOFCHANGEUP = fill(missing, 5),
                MAXSTORAGECAPACITY = fill(missing, 5), STORAGEIMPORTEFFICIENCYFACTOR = fill(missing, 5),
                STORAGEEXPORTEFFICIENCYFACTOR = fill(missing, 5), archive_month = fill("2025-01", 5),
            )
        ), :DUDETAIL
    )

    # 5. DUDETAILSUMMARY. CONNECTIONPOINTID groups BW01-04 under Bayswater's connection
    # point and ER01-02 under Eraring's - exercises the constraint-term reader's 1:many
    # connection-point -> DUID expansion. A 7th, PHANTOM1 row shares no other table (never
    # becomes a System component) - exercises _add_nem_constraints!'s unresolvable-term skip
    # path (see test/constraints/constraints.jl). SCHEDULE_TYPE marks BW03/BW04 as the
    # semi-scheduled units (see GENUNITS below).
    connection_points = ["CP_BAYSW", "CP_BAYSW", "CP_BAYSW", "CP_BAYSW", "CP_ERARING", "CP_ERARING"]
    save_hive(
        vcat(
            DataFrame(
                DUID = duids,
                START_DATE = fill(DateTime(2020, 1, 1), n),
                END_DATE = Union{DateTime, Missing}[missing for i in 1:n],
                STATIONID = station_ids,
                CONNECTIONPOINTID = connection_points,
                REGIONID = regions,
                SCHEDULE_TYPE = [d in ("BW03", "BW04") ? "SEMI-SCHEDULED" : "SCHEDULED" for d in duids],
                # BW01 is a battery (BIDIRECTIONAL); it charges (negative INITIALMW) in the last interval.
                DISPATCHTYPE = [d == "BW01" ? "BIDIRECTIONAL" : "GENERATOR" for d in duids],
                TRANSMISSIONLOSSFACTOR = fill(1.0, n),
                DISTRIBUTIONLOSSFACTOR = fill(1.0, n),
                SECONDARY_TLF = Union{Float64, Missing}[missing for i in 1:n],
                archive_month = fill("2025-01", n)
            ),
            DataFrame(
                DUID = ["PHANTOM1"],
                START_DATE = [DateTime(2020, 1, 1)],
                END_DATE = Union{DateTime, Missing}[missing],
                STATIONID = ["PHANTOM"],
                CONNECTIONPOINTID = ["CP_PHANTOM"],
                REGIONID = ["VIC1"],
                SCHEDULE_TYPE = ["SCHEDULED"],
                DISPATCHTYPE = ["GENERATOR"],
                TRANSMISSIONLOSSFACTOR = [1.0],
                DISTRIBUTIONLOSSFACTOR = [1.0],
                SECONDARY_TLF = Union{Float64, Missing}[missing],
                archive_month = ["2025-01"]
            ),
            DataFrame(
                DUID = ["PUMP1", "PUMP2", "WDR1", "ASLOAD1", "ASLOAD2"],
                START_DATE = fill(DateTime(2020, 1, 1), 5),
                END_DATE = Union{DateTime, Missing}[missing, missing, missing, missing, missing],
                STATIONID = fill("PUMPST", 5),
                CONNECTIONPOINTID = ["CP_PUMP", "CP_PUMP2", "CP_WDR", "CP_ASLOAD1", "CP_ASLOAD2"],
                REGIONID = fill("NSW1", 5),
                SCHEDULE_TYPE = ["SCHEDULED", "SCHEDULED", "SCHEDULED", "NON-SCHEDULED", "NON-SCHEDULED"],
                DISPATCHTYPE = fill("LOAD", 5),
                TRANSMISSIONLOSSFACTOR = fill(1.0, 5),
                DISTRIBUTIONLOSSFACTOR = fill(1.0, 5),
                SECONDARY_TLF = Union{Float64, Missing}[missing, missing, missing, missing, missing],
                archive_month = fill("2025-01", 5)
            ),
        ), :DUDETAILSUMMARY
    )

    # 6. STATION. Includes a second, later archive_month partition renaming BAYSW, as real NEMWEB
    # STATION data does over time. A January read must take the January name, one row per DUID.
    save_hive(
        vcat(
            DataFrame(
                STATIONID = ["BAYSW", "ERARING", "ST3", "ST4", "ST5", "ST6", "PUMPST"],
                STATIONNAME = ["Bayswater", "Eraring", "Station 3", "Station 4", "Station 5", "Station 6", "Pump Station"],
                POSTCODE = fill("3000", n + 1),
                archive_month = fill("2025-01", n + 1)
            ),
            DataFrame(
                STATIONID = ["BAYSW"],
                STATIONNAME = ["Bayswater Power Station"],
                POSTCODE = ["3000"],
                archive_month = ["2025-02"]
            ),
        ), :STATION
    )

    # 7. STATIONOPERATINGSTATUS
    save_hive(
        DataFrame(
            STATUS = fill("COMMISSIONED", n + 1),
            STATIONID = ["BAYSW", "ERARING", "ST3", "ST4", "ST5", "ST6", "PUMPST"],
            EFFECTIVEDATE = fill(base_datetime, n + 1),
            VERSIONNO = fill(1, n + 1),
            archive_month = fill("2025-01", n + 1)
        ), :STATIONOPERATINGSTATUS
    )

    # 8. GENUNITS
    energy_sources = fill("Black coal", n)
    energy_sources[1] = "Battery Storage"
    energy_sources[2] = "Hydro"
    energy_sources[3] = "Solar"
    energy_sources[4] = "Wind"
    genset_ids = ["GEN$i" for i in 1:n]
    save_hive(
        DataFrame(
            GENSETID = vcat(genset_ids, ["GENPUMP1"]),
            CO2E_ENERGY_SOURCE = vcat(energy_sources, ["Hydro"]),
            CO2E_EMISSIONS_FACTOR = fill(0.5, n + 1),
            archive_month = fill("2025-01", n + 1)
        ), :GENUNITS
    )

    # 9. DUALLOC
    save_hive(
        DataFrame(
            # PUMP1_OLD is a legacy DUALLOC row for PUMP1's genset whose DUID sorts after PUMP1,
            # as OSB01 does after OSB-AG: read_units must still resolve PUMP1's genset.
            DUID = vcat(duids, ["PUMP1", "PUMP1_OLD"]),
            GENSETID = vcat(genset_ids, ["GENPUMP1", "GENPUMP1"]),
            LASTCHANGED = fill(base_datetime, n + 2),
            VERSIONNO = fill(1, n + 2),
            archive_month = fill("2025-01", n + 2)
        ), :DUALLOC
    )

    # 10. BIDPEROFFER_D (49 intervals)
    fcas_bid_types = ["RAISE1SEC", "LOWER1SEC", "RAISE6SEC", "LOWER6SEC", "RAISE60SEC", "LOWER60SEC", "RAISE5MIN", "LOWER5MIN", "RAISEREG", "LOWERREG"]
    trapezium_cols = ["ENABLEMENTMIN", "LOWBREAKPOINT", "HIGHBREAKPOINT", "ENABLEMENTMAX", "ROCUP", "ROCDOWN"]
    contingency_types = ["RAISE1SEC", "LOWER1SEC", "RAISE6SEC", "LOWER6SEC", "RAISE60SEC", "LOWER60SEC", "RAISE5MIN", "LOWER5MIN"]
    regulation_types = ["RAISEREG", "LOWERREG"]
    requirement_mw(bid_type) = bid_type in regulation_types ? 30.0 : 50.0
    marginal_value(bid_type) = bid_type in regulation_types ? 2.25 : 5.5
    df_bid_per_offer = DataFrame()
    for i in intervals
        t = base_datetime + Minute(5 * i)
        # Standard GEN bids for everyone
        tmp_gen = DataFrame(
            SETTLEMENTDATE = fill(test_date, n),
            BIDTYPE = fill("ENERGY", n),
            INTERVAL_DATETIME = fill(t, n),
            VERSIONNO = fill(1, n),
            DUID = duids,
            DIRECTION = fill("GEN", n),
            MAXAVAIL = fill(100.0 + i, n),
            archive_month = fill("2025-01", n)
        )
        # LOAD bids for the battery (BW01)
        tmp_load = DataFrame(
            SETTLEMENTDATE = [test_date],
            BIDTYPE = ["ENERGY"],
            INTERVAL_DATETIME = [t],
            VERSIONNO = [1],
            DUID = ["BW01"],
            DIRECTION = ["LOAD"],
            MAXAVAIL = [100.0 + i],
            archive_month = ["2025-01"]
        )
        # PUMP1's LOAD bid (a scheduled load: decremental only)
        tmp_pump = DataFrame(
            SETTLEMENTDATE = fill(test_date, 2), BIDTYPE = fill("ENERGY", 2), INTERVAL_DATETIME = fill(t, 2),
            VERSIONNO = fill(1, 2), DUID = ["PUMP1", "WDR1"], DIRECTION = ["LOAD", "GEN"], MAXAVAIL = fill(80.0, 2),
            archive_month = fill("2025-01", 2),
        )
        tmp = vcat(tmp_gen, tmp_load, tmp_pump)
        for b in 1:10
            tmp[!, "BANDAVAIL$b"] = fill(10.0, nrow(tmp))
        end
        for col in trapezium_cols
            tmp[!, col] = fill(missing, nrow(tmp))
        end

        # FCAS GEN bids for everyone, one block per market
        tmp_fcas = DataFrame()
        for bid_type in fcas_bid_types
            block = DataFrame(
                SETTLEMENTDATE = fill(test_date, n),
                BIDTYPE = fill(bid_type, n),
                INTERVAL_DATETIME = fill(t, n),
                VERSIONNO = fill(1, n),
                DUID = duids,
                DIRECTION = fill("GEN", n),
                MAXAVAIL = fill(20.0 + i, n),
                archive_month = fill("2025-01", n),
                ENABLEMENTMIN = fill(20.0, n),
                LOWBREAKPOINT = fill(30.0, n),
                HIGHBREAKPOINT = fill(90.0, n),
                ENABLEMENTMAX = fill(100.0, n),
                ROCUP = fill(missing, n),
                ROCDOWN = fill(missing, n),
            )
            for b in 1:10
                block[!, "BANDAVAIL$b"] = fill(10.0, nrow(block))
            end
            append!(tmp_fcas, block; promote = true)
        end

        # FCAS LOAD bids for the battery (BW01) - exercises set_fcas_bids!'s decremental path,
        # real NEMWEB data has substantial LOAD/BIDIRECTIONAL FCAS bid volume that an
        # earlier version of set_fcas_bids! silently dropped.
        # ASLOAD1, a non-scheduled load, offers the same markets on the point trapezium (0, 0, 0, 0).
        tmp_fcas_load = DataFrame()
        for bid_type in fcas_bid_types
            block = DataFrame(
                SETTLEMENTDATE = fill(test_date, 2),
                BIDTYPE = fill(bid_type, 2),
                INTERVAL_DATETIME = fill(t, 2),
                VERSIONNO = fill(1, 2),
                DUID = ["BW01", "ASLOAD1"],
                DIRECTION = fill("LOAD", 2),
                MAXAVAIL = [20.0 + i, 15.0],
                archive_month = fill("2025-01", 2),
                ENABLEMENTMIN = [20.0, 0.0],
                LOWBREAKPOINT = [30.0, 0.0],
                HIGHBREAKPOINT = [90.0, 0.0],
                ENABLEMENTMAX = [100.0, 0.0],
                ROCUP = fill(missing, 2),
                ROCDOWN = fill(missing, 2),
            )
            for b in 1:10
                block[!, "BANDAVAIL$b"] = fill(10.0, nrow(block))
            end
            append!(tmp_fcas_load, block; promote = true)
        end

        append!(df_bid_per_offer, vcat(tmp, tmp_fcas, tmp_fcas_load); promote = true)
    end
    # FIXEDLOAD is zero (none) except BW02 and BW04 at 00:10 and 00:15, which carry 50 MW.
    df_bid_per_offer.FIXEDLOAD = zeros(nrow(df_bid_per_offer))
    fixed = (df_bid_per_offer.DUID .∈ Ref(["BW02", "BW04"])) .& (df_bid_per_offer.DIRECTION .== "GEN") .&
        (df_bid_per_offer.BIDTYPE .== "ENERGY") .&
        (df_bid_per_offer.INTERVAL_DATETIME .>= DateTime(2025, 1, 1, 0, 10)) .&
        (df_bid_per_offer.INTERVAL_DATETIME .<= DateTime(2025, 1, 1, 0, 15))
    df_bid_per_offer.FIXEDLOAD[fixed] .= 50.0
    # ROCUP and ROCDOWN are set on energy bids only; ENERGYLIMIT is absent from every unit.
    df_bid_per_offer.ROCUP = [b == "ENERGY" ? 1.0 : r for (b, r) in zip(df_bid_per_offer.BIDTYPE, df_bid_per_offer.ROCUP)]
    df_bid_per_offer.ROCDOWN = [b == "ENERGY" ? 1.0 : r for (b, r) in zip(df_bid_per_offer.BIDTYPE, df_bid_per_offer.ROCDOWN)]
    df_bid_per_offer.ENERGYLIMIT = Vector{Union{Missing, Float64}}(missing, nrow(df_bid_per_offer))
    # Every offer was made on 2024-12-31 at noon, except BW04's energy GEN rebids in force from 03:05
    # (exact OFFERDATE) and from 03:20 (a LASTCHANGED after the 03:17 version, which is in force).
    initial_offer = DateTime(2024, 12, 31, 12)
    bw04_energy = (df_bid_per_offer.DUID .== "BW04") .& (df_bid_per_offer.BIDTYPE .== "ENERGY") .&
        (df_bid_per_offer.DIRECTION .== "GEN")
    df_bid_per_offer.LASTCHANGED = map(zip(bw04_energy, df_bid_per_offer.INTERVAL_DATETIME)) do (rebid, t)
        rebid && t >= DateTime(2025, 1, 1, 3, 20) && return DateTime(2025, 1, 1, 3, 17, 30)
        rebid && t >= DateTime(2025, 1, 1, 3, 5) && return DateTime(2025, 1, 1, 3, 2, 34)
        return initial_offer
    end
    save_hive(df_bid_per_offer, :BIDPEROFFER_D)

    # 11. BIDDAYOFFER_D (Daily)
    bid_day_offer_gen = DataFrame(
        BIDTYPE = fill("ENERGY", n),
        SETTLEMENTDATE = fill(test_date, n),
        DUID = duids,
        DIRECTION = fill("GEN", n),
        MINIMUMLOAD = fill(0.0, n),
        DAILYENERGYCONSTRAINT = fill(1000.0, n),
        VERSIONNO = fill(1, n),
        archive_month = fill("2025-01", n)
    )
    bid_day_offer_load = DataFrame(
        BIDTYPE = ["ENERGY"],
        SETTLEMENTDATE = [test_date],
        DUID = ["BW01"],
        DIRECTION = ["LOAD"],
        MINIMUMLOAD = [0.0],
        DAILYENERGYCONSTRAINT = [1000.0],
        VERSIONNO = [1],
        archive_month = ["2025-01"]
    )
    bid_day_offer_fcas = DataFrame()
    for bid_type in fcas_bid_types
        append!(
            bid_day_offer_fcas, DataFrame(
                BIDTYPE = fill(bid_type, n),
                SETTLEMENTDATE = fill(test_date, n),
                DUID = duids,
                DIRECTION = fill("GEN", n),
                MINIMUMLOAD = fill(0.0, n),
                DAILYENERGYCONSTRAINT = fill(1000.0, n),
                VERSIONNO = fill(1, n),
                archive_month = fill("2025-01", n)
            )
        )
    end
    # LOAD-direction FCAS price bands for BW01, matching the BIDPEROFFER_D LOAD block above -
    # read_offers requires a price row for (SETTLEMENTDATE, DUID, DIRECTION).
    bid_day_offer_fcas_load = DataFrame()
    for bid_type in fcas_bid_types
        append!(
            bid_day_offer_fcas_load, DataFrame(
                BIDTYPE = fill(bid_type, 2),
                SETTLEMENTDATE = fill(test_date, 2),
                DUID = ["BW01", "ASLOAD1"],
                DIRECTION = fill("LOAD", 2),
                MINIMUMLOAD = fill(0.0, 2),
                DAILYENERGYCONSTRAINT = fill(1000.0, 2),
                VERSIONNO = fill(1, 2),
                archive_month = fill("2025-01", 2)
            )
        )
    end
    bid_day_offer_pump = DataFrame(
        BIDTYPE = fill("ENERGY", 2), SETTLEMENTDATE = fill(test_date, 2), DUID = ["PUMP1", "WDR1"],
        DIRECTION = ["LOAD", "GEN"], MINIMUMLOAD = fill(0.0, 2), DAILYENERGYCONSTRAINT = fill(1000.0, 2),
        VERSIONNO = fill(1, 2), archive_month = fill("2025-01", 2),
    )
    bid_day_offer = vcat(bid_day_offer_gen, bid_day_offer_load, bid_day_offer_pump, bid_day_offer_fcas, bid_day_offer_fcas_load)
    for i in 1:10
        bid_day_offer[!, "PRICEBAND$i"] = fill(50.0 + i, nrow(bid_day_offer))
    end
    # T1 > 0 marks a fast-start inflexibility profile; only BW04 has one.
    bid_day_offer.T1 = Float64.(bid_day_offer.DUID .== "BW04") .* 10.0
    bid_day_offer.T2 = zeros(nrow(bid_day_offer))
    bid_day_offer.T3 = zeros(nrow(bid_day_offer))
    bid_day_offer.T4 = zeros(nrow(bid_day_offer))
    bid_day_offer.NORMALSTATUS = fill("ON", nrow(bid_day_offer))
    save_hive(bid_day_offer, :BIDDAYOFFER_D)

    # 11b. BIDDAYOFFER: every energy version. The initial offers match BIDDAYOFFER_D (PUMP1 and WDR1 have
    # none, so they keep its values); BW04 rebids at 03:02:34 to T1 = 12 with a 5 MW minimum load and at
    # 03:17 to a zero profile, which is not fast-start.
    initial_versions = select(
        subset(bid_day_offer, :BIDTYPE => ByRow(==("ENERGY")), :DUID => ByRow(d -> d ∉ ("PUMP1", "WDR1"))),
        :DUID, :SETTLEMENTDATE, :BIDTYPE, :DIRECTION, :VERSIONNO, :MINIMUMLOAD, :T1, :T2, :T3, :T4, :archive_month,
    )
    initial_versions.OFFERDATE = fill(initial_offer, nrow(initial_versions))
    bw04_rebids = DataFrame(
        DUID = ["BW04", "BW04"], SETTLEMENTDATE = fill(test_date, 2), BIDTYPE = fill("ENERGY", 2),
        DIRECTION = fill("GEN", 2), VERSIONNO = [2, 3], MINIMUMLOAD = [5.0, 0.0], T1 = [12.0, 0.0],
        T2 = [0.0, 0.0], T3 = [0.0, 0.0], T4 = [0.0, 0.0], archive_month = fill("2025-01", 2),
        OFFERDATE = [DateTime(2025, 1, 1, 3, 2, 34), DateTime(2025, 1, 1, 3, 17)],
    )
    save_hive(vcat(initial_versions, bw04_rebids), :BIDDAYOFFER)

    # FCAS requirements are generic-constraint-based (RESERVE has been unpopulated by AEMO
    # since Dec 2003 - see read_fcas_requirements docstring): one governing GENCONID per
    # (region, market), DISPATCHCONSTRAINT.RHS carries the enforced requirement quantity, and
    # DISPATCH_FCAS_REQ.MARGINALVALUE sums (trivially here, one constraint per region/market)
    # to the DISPATCHPRICE regional FCAS price.

    # 12. GENCONDATA. One FCAS-requirement constraint per (region, market) plus one pure
    # network constraint (N_BAYSW_THERMAL, no DISPATCH_FCAS_REQ row), one
    # unresolvable-term constraint (N_PHANTOM_TEST, references DUDETAILSUMMARY's PHANTOM1
    # DUID, which is never built into a System component), and one partial-coverage
    # constraint (N_PARTIAL_COVERAGE, invoked in DISPATCHCONSTRAINT for only every other
    # interval - exercises _add_nem_constraints!'s rhs-padding/"invoked"-mask path, see
    # test/constraints/constraints.jl), and one constraint with a resolvable term (CP_BAYSW)
    # and an unresolvable one (CP_PHANTOM) - N_ONE_PHANTOM_TERM, built with the term dropped.
    gencon_ids = ["F_$(region)_$(bid_type)" for region in regions for bid_type in fcas_bid_types]
    all_gencon_ids = vcat(gencon_ids, ["N_BAYSW_THERMAL", "N_PHANTOM_TEST", "N_PARTIAL_COVERAGE", "N_ONE_PHANTOM_TERM", "N_PUMP_THERMAL"])
    n_all = length(all_gencon_ids)
    save_hive(
        DataFrame(
            GENCONID = all_gencon_ids,
            EFFECTIVEDATE = fill(test_date, n_all),
            VERSIONNO = fill(1, n_all),
            DESCRIPTION = ["$(gc) requirement" for gc in all_gencon_ids],
            CONSTRAINTTYPE = fill(">=", n_all),
            LASTCHANGED = fill(base_datetime, n_all),
            GENERICCONSTRAINTWEIGHT = fill(1.0, n_all),
            CONSTRAINTVALUE = [
                gc in gencon_ids ? requirement_mw(split(gc, "_")[end]) : 100.0
                    for gc in all_gencon_ids
            ],
            DYNAMICRHS = fill(0.0, n_all),
            LIMITTYPE = fill("FCAS", n_all),
            SOURCE = fill("mock", n_all),
            archive_month = fill("2025-01", n_all)
        ), :GENCONDATA
    )

    # 13. The dispatch FCAS requirement table, in BOTH of AEMO's generations - it maps each
    # region/market to its governing constraint. AEMO last published DISPATCH_FCAS_REQ for
    # the 2025-05 archive month and replaced it with DISPATCH_FCAS_REQ_CONSTRAINT (GENCONID
    # -> CONSTRAINTID, SETTLEMENTDATE -> INTERVAL_DATETIME, no INTERVENTION, no
    # GENCONEFFECTIVEDATE/GENCONVERSIONNO), backfilling the new table rather than starting it
    # at the changeover. The fixture reproduces that shape: the old table stops halfway
    # through the interval range while the new one spans all of it, so the two overlap on
    # the first half and only the new one covers the second. That exercises both halves of
    # the union in `_fcas_req_union_sql` - the takeover AND the overlap dedup.
    fcas_req_old_intervals = 0:24
    df_fcas_req = DataFrame()
    for i in fcas_req_old_intervals
        t = base_datetime + Minute(5 * i)
        for bid_type in fcas_bid_types
            append!(
                df_fcas_req, DataFrame(
                    SETTLEMENTDATE = fill(t, n),
                    RUNNO = fill(1, n),
                    INTERVENTION = fill(0, n),
                    GENCONID = ["F_$(region)_$(bid_type)" for region in regions],
                    REGIONID = regions,
                    BIDTYPE = fill(bid_type, n),
                    GENCONEFFECTIVEDATE = fill(test_date, n),
                    GENCONVERSIONNO = fill(1, n),
                    MARGINALVALUE = fill(marginal_value(bid_type), n),
                    LASTCHANGED = fill(t, n),
                    archive_month = fill("2025-01", n)
                )
            )
        end
    end
    save_hive(df_fcas_req, :DISPATCH_FCAS_REQ)

    df_fcas_req_constraint = DataFrame()
    for i in intervals
        t = base_datetime + Minute(5 * i)
        for bid_type in fcas_bid_types
            append!(
                df_fcas_req_constraint, DataFrame(
                    RUN_DATETIME = fill(t, n),
                    RUNNO = fill(1, n),
                    INTERVAL_DATETIME = fill(t, n),
                    CONSTRAINTID = ["F_$(region)_$(bid_type)" for region in regions],
                    REGIONID = regions,
                    BIDTYPE = fill(bid_type, n),
                    LHS = fill(requirement_mw(bid_type) + 0.1 * i, n),
                    RHS = fill(requirement_mw(bid_type) + 0.1 * i, n),
                    MARGINALVALUE = fill(marginal_value(bid_type), n),
                    RRP = fill(marginal_value(bid_type), n),
                    REGIONAL_ENABLEMENT = fill(120.0, n),
                    CONSTRAINT_ENABLEMENT = fill(100.0, n),
                    REGION_BASE_COST = fill(0.0, n),
                    BASE_COST = fill(0.0, n),
                    ADJUSTED_COST = fill(0.0, n),
                    P_REGULATION = fill(0.0, n),
                    archive_month = fill("2025-01", n)
                )
            )
        end
    end
    save_hive(df_fcas_req_constraint, :DISPATCH_FCAS_REQ_CONSTRAINT)

    # 14. DISPATCHCONSTRAINT. RHS varies per interval (requirement_mw + 0.1*i) to exercise
    # the "rhs" SingleTimeSeries time series, not just a flat default. GENCONID_EFFECTIVEDATE/
    # GENCONID_VERSIONNO pin the exact GENCONDATA version, matching test_date/1 above -
    # AEMO's own mechanism for exact-equality constraint-term joins (no date-window
    # heuristic). N_BAYSW_THERMAL and N_PHANTOM_TEST are invoked here too, so they're
    # eligible for _add_nem_constraints! despite not appearing in DISPATCH_FCAS_REQ.
    # N_PARTIAL_COVERAGE is invoked for only every other interval - real AEMO constraints
    # invoked less than every dispatch interval within a date_range, unlike this mock's other
    # (fully-covered-by-construction) synthetic constraints.
    df_constraint = DataFrame()
    for i in intervals
        t = base_datetime + Minute(5 * i)
        for bid_type in fcas_bid_types
            append!(
                df_constraint, DataFrame(
                    SETTLEMENTDATE = fill(t, n),
                    RUNNO = fill(1, n),
                    INTERVENTION = fill(0, n),
                    CONSTRAINTID = ["F_$(region)_$(bid_type)" for region in regions],
                    RHS = fill(requirement_mw(bid_type) + 0.1 * i, n),
                    LHS = fill(requirement_mw(bid_type) + 0.1 * i, n),
                    MARGINALVALUE = fill(marginal_value(bid_type), n),
                    GENCONID_EFFECTIVEDATE = fill(test_date, n),
                    GENCONID_VERSIONNO = fill(1, n),
                    LASTCHANGED = fill(t, n),
                    archive_month = fill("2025-01", n)
                )
            )
        end
        append!(
            df_constraint, DataFrame(
                SETTLEMENTDATE = fill(t, 4),
                RUNNO = fill(1, 4),
                INTERVENTION = fill(0, 4),
                CONSTRAINTID = ["N_BAYSW_THERMAL", "N_PHANTOM_TEST", "N_ONE_PHANTOM_TERM", "N_PUMP_THERMAL"],
                RHS = [200.0, 100.0, 120.0, 60.0],
                LHS = [180.0, 90.0, 110.0, 50.0],
                MARGINALVALUE = [0.0, 0.0, 0.0, 0.0],
                GENCONID_EFFECTIVEDATE = fill(test_date, 4),
                GENCONID_VERSIONNO = fill(1, 4),
                LASTCHANGED = fill(t, 4),
                archive_month = fill("2025-01", 4)
            )
        )
        if iseven(i)
            append!(
                df_constraint, DataFrame(
                    SETTLEMENTDATE = [t],
                    RUNNO = [1],
                    INTERVENTION = [0],
                    CONSTRAINTID = ["N_PARTIAL_COVERAGE"],
                    RHS = [150.0],
                    LHS = [140.0],
                    MARGINALVALUE = [0.0],
                    GENCONID_EFFECTIVEDATE = [test_date],
                    GENCONID_VERSIONNO = [1],
                    LASTCHANGED = [t],
                    archive_month = ["2025-01"]
                )
            )
        end
    end
    save_hive(df_constraint, :DISPATCHCONSTRAINT)

    # 17. SPDCONNECTIONPOINTCONSTRAINT. F_$(region)_$(bid_type) constraints reference their
    # own region's DUIDs (one FCAS-market UnitTerm each, factor 1.0). N_BAYSW_THERMAL and
    # N_PARTIAL_COVERAGE both reference CP_BAYSW - the connection point behind BW01-04 -
    # exercising the 1:many connection-point -> DUID expansion. N_PHANTOM_TEST references
    # CP_PHANTOM (PHANTOM1 only, which is never built into the System).
    save_hive(
        vcat(
            DataFrame(
                CONNECTIONPOINTID = [cp for cp in connection_points for _ in fcas_bid_types],
                EFFECTIVEDATE = fill(test_date, n * length(fcas_bid_types)),
                VERSIONNO = fill(1, n * length(fcas_bid_types)),
                GENCONID = ["F_$(r)_$(bt)" for r in regions for bt in fcas_bid_types],
                PERIODID = fill(1, n * length(fcas_bid_types)),
                FACTOR = fill(1.0, n * length(fcas_bid_types)),
                BIDTYPE = [bt for _ in regions for bt in fcas_bid_types],
                LASTCHANGED = fill(base_datetime, n * length(fcas_bid_types)),
                archive_month = fill("2025-01", n * length(fcas_bid_types))
            ),
            DataFrame(
                CONNECTIONPOINTID = ["CP_BAYSW"],
                EFFECTIVEDATE = [test_date], VERSIONNO = [1], GENCONID = ["N_BAYSW_THERMAL"],
                PERIODID = [1], FACTOR = [1.0], BIDTYPE = ["ENERGY"],
                LASTCHANGED = [base_datetime], archive_month = ["2025-01"]
            ),
            DataFrame(
                CONNECTIONPOINTID = ["CP_PHANTOM"],
                EFFECTIVEDATE = [test_date], VERSIONNO = [1], GENCONID = ["N_PHANTOM_TEST"],
                PERIODID = [1], FACTOR = [1.0], BIDTYPE = ["ENERGY"],
                LASTCHANGED = [base_datetime], archive_month = ["2025-01"]
            ),
            DataFrame(
                CONNECTIONPOINTID = ["CP_BAYSW"],
                EFFECTIVEDATE = [test_date], VERSIONNO = [1], GENCONID = ["N_PARTIAL_COVERAGE"],
                PERIODID = [1], FACTOR = [1.0], BIDTYPE = ["ENERGY"],
                LASTCHANGED = [base_datetime], archive_month = ["2025-01"]
            ),
            DataFrame(
                CONNECTIONPOINTID = ["CP_PUMP"],
                EFFECTIVEDATE = [test_date], VERSIONNO = [1], GENCONID = ["N_PUMP_THERMAL"],
                PERIODID = [1], FACTOR = [-1.0], BIDTYPE = ["ENERGY"],
                LASTCHANGED = [base_datetime], archive_month = ["2025-01"]
            ),
            DataFrame(
                CONNECTIONPOINTID = ["CP_BAYSW", "CP_PHANTOM"],
                EFFECTIVEDATE = [test_date, test_date], VERSIONNO = [1, 1],
                GENCONID = ["N_ONE_PHANTOM_TERM", "N_ONE_PHANTOM_TERM"],
                PERIODID = [1, 1], FACTOR = [1.0, 2.0], BIDTYPE = ["ENERGY", "ENERGY"],
                LASTCHANGED = [base_datetime, base_datetime], archive_month = ["2025-01", "2025-01"]
            ),
        ), :SPDCONNECTIONPOINTCONSTRAINT
    )

    # 18. SPDREGIONCONSTRAINT (regulation FCAS's region-level term, one per region/market)
    save_hive(
        DataFrame(
            REGIONID = [r for r in regions for _ in regulation_types],
            EFFECTIVEDATE = fill(test_date, n * length(regulation_types)),
            VERSIONNO = fill(1, n * length(regulation_types)),
            GENCONID = ["F_$(r)_$(bt)" for r in regions for bt in regulation_types],
            BIDTYPE = [bt for _ in regions for bt in regulation_types],
            FACTOR = fill(1.0, n * length(regulation_types)),
            LASTCHANGED = fill(base_datetime, n * length(regulation_types)),
            archive_month = fill("2025-01", n * length(regulation_types))
        ), :SPDREGIONCONSTRAINT
    )

    # 19. SPDINTERCONNECTORCONSTRAINT (RAISE6SEC's NSW1 requirement additionally nets an
    # interconnector flow term, mirroring the real F_T++ Basslink-netting pattern)
    save_hive(
        DataFrame(
            INTERCONNECTORID = ["IC1"],
            EFFECTIVEDATE = [test_date],
            VERSIONNO = [1],
            GENCONID = ["F_NSW1_RAISE6SEC"],
            FACTOR = [-1.0],
            LASTCHANGED = [base_datetime],
            archive_month = ["2025-01"]
        ), :SPDINTERCONNECTORCONSTRAINT
    )

    # 15. DISPATCHLOAD (per-unit FCAS dispatch outcomes - cleared counterpart to the
    # BIDPEROFFER_D trapezium; contingency markets get an ACTUALAVAILABILITY, regulation
    # markets carry the column empty). UIGF is a forecast only for the
    # two semi-scheduled units (BW03 Solar, BW04 Wind - see GENUNITS above) and `0.0` for
    # the scheduled coal/battery/hydro DUIDs, matching what real NEMWEB publishes. Both
    # profiles vary across intervals and stay strictly below the 100 MW REGISTEREDCAPACITY, so
    # a setter that pins a unit's ceiling to its nameplate is detectable.
    #
    # INITIALMW/RAMPUPRATE/RAMPDOWNRATE (the effective dispatch ramp rate and ramp base read by
    # read_dispatch_limits/_set_nem_dispatch_limits!) vary per interval and per DUID - a
    # per-unit, per-interval offset keyed on each DUID's position in `duids` - so a test
    # asserting a per-interval, per-unit value is capable of failing.
    #
    # AVAILABILITY (the dispatch envelope read_dispatch_limits/_set_nem_dispatch_limits! writes
    # into every device's "max_active_power" series) also varies per DUID and interval, and
    # stays strictly below the 100 MW REGISTEREDCAPACITY so the normalised fraction isn't
    # trivially 1.0. For BW03/BW04 it is deliberately kept off the UIGF profile above (a
    # different formula entirely), so a test can prove _set_nem_dispatch_limits! actually
    # overwrites the UIGF-derived "max_active_power" series rather than coinciding with it.
    uigf_for(duid, i) = duid == "BW03" ? 40.0 + i : (duid == "BW04" ? 70.0 - i : 0.0)
    dl_duids = vcat(duids, ["PUMP1", "PUMP2", "WDR1", "ASLOAD1", "ASLOAD2"])  # the loads last, so no offset moves
    m = length(dl_duids)
    duid_offset(duid) = findfirst(==(duid), dl_duids) - 1
    # Non-scheduled loads have no availability, ramp rates or scheduled energy. ASLOAD1 reports a
    # small metered INITIALMW (as KEPBL1 does in real data), which the dispatch limits must pin to 0.
    nonscheduled = ("ASLOAD1", "ASLOAD2")
    initial_mw_for(duid, i) = duid == "BW01" && i == last(intervals) ? -30.0 : duid == "ASLOAD1" ? 0.1 : duid in nonscheduled ? 0.0 : 40.0 + duid_offset(duid) + (i % 10)
    # BW04 (fast-start, T1 > 0) is in DISPATCHMODE 4 at 00:10 and 2 at 00:15, its fixed-load intervals.
    dispatch_mode_for(duid, i) = duid == "BW04" && i == 2 ? 4 : duid == "BW04" && i == 3 ? 2 : 0
    # BW04's mode times exceed its zero T2 and T4, so the NEMDE state caps them to 0.
    dispatch_mode_time_for(duid, i) = dispatch_mode_for(duid, i) == 0 ? 0 : 7
    ramp_up_rate_for(duid, i) = duid in nonscheduled ? 0.0 : 4.0 + duid_offset(duid) + (i % 5)
    ramp_down_rate_for(duid, i) = duid in nonscheduled ? 0.0 : 3.0 + duid_offset(duid) + (i % 5)
    availability_for(duid, i) = duid in nonscheduled ? 0.0 : 90.0 - 3 * duid_offset(duid) + (i % 6)
    # Regulation availability (MW) times 12 for a five-minute interval gives a rate that sits above the
    # ramp rate for some unit-intervals and below it for others, so both branches of the AGC ramp rate are tested.
    raise_availability_for(duid, i) = duid in nonscheduled ? 0.0 : 0.25 + 0.5 * (duid_offset(duid) % 3) + 0.25 * (i % 4)
    lower_availability_for(duid, i) = duid in nonscheduled ? 0.0 : 0.25 + 0.5 * ((duid_offset(duid) + 1) % 3) + 0.25 * ((i + 1) % 4)
    # AEMO *FCAS Model in NEMDE* §4.1 telemetered AGC enablement limits - strictly inside the
    # BIDPEROFFER_D RAISEREG/LOWERREG trapezium's own [20.0, 100.0] enablement span (see
    # BIDPEROFFER_D above), so set_fcas_scaling_inputs! + scale_fcas_trapezium's shrinkage is
    # detectable. Per-DUID/per-interval, mirroring the ramp-rate helpers above.
    raise_reg_enablement_min_for(duid, i) = 21.0 + duid_offset(duid) + (i % 3)
    raise_reg_enablement_max_for(duid, i) = 99.0 - duid_offset(duid) - (i % 3)
    lower_reg_enablement_min_for(duid, i) = 22.0 + duid_offset(duid) + (i % 3)
    lower_reg_enablement_max_for(duid, i) = 98.0 - duid_offset(duid) - (i % 3)
    df_dispatchload = DataFrame()
    # One interval before the first, so a run starting at the first interval has its previous row.
    for i in (first(intervals) - 1):last(intervals)
        t = base_datetime + Minute(5 * i)
        block = DataFrame(
            SETTLEMENTDATE = fill(t, m),
            RUNNO = fill(1, m),
            INTERVENTION = fill(0, m),
            DUID = dl_duids,
            DISPATCHMODE = [dispatch_mode_for(d, i) for d in dl_duids],
            DISPATCHMODETIME = [dispatch_mode_time_for(d, i) for d in dl_duids],
            INITIALMW = [initial_mw_for(d, i) for d in dl_duids],
            RAMPUPRATE = [ramp_up_rate_for(d, i) for d in dl_duids],
            RAMPDOWNRATE = [ramp_down_rate_for(d, i) for d in dl_duids],
            TOTALCLEARED = fill(50.0, m),
            AVAILABILITY = [availability_for(d, i) for d in dl_duids],
            AGCSTATUS = fill(1, m),
            RAISEREGAVAILABILITY = [raise_availability_for(d, i) for d in dl_duids],
            LOWERREGAVAILABILITY = [lower_availability_for(d, i) for d in dl_duids],
            RAISEREGENABLEMENTMIN = [raise_reg_enablement_min_for(d, i) for d in dl_duids],
            RAISEREGENABLEMENTMAX = [raise_reg_enablement_max_for(d, i) for d in dl_duids],
            LOWERREGENABLEMENTMIN = [lower_reg_enablement_min_for(d, i) for d in dl_duids],
            LOWERREGENABLEMENTMAX = [lower_reg_enablement_max_for(d, i) for d in dl_duids],
            UIGF = Union{Float64, Missing}[uigf_for(d, i) for d in dl_duids],
            archive_month = fill("2025-01", m),
        )
        for bid_type in contingency_types
            block[!, bid_type] = fill(5.0, m)
            block[!, "$(bid_type)ACTUALAVAILABILITY"] = fill(5.0, m)
        end
        for bid_type in regulation_types
            block[!, bid_type] = fill(3.0, m)
            block[!, "$(bid_type)ACTUALAVAILABILITY"] = Vector{Union{Missing, Float64}}(missing, m)
        end
        append!(df_dispatchload, block; promote = true)
    end
    if complete_inputs
        inactive = df_dispatchload.DUID .== "PUMP2"
        df_dispatchload.AVAILABILITY[inactive] .= 0.0
        df_dispatchload.INITIALMW[inactive] .= 0.0
        df_dispatchload.TOTALCLEARED[inactive] .= 0.0
    end
    save_hive(df_dispatchload, :DISPATCHLOAD)

    # 16. DISPATCHPRICE (regional FCAS clearing prices - RRP/ROP set equal to the mock's
    # single governing constraint's MARGINALVALUE, so the price-decomposition identity in
    # read_fcas_requirements/read_fcas_prices holds exactly)
    df_dispatchprice = DataFrame()
    for i in intervals
        t = base_datetime + Minute(5 * i)
        block = DataFrame(
            SETTLEMENTDATE = fill(t, n),
            RUNNO = fill(1, n),
            INTERVENTION = fill(0, n),
            REGIONID = regions,
            RRP = fill(50.0 + i, n),
            ROP = fill(50.0 + i, n),
            APCFLAG = fill(0, n),
            archive_month = fill("2025-01", n),
        )
        for bid_type in fcas_bid_types
            mv = marginal_value(bid_type)
            block[!, "$(bid_type)RRP"] = fill(mv, n)
            block[!, "$(bid_type)ROP"] = fill(mv, n)
            block[!, "$(bid_type)APCFLAG"] = fill(0, n)
        end
        append!(df_dispatchprice, block; promote = true)
    end
    save_hive(df_dispatchprice, :DISPATCHPRICE)

    # 17. MNSP offer tables and dispatch bid tracking: Basslink (BASSLINK, links BLNKTAS and BLNKVIC)
    # on trading day 2025-01-01. Two offer versions per link; the second (rebid, later OFFERDATE) is
    # the one DISPATCH_MNSPBIDTRK names for the intervals after 12:00 AEST. The period table's
    # OFFERDATETIME equals the day offer's OFFERDATE.
    let links = ["BLNKTAS", "BLNKVIC"]
        offer_dates = [DateTime(2024, 12, 31, 15, 6, 1), DateTime(2025, 1, 1, 8, 53, 38)]
        day_rows = DataFrame()
        period_rows = DataFrame()
        for link in links, (v, od) in enumerate(offer_dates)
            append!(
                day_rows,
                DataFrame(
                    SETTLEMENTDATE = [DateTime(2025, 1, 1)], OFFERDATE = [od], VERSIONNO = [1],
                    PARTICIPANTID = ["BASSLINK"], LINKID = [link],
                    ENTRYTYPE = [v == 1 ? "DAILY" : "REBID"],
                    PRICEBAND1 = [0.01], PRICEBAND2 = [40.0 * v], PRICEBAND3 = [61.0], PRICEBAND4 = [75.0],
                    PRICEBAND5 = [89.0], PRICEBAND6 = [104.0], PRICEBAND7 = [114.0], PRICEBAND8 = [200.0],
                    PRICEBAND9 = [450.0], PRICEBAND10 = [20300.0],
                    LASTCHANGED = [od], MR_FACTOR = Union{Missing, Float64}[missing], archive_month = ["2025-01"],
                );
                promote = true,
            )
            append!(
                period_rows,
                DataFrame(
                    TRADINGDATE = fill(Date(2025, 1, 1), 288), OFFERDATETIME = fill(od, 288),
                    LINKID = fill(link, 288), PERIODID = 1:288,
                    MAXAVAIL = fill(v == 1 ? 594.0 : 400.0, 288), FIXEDLOAD = Vector{Union{Missing, Float64}}(missing, 288),
                    RAMPUPRATE = fill(200.0, 288),
                    BANDAVAIL1 = fill(0.0, 288), BANDAVAIL2 = fill(100.0, 288), BANDAVAIL3 = fill(100.0, 288),
                    BANDAVAIL4 = fill(100.0, 288), BANDAVAIL5 = fill(100.0, 288),
                    BANDAVAIL6 = fill(v == 1 ? 94.0 : 0.0, 288), BANDAVAIL7 = fill(0.0, 288),
                    BANDAVAIL8 = fill(0.0, 288), BANDAVAIL9 = fill(0.0, 288), BANDAVAIL10 = fill(0.0, 288),
                    PASAAVAILABILITY = fill(594.0, 288), RECALL_PERIOD = fill(0.0, 288),
                    archive_month = fill("2025-01", 288),
                );
                promote = true,
            )
        end
        # The previous trading day (2024-12-31) has one offer, tracked for the intervals 00:05 to 04:00
        # on 2025-01-01 that the other mock tables cover.
        early_offer = DateTime(2024, 12, 30, 15, 6, 1)
        for link in links
            append!(
                day_rows,
                DataFrame(
                    SETTLEMENTDATE = [DateTime(2024, 12, 31)], OFFERDATE = [early_offer], VERSIONNO = [1],
                    PARTICIPANTID = ["BASSLINK"], LINKID = [link], ENTRYTYPE = ["DAILY"],
                    PRICEBAND1 = [0.01], PRICEBAND2 = [30.0], PRICEBAND3 = [61.0], PRICEBAND4 = [75.0],
                    PRICEBAND5 = [89.0], PRICEBAND6 = [104.0], PRICEBAND7 = [114.0], PRICEBAND8 = [200.0],
                    PRICEBAND9 = [450.0], PRICEBAND10 = [20300.0],
                    LASTCHANGED = [early_offer], MR_FACTOR = Union{Missing, Float64}[missing], archive_month = ["2024-12"],
                );
                promote = true,
            )
            append!(
                period_rows,
                DataFrame(
                    TRADINGDATE = fill(Date(2024, 12, 31), 288), OFFERDATETIME = fill(early_offer, 288),
                    LINKID = fill(link, 288), PERIODID = 1:288,
                    MAXAVAIL = fill(300.0, 288), FIXEDLOAD = Vector{Union{Missing, Float64}}(missing, 288),
                    RAMPUPRATE = fill(200.0, 288),
                    BANDAVAIL1 = fill(0.0, 288), BANDAVAIL2 = fill(100.0, 288), BANDAVAIL3 = fill(100.0, 288),
                    BANDAVAIL4 = fill(100.0, 288), BANDAVAIL5 = fill(0.0, 288),
                    BANDAVAIL6 = fill(0.0, 288), BANDAVAIL7 = fill(0.0, 288),
                    BANDAVAIL8 = fill(0.0, 288), BANDAVAIL9 = fill(0.0, 288), BANDAVAIL10 = fill(0.0, 288),
                    PASAAVAILABILITY = fill(300.0, 288), RECALL_PERIOD = fill(0.0, 288),
                    archive_month = fill("2024-12", 288),
                );
                promote = true,
            )
        end
        save_hive(day_rows, :MNSP_DAYOFFER)
        save_hive(period_rows, :MNSP_BIDOFFERPERIOD)

        # Dispatch intervals are labelled by their end: 04:05 on 2025-01-01 opens trading day period 1.
        track = DataFrame()
        for link in links, k in 1:288
            t = DateTime(2025, 1, 1, 4, 0) + Minute(5k)
            v = t >= DateTime(2025, 1, 1, 12, 0) ? 2 : 1
            append!(
                track,
                DataFrame(
                    SETTLEMENTDATE = [t], RUNNO = [1], PARTICIPANTID = ["BASSLINK"], LINKID = [link],
                    OFFERSETTLEMENTDATE = [DateTime(2025, 1, 1)], OFFEREFFECTIVEDATE = [offer_dates[v]],
                    OFFERVERSIONNO = [1], LASTCHANGED = [t], archive_month = ["2025-01"],
                );
                promote = true,
            )
        end
        for link in links, k in 1:48
            t = DateTime(2025, 1, 1) + Minute(5k)
            append!(
                track,
                DataFrame(
                    SETTLEMENTDATE = [t], RUNNO = [1], PARTICIPANTID = ["BASSLINK"], LINKID = [link],
                    OFFERSETTLEMENTDATE = [DateTime(2024, 12, 31)], OFFEREFFECTIVEDATE = [early_offer],
                    OFFERVERSIONNO = [1], LASTCHANGED = [t], archive_month = ["2025-01"],
                );
                promote = true,
            )
        end
        save_hive(track, :DISPATCH_MNSPBIDTRK)

        # Link capacity and TLFs: both links ride IC2 (NSW1 to VIC1), BLNKTAS forward and BLNKVIC reverse.
        save_hive(
            DataFrame(
                INTERCONNECTORID = ["IC2", "IC2"], LINKID = links,
                EFFECTIVEDATE = fill(DateTime(2024, 7, 1), 2), VERSIONNO = [1, 1],
                FROMREGION = ["NSW1", "VIC1"], TOREGION = ["VIC1", "NSW1"],
                FROM_REGION_TLF = [1.0, 0.9907], TO_REGION_TLF = [0.9907, 1.0],
                LHSFACTOR = [1.0, 1.0], MAXCAPACITY = [594, 478],
                archive_month = ["2025-01", "2025-01"],
            ), :MNSP_INTERCONNECTOR,
        )
    end

    if complete_inputs
        path = joinpath(hive_root, "DISPATCHCONSTRAINT")
        DuckDB.execute(conn, "CREATE TABLE complete_constraints AS SELECT * FROM read_parquet('$path/**/*.parquet', hive_partitioning = true) WHERE CONSTRAINTID NOT IN ('N_PHANTOM_TEST', 'N_ONE_PHANTOM_TERM')")
        rm(path; recursive = true)
        DuckDB.execute(conn, "COPY complete_constraints TO '$path' (FORMAT PARQUET, PARTITION_BY (archive_month))")
    end
    return DuckDB.disconnect(conn)
end

"""
    create_versioned_static_data(src_dir, dst_dir)

Copies the mock hive at `src_dir` to `dst_dir`, then adds a version effective 2025-07-01 to
`INTERCONNECTORCONSTRAINT` (IC1: `MAXMWIN` 300 instead of 500) and `DUDETAILSUMMARY` (BW01:
`CONNECTIONPOINTID` `CP_NEW` instead of `CP_BAYSW`, closing the old row at that date), so that
"as of 2025-08-01" and "as of 2025-03-01" resolve differently. The snapshot is repeated as the
archive of 2019-01 and of each month from 2025-03 to 2025-08, the months the tests read. Each of
the three tables also gets an older `2024-12` archive holding a stale, still-open version and a
later `2025-09` archive that rewrites BW01, so a read that takes an archive outside its date range
resolves it wrongly.
"""
function create_versioned_static_data(src_dir::String, dst_dir::String)
    cp(src_dir, dst_dir; force = true)
    ddb = DuckDB.DB()
    conn = DuckDB.connect(ddb)
    DuckDB.execute(conn, "SET preserve_identifier_case=true")
    function rewrite(f, table)
        table_dir = joinpath(dst_dir, table)
        df = DataFrame(DuckDB.execute(conn, "SELECT * FROM read_parquet('$table_dir/**/*.parquet', hive_partitioning=true)"))
        df = f(df)
        rm(table_dir; recursive = true)
        mkpath(table_dir)
        DuckDB.register_data_frame(conn, df, "tmp_table")
        DuckDB.execute(conn, "COPY (SELECT * FROM tmp_table) TO '$table_dir' (FORMAT 'PARQUET', PARTITION_BY (archive_month))")
        return DuckDB.unregister_table(conn, "tmp_table")
    end
    effective = DateTime(2025, 7, 1)
    rewrite("INTERCONNECTORCONSTRAINT") do df
        new = df[df.INTERCONNECTORID .== "IC1", :]
        new = copy(new)
        new.EFFECTIVEDATE .= effective
        new.MAXMWIN .= 300.0
        stale = copy(new)
        stale.EFFECTIVEDATE .= DateTime(2025, 2, 1)
        stale.VERSIONNO .= 9
        stale.MAXMWIN .= 111.0
        stale.archive_month .= "2024-12"
        revised = copy(new)
        revised.EFFECTIVEDATE .= DateTime(2025, 2, 1)
        revised.MAXMWIN .= 222.0
        revised.archive_month .= "2025-09"
        return vcat(df, new, stale, revised)
    end
    rewrite("DUDETAILSUMMARY") do df
        df = copy(df)
        df.END_DATE = Union{DateTime, Missing}[x for x in df.END_DATE]
        old = df.DUID .== "BW01"
        new = df[old, :]
        new = copy(new)
        df.END_DATE[old] .= effective
        new.START_DATE .= effective
        new.CONNECTIONPOINTID .= "CP_NEW"
        stale = copy(df[old, :])
        stale.START_DATE .= DateTime(2021, 1, 1)
        stale.END_DATE .= missing
        stale.CONNECTIONPOINTID .= "CP_STALE"
        stale.archive_month .= "2024-12"
        revised = vcat(df[old, :], new)
        revised.CONNECTIONPOINTID .= "CP_REVISED"
        revised.archive_month .= "2025-09"
        return vcat(df, new, stale, revised)
    end
    rewrite("DUDETAIL") do df
        stale = copy(df[df.DUID .== "BW01", :])
        stale.EFFECTIVEDATE .= DateTime(2025, 2, 1)
        stale.VERSIONNO .= 9
        stale.REGISTEREDCAPACITY .= 1.0
        stale.archive_month .= "2024-12"
        revised = copy(df[df.DUID .== "BW01", :])
        revised.REGISTEREDCAPACITY .= 777.0
        revised.archive_month .= "2025-09"
        return vcat(df, stale, revised)
    end
    DuckDB.disconnect(conn)
    # The registration tables are read from the archive of the date range: repeat the snapshot in each month read.
    months = ["2019-01"; ["2025-0$m" for m in 3:8]]
    for table in VERSIONED_SNAPSHOT_TABLES, month in months
        cp(joinpath(dst_dir, table, "archive_month=2025-01"), joinpath(dst_dir, table, "archive_month=$month"))
    end
    return
end

# The tables whose every monthly archive holds the whole table, read from the archive of the date range.
const VERSIONED_SNAPSHOT_TABLES = (
    "DUDETAIL", "DUDETAILSUMMARY", "GENUNITS", "DUALLOC", "STATION", "STATIONOPERATINGSTATUS",
    "INTERCONNECTOR", "INTERCONNECTORCONSTRAINT",
)


# The interconnector results the interval readers need, added to a mock hive.
function write_mock_interconnector_results(hive_root::String)
    ddb = DuckDB.DB()
    conn = DuckDB.connect(ddb)
    DuckDB.execute(conn, "SET preserve_identifier_case=true")
    interconnector_ids = ["IC$i" for i in 1:6]
    base_datetime = DateTime(2025, 1, 1, 0, 0)
    df = DataFrame()
    for i in 0:48
        t = base_datetime + Minute(5 * i)
        append!(
            df, DataFrame(
                SETTLEMENTDATE = fill(t, length(interconnector_ids)),
                INTERVENTION = fill(0, length(interconnector_ids)),
                INTERCONNECTORID = interconnector_ids,
                MWFLOW = [100.0 * k + i for k in 1:length(interconnector_ids)],
                MWLOSSES = [0.1 * k for k in 1:length(interconnector_ids)],
                METEREDMWFLOW = [100.0 * k + i for k in 1:length(interconnector_ids)],
                # Equal to the mock's static 500 MW limits, so they do not tighten any flow.
                EXPORTLIMIT = fill(500.0, length(interconnector_ids)),
                IMPORTLIMIT = fill(-500.0, length(interconnector_ids)),
                archive_month = fill("2025-01", length(interconnector_ids)),
            )
        )
    end
    DuckDB.register_data_frame(conn, df, "tmp_table")
    table_dir = joinpath(hive_root, "DISPATCHINTERCONNECTORRES")
    mkpath(table_dir)
    DuckDB.execute(conn, "COPY (SELECT * FROM tmp_table) TO '$table_dir' (FORMAT 'PARQUET', PARTITION_BY (archive_month))")
    DuckDB.unregister_table(conn, "tmp_table")
    DuckDB.disconnect(conn)
    DuckDB.close(ddb)
    return
end


# Copies the hive at `source`, rewrites `table` through the SQL `query` (one statement, or a vector
# of statements run in order, over the copy named `input`) and returns a connection to the copy,
# so each damaged cache is private to its test.
function damaged_cache(source, table, query)
    hive = joinpath(mktempdir(), "hive")
    cp(source, hive)
    path = joinpath(hive, string(table))
    conn = DuckDB.DB()
    DuckDB.execute(conn, "CREATE TABLE input AS SELECT * FROM read_parquet('$path/**/*.parquet', hive_partitioning = true)")
    for statement in (query isa AbstractString ? [query] : query)
        DuckDB.execute(conn, statement)
    end
    rm(path; recursive = true)
    DuckDB.execute(conn, "COPY input TO '$path' (FORMAT PARQUET, PARTITION_BY (archive_month))")
    DuckDB.close(conn)
    return aem_connect(HiveConfiguration(hive_location = hive, filesystem = "file"))
end


# A unit first registered at `stamp`: its summary and loss-factor rows start there, and its bids and
# dispatch rows before it are removed (`<` when `keep_boundary`, else `<=`). Returns the hive location.
function registered_from(source, duid, stamp; keep_boundary::Bool = false)
    t = "TIMESTAMP '$stamp'"
    op = keep_boundary ? "<" : "<="
    steps = [
        (:DUDETAILSUMMARY, "UPDATE input SET START_DATE = $t WHERE DUID = '$duid'"),
        (:DUDETAIL, "UPDATE input SET EFFECTIVEDATE = $t WHERE DUID = '$duid'"),
        (:BIDPEROFFER_D, "DELETE FROM input WHERE DUID = '$duid' AND INTERVAL_DATETIME <= $t"),
        (:DISPATCHLOAD, "DELETE FROM input WHERE DUID = '$duid' AND SETTLEMENTDATE $op $t"),
    ]
    for (table, query) in steps
        source = damaged_cache(source, table, query).config.hive_location
    end
    return source
end
