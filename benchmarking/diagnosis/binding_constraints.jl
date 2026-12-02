# Binding-constraint diagnosis: re-solves benchmark intervals as the batch runner does, fixes the binaries at the
# optimum and compares each generic constraint's dual with AEMO's published DISPATCHCONSTRAINT marginal value.
# Usage: julia --project=AustralianElectricityMarketsSimulations/test benchmarking/diagnosis/binding_constraints.jl \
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
const MARKETS = ["RAISE1SEC", "RAISE6SEC", "RAISE60SEC", "RAISE5MIN", "RAISEREG", "LOWER1SEC", "LOWER6SEC", "LOWER60SEC", "LOWER5MIN", "LOWERREG"]

function solve_interval(db, t)
    sys = nem_system(
        db, NEMDEConfiguration(); date_range = t:DISPATCH_INTERVAL:(t + 2DISPATCH_INTERVAL), intervention = 0,
        interval_flow_limits = false,
    )
    optimizer = nemde_optimizer(; output_flag = false, threads = 1)
    (; models, sequence, dispatch) = nem_dispatch_sequence(
        NEMDispatchProblem, template_nemde(), sys; optimizer, initial_time = t, name = "dispatch",
    )
    simulation = PSI.Simulation(; name = "diag", steps = 1, models, sequence, simulation_folder = mktempdir(), initial_time = t)
    PSI.build!(simulation; store_systems_in_results = false) == PSI.SimulationBuildStatus.BUILT || error("build failed")
    PSI.execute!(simulation; enable_progress_bar = false) == PSI.RunStatus.SUCCESSFULLY_FINALIZED || error("execute failed")
    container = PSI.get_optimization_container(dispatch)
    JuMP.optimize!(PSI.get_jump_model(container))
    return sys, container
end

const MOI = JuMP.MOI

# Fixes every binary or integer at its rounded optimum and drops integrality, as PSI's dual pass does.
function fix_integers!(jm)
    ints = [v for v in JuMP.all_variables(jm) if JuMP.is_binary(v) || JuMP.is_integer(v)]
    values = round.(JuMP.value.(ints))
    for (v, x) in zip(ints, values)
        JuMP.is_binary(v) && JuMP.unset_binary(v)
        JuMP.is_integer(v) && JuMP.unset_integer(v)
        JuMP.fix(v, x; force = true)
    end
    JuMP.optimize!(jm)
    return
end

function binding(db, hive, t)
    sys, container = solve_interval(db, t)
    jm = PSI.get_jump_model(container)
    fix_integers!(jm)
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
            DuckDB.DB(), """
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

function write_csv(path, df)
    open(path, "w") do io
        println(io, join(names(df), ','))
        for r in eachrow(df)
            println(io, join((string(x) for x in r), ','))
        end
    end
    return
end

function main(args = ARGS)
    intervals = DateTime.(filter(!isempty, readlines(args[1])))
    hive = length(args) >= 3 ? args[3] : joinpath(homedir(), ".nemdb_cache")
    db = aem_connect(HiveConfiguration(hive_location = hive))
    out = DataFrame()
    for t in intervals
        @info "diagnosing $t"
        try
            append!(out, binding(db, hive, t); cols = :union)
        catch err
            @warn "failed $t" exception = (err, catch_backtrace())
        end
        write_csv(args[2], out)
    end
    return
end

main()
