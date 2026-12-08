"""
    read_invoked_constraints(db, date_range; intervention = 0) -> DataFrame

Reads invoked constraints from `DISPATCHCONSTRAINT` over the half-open `date_range`.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= SETTLEMENTDATE < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
A `DataFrame` with one row per `(SETTLEMENTDATE, GENCONID)` containing `RHS`,
`GENCONID_EFFECTIVEDATE`, and `GENCONID_VERSIONNO`.
"""
function read_invoked_constraints(db, date_range; intervention::Integer = 0)
    run_filter = _intervention_filter(intervention)
    source = read_hive(db, :DISPATCHCONSTRAINT, date_range)
    return _query(
        db,
        """
        WITH run AS (
            SELECT SETTLEMENTDATE, CONSTRAINTID, RHS, GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO, archive_month
            FROM $source
            WHERE SETTLEMENTDATE >= ? AND SETTLEMENTDATE < ?
            $run_filter
        )
        SELECT SETTLEMENTDATE, CONSTRAINTID AS GENCONID,
               TRY_CAST(RHS AS DOUBLE) AS RHS,
               GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO
        FROM run
        QUALIFY row_number() OVER (PARTITION BY SETTLEMENTDATE, CONSTRAINTID ORDER BY archive_month DESC) = 1
        ORDER BY SETTLEMENTDATE, GENCONID
        """,
        [first(date_range), last(date_range)],
    )
end

"""
    read_constraint_definitions(db, gencon_versions) -> DataFrame

Reads the exact `GENCONDATA` definitions for the `(GENCONID, GENCONID_EFFECTIVEDATE,
GENCONID_VERSIONNO)` versions in `gencon_versions`. Versions without a cached `GENCONDATA` row are
omitted; throws an `ArgumentError` on an empty `gencon_versions`.

# Arguments
- `db`: an `AEMDB` connection.
- `gencon_versions`: `DataFrame` with `GENCONID`, `GENCONID_EFFECTIVEDATE`, and
  `GENCONID_VERSIONNO` (as returned by [`read_invoked_constraints`](@ref)).

# Returns
A `DataFrame` with `GENCONID`, `EFFECTIVEDATE`, `VERSIONNO`, `CONSTRAINTTYPE`,
`GENERICCONSTRAINTWEIGHT`, `CONSTRAINTVALUE`, `DESCRIPTION`, `LIMITTYPE`, and `SOURCE`.
"""
function read_constraint_definitions(db, gencon_versions)
    _require_invoked(gencon_versions)
    wanted = unique(select(gencon_versions, :GENCONID, :GENCONID_EFFECTIVEDATE, :GENCONID_VERSIONNO))
    table = read_hive(db, :GENCONDATA)
    return _with_registered(db, wanted, "wanted_gencon_versions") do
        return _query(
            db,
            """
            WITH gencon AS (
                SELECT GENCONID, EFFECTIVEDATE, VERSIONNO, CONSTRAINTTYPE,
                       GENERICCONSTRAINTWEIGHT, CONSTRAINTVALUE, DESCRIPTION, LIMITTYPE, SOURCE
                FROM $table
                WHERE EFFECTIVEDATE <= $(_effective_date_bound(wanted))
                  AND (GENCONID, EFFECTIVEDATE, VERSIONNO) IN (
                      SELECT GENCONID, GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO FROM wanted_gencon_versions
                  )
                QUALIFY row_number() OVER (
                    PARTITION BY GENCONID, EFFECTIVEDATE, VERSIONNO ORDER BY archive_month DESC
                ) = 1
            )
            SELECT
                g.GENCONID, g.EFFECTIVEDATE, g.VERSIONNO, g.CONSTRAINTTYPE,
                TRY_CAST(g.GENERICCONSTRAINTWEIGHT AS DOUBLE) AS GENERICCONSTRAINTWEIGHT,
                TRY_CAST(g.CONSTRAINTVALUE AS DOUBLE) AS CONSTRAINTVALUE,
                g.DESCRIPTION, g.LIMITTYPE, g.SOURCE
            FROM wanted_gencon_versions w
            INNER JOIN gencon g
                ON g.GENCONID = w.GENCONID AND g.EFFECTIVEDATE = w.GENCONID_EFFECTIVEDATE
                   AND g.VERSIONNO = w.GENCONID_VERSIONNO
            """,
        )
    end
end


"""
    read_constraint_terms(db, gencon_versions, date_range) -> DataFrame

Reads the `SPDCONNECTIONPOINTCONSTRAINT`, `SPDREGIONCONSTRAINT`, and
`SPDINTERCONNECTORCONSTRAINT` LHS terms for the exact constraint versions in `gencon_versions`,
mapping connection points to DUIDs active in `DUDETAILSUMMARY` over `date_range`. Throws an
`ArgumentError` on an empty `gencon_versions`.

# Arguments
- `db`: an `AEMDB` connection.
- `gencon_versions`: `DataFrame` with `GENCONID`, `GENCONID_EFFECTIVEDATE`, and
  `GENCONID_VERSIONNO` (as returned by [`read_invoked_constraints`](@ref)).
- `date_range`: date range used to resolve `CONNECTIONPOINTID` to `DUID` in `DUDETAILSUMMARY`.

# Returns
A long-format `DataFrame` with `GENCONID`, `EFFECTIVEDATE`, `VERSIONNO`, `TERM_KIND`, `KEY`,
`BIDTYPE`, and `FACTOR`.
"""
function read_constraint_terms(db, gencon_versions, date_range)
    _require_invoked(gencon_versions)
    start_date = first(date_range)
    end_date = last(date_range)
    wanted = unique(select(gencon_versions, :GENCONID, :GENCONID_EFFECTIVEDATE, :GENCONID_VERSIONNO))
    eff_bound = _effective_date_bound(wanted)

    cp_table = read_hive(db, :SPDCONNECTIONPOINTCONSTRAINT)
    region_table = read_hive(db, :SPDREGIONCONSTRAINT)
    ic_table = read_hive(db, :SPDINTERCONNECTORCONSTRAINT)
    as_of, through = DateTime(start_date), DateTime(end_date) - Minute(5)
    dudetailsummary_table = _read_hive_snapshot(db, :DUDETAILSUMMARY, as_of, through)

    return _with_registered(db, wanted, "wanted_gencon_versions") do
        return _query(
            db,
            """
            WITH cp AS (
                SELECT GENCONID, EFFECTIVEDATE, VERSIONNO, CONNECTIONPOINTID, BIDTYPE,
                       TRY_CAST(FACTOR AS DOUBLE) AS FACTOR
                FROM $cp_table
                WHERE EFFECTIVEDATE <= $eff_bound
                  AND (GENCONID, EFFECTIVEDATE, VERSIONNO) IN (
                      SELECT GENCONID, GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO
                      FROM wanted_gencon_versions
                  )
                QUALIFY row_number() OVER (
                    PARTITION BY CONNECTIONPOINTID, EFFECTIVEDATE, VERSIONNO, GENCONID, BIDTYPE
                    ORDER BY archive_month DESC
                ) = 1
            ),
            duids AS (
                SELECT DISTINCT CONNECTIONPOINTID, DUID
                FROM $dudetailsummary_table
                WHERE START_DATE < ? AND (END_DATE IS NULL OR END_DATE >= ?)
            )
            SELECT cp.GENCONID, cp.EFFECTIVEDATE, cp.VERSIONNO,
                   'UNIT' AS TERM_KIND, duids.DUID AS KEY, cp.BIDTYPE, cp.FACTOR
            FROM cp INNER JOIN duids ON duids.CONNECTIONPOINTID = cp.CONNECTIONPOINTID

            UNION ALL

            SELECT GENCONID, EFFECTIVEDATE, VERSIONNO, 'REGION' AS TERM_KIND, REGIONID AS KEY,
                   BIDTYPE, TRY_CAST(FACTOR AS DOUBLE) AS FACTOR
            FROM $region_table
            WHERE EFFECTIVEDATE <= $eff_bound
              AND (GENCONID, EFFECTIVEDATE, VERSIONNO) IN (
                  SELECT GENCONID, GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO
                  FROM wanted_gencon_versions
              )
            QUALIFY row_number() OVER (
                PARTITION BY REGIONID, EFFECTIVEDATE, VERSIONNO, GENCONID, BIDTYPE ORDER BY archive_month DESC
            ) = 1

            UNION ALL

            SELECT GENCONID, EFFECTIVEDATE, VERSIONNO, 'INTERCONNECTOR' AS TERM_KIND,
                   INTERCONNECTORID AS KEY, CAST(NULL AS VARCHAR) AS BIDTYPE, TRY_CAST(FACTOR AS DOUBLE) AS FACTOR
            FROM $ic_table
            WHERE EFFECTIVEDATE <= $eff_bound
              AND (GENCONID, EFFECTIVEDATE, VERSIONNO) IN (
                  SELECT GENCONID, GENCONID_EFFECTIVEDATE, GENCONID_VERSIONNO
                  FROM wanted_gencon_versions
              )
            QUALIFY row_number() OVER (
                PARTITION BY INTERCONNECTORID, EFFECTIVEDATE, VERSIONNO, GENCONID ORDER BY archive_month DESC
            ) = 1
            """,
            [through, as_of],
        )
    end
end

"""
    read_constraint_fcas_requirements(db, date_range; intervention = 0) -> DataFrame

Reads the `GENCONID` to `(REGIONID, BIDTYPE)` mapping from the cached dispatch FCAS requirement
table over `date_range`. Throws an `ArgumentError` when neither `DISPATCH_FCAS_REQ` nor
`DISPATCH_FCAS_REQ_CONSTRAINT` is cached.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
A long-format `DataFrame` with unique `(GENCONID, REGIONID, BIDTYPE)` rows, where `BIDTYPE` is a
[`BidType`](@ref).
"""
function read_constraint_fcas_requirements(db, date_range; intervention::Integer = 0)
    governed = @chain _fcas_requirement_rows(db, first(date_range), last(date_range), intervention) begin
        select(:SETTLEMENTDATE, :GENCONID, :REGIONID, :BIDTYPE)
        unique
    end
    inconsistent = @chain governed begin
        groupby([:GENCONID, :SETTLEMENTDATE])
        combine([:REGIONID, :BIDTYPE] => ((r, b) -> Ref(Set(zip(r, b)))) => :pairs)
        groupby(:GENCONID)
        combine(:pairs => (p -> Ref(unique(p))) => :pair_sets)
        subset(:pair_sets => ByRow(sets -> length(sets) > 1))
    end
    for row in eachrow(inconsistent)
        @warn "GENCONID $(row.GENCONID) governs a different (REGIONID, BIDTYPE) set at different intervals in this range; using the union." pair_sets = row.pair_sets
    end
    return @chain governed begin
        select(:GENCONID, :REGIONID, :BIDTYPE)
        unique
        transform!(:BIDTYPE => ByRow(BidType) => :BIDTYPE)
    end
end

# Upper bound for pruning the versioned reference tables. A version effective *after* the
# newest one NEMDE invoked can never satisfy the exact-equality join, and because each
# archive month only holds the versions that became effective in it, DuckDB turns this into
# partition pruning. Bounding below is not valid: a constraint invoked today can be on a
# version effective years earlier, whose rows live only in that old month's partition.
function _effective_date_bound(wanted)
    bound = maximum(skipmissing(wanted.GENCONID_EFFECTIVEDATE); init = typemin(DateTime))
    return "CAST('$bound' AS TIMESTAMP)"
end


# An empty `gencon_versions` means `DISPATCHCONSTRAINT` is not cached over the range.
function _require_invoked(gencon_versions)
    DataFrames.isempty(gencon_versions) && throw(
        ArgumentError(
            "gencon_versions is empty: no constraint was invoked over the requested range. " *
                "That means DISPATCHCONSTRAINT is not cached for it: run `populate(db, :DISPATCHCONSTRAINT, ...)` first.",
        ),
    )
    return
end
