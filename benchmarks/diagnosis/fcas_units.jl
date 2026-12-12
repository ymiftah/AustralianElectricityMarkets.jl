# Per-unit FCAS diagnosis: re-solves benchmark intervals as the batch runner does and compares each unit's solved FCAS
# enablement and effective MaxAvail against AEMO's published DISPATCHLOAD enablement and actual availability.
# Usage: julia --project=benchmarks benchmarks/diagnosis/fcas_units.jl <intervals.txt> <out.csv> [hive]

using AustralianElectricityMarkets
using AustralianElectricityMarketsSimulations
using DataFrames
using Dates
using DuckDB
import PowerSimulations as PSI
import PowerSystems as PSY

const AEM = AustralianElectricityMarkets
const AEMS = AustralianElectricityMarketsSimulations
const JuMP = PSI.JuMP
const MARKETS = ["RAISE1SEC", "RAISE6SEC", "RAISE60SEC", "RAISE5MIN", "RAISEREG", "LOWER1SEC", "LOWER6SEC", "LOWER60SEC", "LOWER5MIN", "LOWERREG"]

include(joinpath(@__DIR__, "common.jl"))

# Solved enablement in MW per (DUID, market), summed over the capacity variables of each FCAS service.
function solved_enablement(sys, container)
    base = PSY.get_base_power(sys)
    out = Dict{Tuple{String, String}, Float64}()
    for svc in PSY.get_components(FCASService, sys)
        PSY.get_available(svc) || continue
        name = PSY.get_name(svc)
        market = string(get_bid_type(svc))
        for (vtype, meta) in ((AEMS.FCASCapacityVariable(), name), (AEMS.FCASSideCapacityVariable(), "$(name)_gen"), (AEMS.FCASSideCapacityVariable(), "$(name)_load"))
            PSI.has_container_key(container, typeof(vtype), FCASService, meta) || continue
            var = PSI.get_variable(container, vtype, FCASService, meta)
            for d in axes(var)[1]
                out[(d, market)] = get(out, (d, market), 0.0) + JuMP.value(var[d, 1]) * base
            end
        end
    end
    return out
end

# Effective MaxAvail in MW per (device, market) at `t`, summed over the offer sides.
function effective_max_avail(sys, t)
    base = PSY.get_base_power(sys)
    out = Dict{Tuple{String, String}, Float64}()
    for device in nem_dispatch_devices(sys), market in MARKETS, decremental in (false, true)
        series = AEM.fcas_effective_series_name(BidType(market), decremental)
        PSY.has_time_series(device, PSY.SingleTimeSeries, series) || continue
        value = only(PSY.get_time_series_values(PSY.SingleTimeSeries, device, series; start_time = t, len = 1))
        key = (PSY.get_name(device), market)
        out[key] = get(out, key, 0.0) + first(value) * base
    end
    return out
end

function published_fcas(db, hive, t)
    first_day = Date(year(t), month(t), 1)
    path = joinpath(hive, "DISPATCHLOAD", "archive_month=$first_day", "*.parquet")
    cols = join([MARKETS; [m * "ACTUALAVAILABILITY" for m in MARKETS]], ", ")
    df = DataFrame(
        DuckDB.execute(
            db.db, """
            SELECT DUID, $cols FROM read_parquet('$path')
            WHERE SETTLEMENTDATE = TIMESTAMP '$(Dates.format(t, "yyyy-mm-dd HH:MM:SS"))' AND INTERVENTION = 0"""
        )
    )
    return df
end

function diagnose(db, hive, t)
    sys, container = solve_interval(db, t)
    solved = solved_enablement(sys, container)
    avail = effective_max_avail(sys, t)
    published = published_fcas(db, hive, t)
    region_of = Dict(PSY.get_name(d) => PSY.get_name(PSY.get_area(PSY.get_bus(d))) for d in nem_dispatch_devices(sys))
    rows = NamedTuple[]
    for r in eachrow(published), market in MARKETS
        pub = coalesce(r[market], 0.0)
        sol = get(solved, (r.DUID, market), 0.0)
        eff = get(avail, (r.DUID, market), NaN)
        act = coalesce(r[market * "ACTUALAVAILABILITY"], NaN)
        (pub == 0 && sol == 0) && continue
        push!(rows, (; interval = t, DUID = r.DUID, region = get(region_of, r.DUID, "?"), market, published_mw = pub, solved_mw = sol, gap_mw = sol - pub, effective_max_avail_mw = eff, published_actual_avail_mw = act, in_system = haskey(region_of, r.DUID)))
    end
    return DataFrame(rows)
end

function main(args = ARGS)
    intervals = DateTime.(filter(!isempty, readlines(args[1])))
    hive = length(args) >= 3 ? args[3] : joinpath(homedir(), ".nemdb_cache")
    db = aem_connect(HiveConfiguration(hive_location = hive))
    try
        out = DataFrame()
        for t in intervals
            @info "diagnosing $t"
            try
                append!(out, diagnose(db, hive, t); cols = :union)
            catch err
                @warn "failed $t" exception = (err, catch_backtrace())
            end
            write_dataframe_csv(args[2], out)
        end
    finally
        close(db)
    end
    return
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
