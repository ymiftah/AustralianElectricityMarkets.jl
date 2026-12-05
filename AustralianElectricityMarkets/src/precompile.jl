using PrecompileTools: @compile_workload

"""
    PRECOMPILE_HIVE

Path of the mock NEMWEB cache shipped with the package, which the precompile workloads build their
systems from. It is read-only and covers 1 January 2025; `scripts/precompile_hive.jl` regenerates it.
"""
const PRECOMPILE_HIVE = normpath(joinpath(@__DIR__, "..", "data", "precompile_hive"))

# Tracked by content so that regenerating the snapshot recompiles this package and its dependents.
for (root, _, files) in walkdir(PRECOMPILE_HIVE), file in files
    Base.include_dependency(joinpath(root, file); track_content = true)
end

# Builds the regional and NEMDE systems of the shipped mock cache, as the user workflow does.
function _precompile_workload()
    isdir(PRECOMPILE_HIVE) || return
    db = aem_connect(HiveConfiguration(hive_location = PRECOMPILE_HIVE))
    try
        start = DateTime(2025, 1, 1, 0, 5)
        date_range = start:Minute(5):(start + Minute(15))
        nem_system(db, RegionalNetworkConfiguration(); date_range)
        nem_system(db, NEMDEConfiguration(); date_range)
    catch err
        throw(
            ErrorException(
                "the precompile workload failed on $PRECOMPILE_HIVE; regenerate it with " *
                    "`julia --project=AustralianElectricityMarkets/test scripts/precompile_hive.jl`: $(sprint(showerror, err))",
            ),
        )
    finally
        DuckDB.close(db.db)
    end
    return
end

@compile_workload begin
    Base.CoreLogging.with_logger(_precompile_workload, Base.CoreLogging.NullLogger())
end
