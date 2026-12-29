# Downloads the NEMWEB months `batch_run.jl` needs for a period into the local market cache, then checks them.
# Cached months are skipped, so an interrupted download resumes with the same command.
module CachePopulation

    using AustralianElectricityMarkets
    using AustralianElectricityMarketsCache: cached_months
    using AustralianElectricityMarketsData
    using Dates

    export cache_plan, uncached_months, populate_plan!

    const MNSP_OFFER_TABLES = (:MNSP_DAYOFFER, :MNSP_BIDOFFERPERIOD, :DISPATCH_MNSPBIDTRK)

    # The archive months between which AEMO publishes a table, where that is not the whole period since 2015.
    const FIRST_PUBLISHED = Dict(:DISPATCH_FCAS_REQ_CONSTRAINT => Date(2025, 6))
    const LAST_PUBLISHED = Dict(
        :DISPATCH_FCAS_REQ => Date(2025, 5),
        :MNSP_DAYOFFER => Date(2026, 7), :MNSP_BIDOFFERPERIOD => Date(2026, 7), :DISPATCH_MNSPBIDTRK => Date(2026, 6),
    )

    # Constraint definitions are published in the month they change, so a run needs every month back to the first archive.
    const DEFINITION_TABLES = (:GENCONDATA, :SPDREGIONCONSTRAINT, :SPDINTERCONNECTORCONSTRAINT, :SPDCONNECTIONPOINTCONSTRAINT)
    const FIRST_DEFINITION_MONTH = Date(2009, 7)
    const FIRST_TABLE_ARCHIVE = Date(2015, 1)

    """
        cache_plan(first_day::Date, last_day::Date) -> Vector{Pair{Symbol, Vector{Date}}}

    Lists the archive months of each `NEMDEConfiguration` table that the trading days `first_day` to
    `last_day` read. The last trading day ends at 04:00 on the next date, and MNSP offers can be dated in
    the month before. Constraint definitions go back to July 2009.

    # Arguments
    - `first_day`, `last_day`: the first and last trading day, inclusive.

    # Returns
    One `table => months` pair per table, without the tables AEMO does not publish over the period.
    """
    function cache_plan(first_day::Date, last_day::Date)
        first_day <= last_day || throw(ArgumentError("first day must not follow last day"))
        last_month = firstdayofmonth(last_day + Day(1))
        plan = Pair{Symbol, Vector{Date}}[]
        for table in table_requirements(NEMDEConfiguration())
            from = if table in DEFINITION_TABLES
                FIRST_DEFINITION_MONTH
            elseif table in MNSP_OFFER_TABLES
                firstdayofmonth(first_day) - Month(1)
            else
                firstdayofmonth(first_day)
            end
            from = max(from, get(FIRST_PUBLISHED, table, from))
            months = collect(from:Month(1):min(last_month, get(LAST_PUBLISHED, table, last_month)))
            isempty(months) || push!(plan, table => months)
        end
        return plan
    end

    """
        uncached_months(db, plan) -> Vector{Pair{Symbol, Vector{Date}}}

    Lists the months of `plan` that have no partition in the cache of `db`.

    # Arguments
    - `db`: an `AEMDB` connection.
    - `plan`: the output of [`cache_plan`](@ref).

    # Returns
    One `table => months` pair per table with a missing month.
    """
    function uncached_months(db, plan)
        pending = Pair{Symbol, Vector{Date}}[
            table => setdiff(months, cached_months(get_table(db, table)))
                for (table, months) in plan
        ]
        return filter(!isempty ∘ last, pending)
    end

    """
        populate_plan!(db, plan) -> Vector{Pair{Symbol, Vector{Date}}}

    Downloads the months of `plan` that are not cached. A repeat call downloads only what is still missing.

    # Arguments
    - `db`: an `AEMDB` connection.
    - `plan`: the output of [`cache_plan`](@ref).

    # Returns
    The months a run needs and the cache still lacks. Constraint definition months are left out: AEMO
    publishes no archive of a definition table for a month in which it did not change.
    """
    function populate_plan!(db, plan)
        pending = uncached_months(db, plan)
        # One call for every table opens each pre-2015 monthly archive once.
        legacy = Symbol[table for (table, months) in pending if first(months) < FIRST_TABLE_ARCHIVE]
        legacy_months = Date[month for (_, months) in pending for month in months if month < FIRST_TABLE_ARCHIVE]
        isempty(legacy) || populate_legacy_archive(
            db; tables = legacy, start_date = minimum(legacy_months), end_date = maximum(legacy_months),
        )
        for (table, months) in pending
            recent = filter(>=(FIRST_TABLE_ARCHIVE), months)
            isempty(recent) || populate(db, table, first(recent), last(recent))
        end
        return filter(entry -> !(first(entry) in DEFINITION_TABLES), uncached_months(db, plan))
    end

    function _print_months(plan)
        for (table, months) in plan
            span = length(months) == 1 ? "" : " to $(Dates.format(last(months), "yyyy-mm"))"
            println("  ", rpad(table, 30), Dates.format(first(months), "yyyy-mm"), span, " (", length(months), " month(s))")
        end
        return
    end

    function _parse_options(args)
        options = Dict("first" => "", "last" => "", "hive" => joinpath(homedir(), ".nemdb_cache"), "dry-run" => "false")
        iseven(length(args)) || throw(ArgumentError("options require --name value pairs; use --help"))
        for i in 1:2:length(args)
            key = startswith(args[i], "--") ? chopprefix(args[i], "--") : ""
            haskey(options, key) || throw(ArgumentError("unknown option $(args[i]); use --help"))
            options[key] = args[i + 1]
        end
        days = map(key -> tryparse(Date, options[key]), ("first", "last"))
        any(isnothing, days) && throw(ArgumentError("--first and --last are required ISO dates such as 2026-10-01"))
        dry_run = tryparse(Bool, options["dry-run"])
        isnothing(dry_run) && throw(ArgumentError("--dry-run must be true or false"))
        return (; first_day = days[1], last_day = days[2], hive = abspath(expanduser(options["hive"])), dry_run)
    end

    """
        main(args) -> Int

    Runs the command line and returns its exit code: `0` when the cache holds every month the period needs
    (or after a dry run), `1` when a month is missing.
    """
    function main(args)
        if "--help" in args || "-h" in args
            println(
                """
                Download the market data that batch_run.jl needs for a period. Cached months are skipped.

                julia --project=benchmarks benchmarks/runner/populate_cache.jl [options]

                  --first DATE      First trading day, inclusive (required)
                  --last DATE       Last trading day, inclusive (required)
                  --hive FOLDER     Local market cache, created when missing (~/.nemdb_cache)
                  --dry-run B       List the months still to download, then stop (false)
                """
            )
            return 0
        end
        options = _parse_options(args)
        plan = cache_plan(options.first_day, options.last_day)
        options.dry_run || mkpath(options.hive)
        db = aem_connect(HiveConfiguration(; hive_location = options.hive, filesystem = "file"))
        try
            pending = uncached_months(db, plan)
            println("Cache $(options.hive): ", isempty(pending) ? "nothing to download" : "months to download")
            _print_months(pending)
            options.dry_run && return 0
            missing_months = populate_plan!(db, plan)
            if isempty(missing_months)
                println("The cache holds every month needed for $(options.first_day) to $(options.last_day).")
                return 0
            end
            println(stderr, "Still missing, probably not published by AEMO yet; choose an earlier --last:")
            _print_months(missing_months)
            return 1
        finally
            close(db)
        end
    end

end # module

if abspath(PROGRAM_FILE) == @__FILE__
    exit(CachePopulation.main(ARGS))
end
