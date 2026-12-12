# Binding-constraint diagnosis: re-solves benchmark intervals as the batch runner does, fixes the binaries at the
# optimum and compares each generic constraint's dual with AEMO's published DISPATCHCONSTRAINT marginal value.
# Usage: julia --project=benchmarks benchmarks/diagnosis/binding_constraints.jl \
#     <intervals.txt> <out.csv> [hive]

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
const MOI = JuMP.MOI

include(joinpath(@__DIR__, "common.jl"))

function binding(db, hive, t)
    sys, container = solve_interval(db, t)
    jm = PSI.get_jump_model(container)
    fix_integers!(jm)
    JuMP.optimize!(jm)
    scale = PSY.get_base_power(sys) * AEMS.interval_hours(DISPATCH_INTERVAL)
    con = PSI.get_constraint(container, AEMS.NEMConstraintLimit(), GenericConstraint)
    replica = Dict{String, Float64}()
    for name in axes(con)[1]
        id = String(first(split(name, '@')))
        replica[id] = get(replica, id, 0.0) + JuMP.dual(con[name, 1]) / scale
    end
    first_day = Date(year(t), month(t), 1)
    path = joinpath(hive, "DISPATCHCONSTRAINT", "archive_month=$first_day", "*.parquet")
    pub = DataFrame(
        DuckDB.execute(
            db.db, """
            SELECT CONSTRAINTID, RHS, LHS, MARGINALVALUE, VIOLATIONDEGREE FROM read_parquet('$path')
            WHERE SETTLEMENTDATE = TIMESTAMP '$(Dates.format(t, "yyyy-mm-dd HH:MM:SS"))' AND INTERVENTION = 0"""
        )
    )
    published = Dict(r.CONSTRAINTID => r for r in eachrow(pub))
    rows = NamedTuple[]
    for id in union(keys(replica), keys(published))
        r = get(replica, id, NaN)
        p = haskey(published, id) ? published[id].MARGINALVALUE : NaN
        rb = isfinite(r) && abs(r) > 0.01
        pb = isfinite(p) && abs(p) > 0.01
        (rb || pb) || continue
        (rb && pb && isapprox(abs(r), abs(p); atol = 0.5)) && continue
        push!(rows, (; interval = t, constraint = id, replica_dual = r, published_marginal = p, in_replica = haskey(replica, id), in_published = haskey(published, id), published_violation = haskey(published, id) ? published[id].VIOLATIONDEGREE : NaN))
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
                append!(out, binding(db, hive, t); cols = :union)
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
