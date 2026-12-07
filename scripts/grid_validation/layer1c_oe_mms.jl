# Layer 1c: how the OpenElectricity facility snapshot maps to the MMS registration tables.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/layer1c_oe_mms.jl [yyyy-mm-dd]
# Joins OE unit codes to MMS DUIDs (DUDETAILSUMMARY) and OE facility codes to MMS STATIONIDs, for
# the units registered on a day, and writes docs/analysis/grid-validation/layer1c-oe-mms.md.
include(joinpath(@__DIR__, "common.jl"))
using .GridValidation
using DataFrames, Dates, DuckDB, Statistics

const DAY = isempty(ARGS) ? Date(2025, 1, 15) : Date(ARGS[1])
const OE_PARQUET = joinpath(HIVE, "GRID", Dates.format(last(grid_snapshots(CONFIG)), dateformat"yyyy-mm-dd"), "raw", "facilities_nem.parquet")

function query(sql)
    db = DuckDB.DB()
    try
        return DataFrame(DuckDB.execute(db, sql))
    finally
        DuckDB.close(db)
    end
end

hive(table) = "read_parquet('$(joinpath(HIVE, table))/**/*.parquet', union_by_name = true)"

# Prefix families of MMS DUIDs that are not physical plant at one site.
function family(duid, dispatchtype, subtype)
    startswith(duid, "DG_") && return "dummy generator (DG_)"
    startswith(duid, "RT_") && return "reserve trader (RT_)"
    coalesce(subtype, "") == "WDR" && return "wholesale demand response"
    occursin(r"MNSP|^BLNK", duid) && return "MNSP interconnector unit"
    return coalesce(dispatchtype, "?")
end

function main()
    day = Dates.format(DAY, dateformat"yyyy-mm-dd")
    mms = query(
        """
        WITH s AS (
            SELECT * FROM $(hive("DUDETAILSUMMARY"))
            WHERE START_DATE <= TIMESTAMP '$day' AND END_DATE > TIMESTAMP '$day'
            QUALIFY row_number() OVER (PARTITION BY DUID ORDER BY START_DATE DESC, archive_month DESC) = 1
        ), d AS (
            SELECT DUID, REGISTEREDCAPACITY FROM $(hive("DUDETAIL"))
            WHERE EFFECTIVEDATE <= TIMESTAMP '$day'
            QUALIFY row_number() OVER (PARTITION BY DUID ORDER BY EFFECTIVEDATE DESC, VERSIONNO DESC, archive_month DESC) = 1
        ), st AS (
            SELECT STATIONID, STATIONNAME FROM $(hive("STATION"))
            QUALIFY row_number() OVER (PARTITION BY STATIONID ORDER BY archive_month DESC) = 1
        )
        SELECT s.DUID, s.STATIONID, st.STATIONNAME, s.REGIONID, s.DISPATCHTYPE, s.DISPATCHSUBTYPE,
               coalesce(d.REGISTEREDCAPACITY, 0)::DOUBLE AS mw
        FROM s LEFT JOIN d USING (DUID) LEFT JOIN st USING (STATIONID)
        """,
    )
    ever = Set(query("SELECT DISTINCT DUID FROM $(hive("DUDETAILSUMMARY"))").DUID)
    oe = query(
        "SELECT code, facility_code, name, status_id, fueltech_id, capacity_registered, latitude, longitude " *
            "FROM read_parquet('$OE_PARQUET')",
    )
    snapshot = only(query("SELECT max(data_last_seen) AS t FROM read_parquet('$OE_PARQUET')").t)

    normal(x) = uppercase(replace(String(x), r"[^A-Za-z0-9]" => ""))
    oe_by_code = Dict(String(r.code) => r for r in eachrow(oe))
    oe_by_normal = Dict(normal(r.code) => r for r in eachrow(oe))
    mms.family = family.(mms.DUID, mms.DISPATCHTYPE, mms.DISPATCHSUBTYPE)
    mms.join = [
        haskey(oe_by_code, d) ? "exact" : haskey(oe_by_normal, normal(d)) ? "normalised" : "absent" for d in mms.DUID
    ]
    found(d) = get(oe_by_code, d, get(oe_by_normal, normal(d), nothing))
    mms.oe_facility = [
        let r = found(d)
            isnothing(r) ? missing : String(r.facility_code)
        end for d in mms.DUID
    ]
    mms.oe_status = [
        let r = found(d)
            isnothing(r) ? missing : String(r.status_id)
        end for d in mms.DUID
    ]
    mms.located = [
        let r = found(d)
            !isnothing(r) && !ismissing(r.latitude)
        end for d in mms.DUID
    ]

    # 1. DUID join by family.
    by_family = combine(
        groupby(mms, :family), nrow => :units, :mw => sum => :mw,
        :join => (j -> count(==("exact"), j)) => :exact, :join => (j -> count(==("normalised"), j)) => :normalised,
        :join => (j -> count(==("absent"), j)) => :absent, :located => sum => :located,
        [:mw, :located] => ((m, l) -> pct(sum(m[l]), sum(m))) => :located_mw_pct,
    )
    sort!(by_family, :mw; rev = true)

    # 2. Physical units absent from OE.
    physical = filter(r -> r.family in ("GENERATOR", "LOAD", "BIDIRECTIONAL"), mms)
    absent = sort(filter(:join => ==("absent"), physical), :mw; rev = true)

    # 3. Facility codes against station ids, for matched units.
    matched = filter(r -> !ismissing(r.oe_facility), physical)
    matched.same_id = matched.oe_facility .== matched.STATIONID
    pairs_df = unique(matched[:, [:STATIONID, :oe_facility]])
    stations_per_facility = combine(groupby(pairs_df, :oe_facility), nrow => :stations)
    facilities_per_station = combine(groupby(pairs_df, :STATIONID), nrow => :facilities)
    grouping = DataFrame(
        matched_units = nrow(matched), facility_code_equals_stationid_pct = pct(count(matched.same_id), nrow(matched)),
        station_facility_pairs = nrow(pairs_df),
        oe_facilities_spanning_several_stations = count(>(1), stations_per_facility.stations),
        stations_split_over_several_oe_facilities = count(>(1), facilities_per_station.facilities),
    )
    split = sort(filter(:facilities => >(1), facilities_per_station), :facilities; rev = true)
    split = leftjoin(split, unique(mms[:, [:STATIONID, :STATIONNAME]]); on = :STATIONID)
    split.oe_facilities = [join(sort(unique(skipmissing(filter(:STATIONID => ==(s), matched).oe_facility))), ", ") for s in split.STATIONID]
    span = filter(:stations => >(1), stations_per_facility)
    span.stations_list = [join(sort(unique(filter(:oe_facility => ==(f), matched).STATIONID)), ", ") for f in span.oe_facility]

    # 4. OE units outside the day's MMS registrations.
    registered = Set(mms.DUID)
    registered_normal = Set(normal.(mms.DUID))
    oe.in_mms_day = [String(c) in registered || normal(c) in registered_normal for c in oe.code]
    oe.in_mms_ever = [String(c) in ever for c in oe.code]
    oe_side = combine(
        groupby(oe, :status_id), nrow => :oe_units, :in_mms_day => sum => :registered_on_day,
        :in_mms_ever => sum => :in_mms_history, :latitude => (l -> count(!ismissing, l)) => :located,
    )
    oe_unknown = sort(filter(r -> !r.in_mms_ever && r.status_id != "committed", oe), :capacity_registered; rev = true)

    report = String[
        "# Layer 1c: OpenElectricity facility snapshot against the MMS registration tables",
        "",
        "Generated by `scripts/grid_validation/layer1c_oe_mms.jl` on $(today()). OE snapshot: `facilities_nem.parquet` " *
            "(latest `data_last_seen` $(snapshot)). MMS: units registered in `DUDETAILSUMMARY` on $(DAY).",
        "",
        "## MMS units by family and their OE match (exact `code` = `DUID`, or after removing punctuation and case)",
        "", md_table(by_family; digits = 1)...,
        "",
        "## Physical MMS units absent from OE",
        "", md_table(absent[:, [:DUID, :STATIONNAME, :REGIONID, :DISPATCHTYPE, :mw]]; digits = 0)...,
        "",
        "## OE facility codes against MMS station ids (matched physical units)",
        "", md_table(grouping; digits = 1)...,
        "",
        "### MMS stations split over several OE facilities",
        "", md_table(first(split[:, [:STATIONID, :STATIONNAME, :facilities, :oe_facilities]], 30); digits = 0)...,
        "",
        "### OE facilities spanning several MMS stations",
        "", md_table(first(span, 30); digits = 0)...,
        "",
        "## OE units by status and their presence in MMS",
        "", md_table(oe_side; digits = 0)...,
        "",
        "### Operating or retired OE units never registered in the cached MMS history",
        "", md_table(first(oe_unknown[:, [:code, :facility_code, :name, :status_id, :fueltech_id, :capacity_registered]], 30); digits = 0)...,
    ]
    write_report("layer1c-oe-mms.md", report)
    println(join(report, "\n"))
    return
end

main()
