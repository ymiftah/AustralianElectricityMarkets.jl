"Whether `load` holds a load-side FCAS bid for any FCAS market."
function _offers_fcas(load)
    cost = nem_offer_cost(load)
    return !isnothing(cost) && any(b -> _fcas_bid_side(load, b) == OfferSide.LOAD, get_fcas_bids(cost))
end


"""
    _region_devices(sys, region; loads = false) -> Vector{Device}

Returns the devices in `region` contributing to a [`RegionTerm`](@ref).

# Arguments
- `sys`: the `PowerSystems.System`.
- `region`: `Area` name.
- `loads`: when `true`, also include `ControllableLoad`s carrying a load-side FCAS bid.

# Returns
`Vector{Device}` of `Generator` and `Storage` components (and qualifying `ControllableLoad`s when
`loads` is `true`) in `region`.
"""
function _region_devices(sys::PSY.System, region::AbstractString; loads::Bool = false)
    devices = Device[]
    sources = (get_components(Generator, sys), get_components(Storage, sys))
    loads && (sources = (sources..., get_components(_offers_fcas, ControllableLoad, sys)))
    for d in Iterators.flatten(sources)
        device_region(d) == region && push!(devices, d)
    end
    return devices
end


"""
    resolve_term_devices(sys, term::ConstraintTerm) -> Union{Vector{String}, Nothing}

Resolves a [`ConstraintTerm`](@ref) to the names of its contributing devices in `sys`.

# Arguments
- `sys`: the `PowerSystems.System`.
- `term`: a [`UnitTerm`](@ref), [`InterconnectorTerm`](@ref), or [`RegionTerm`](@ref).

# Returns
`nothing` if the referenced unit, interconnector, or region is absent from `sys`. Otherwise a
`Vector{String}`: the unit or interconnector name for a `UnitTerm`/`InterconnectorTerm`, or all
`Generator` and `Storage` devices in the region (plus `ControllableLoad`s with a load-side FCAS bid
for FCAS terms) for a `RegionTerm`.
"""
function resolve_term_devices(sys, term::UnitTerm)
    device = get_component(Device, sys, get_duid(term))
    return isnothing(device) ? nothing : [get_duid(term)]
end


function resolve_term_devices(sys, term::InterconnectorTerm)
    device = get_component(AreaInterchange, sys, get_interconnector(term))
    return isnothing(device) ? nothing : [get_interconnector(term)]
end


function resolve_term_devices(sys, term::RegionTerm)
    isnothing(get_component(Area, sys, get_region(term))) && return nothing
    loads = get_bid_type(term) != BidType.ENERGY
    return String[get_name(d) for d in _region_devices(sys, get_region(term); loads = loads)]
end

# Interconnector Zero constraints: one inequality per direction on a single interconnector flow,
# right-hand side zero. `(interconnector, factor)` is the term of `factor * flow <= 0`.
const _ZERO_FLOW_CONSTRAINTS = Dict{String, Tuple{String, Float64}}(
    "SVML_ZERO" => ("V-S-MNSP1", -1.0),
    "VSML_ZERO" => ("V-S-MNSP1", 1.0),
    "VT_ZERO" => ("T-V-MNSP1", -1.0),
    "TV_ZERO" => ("T-V-MNSP1", 1.0),
)


const _ZERO_FLOW_CONSTRAINTS_TABLE = DataFrame(
    GENCONID = collect(keys(_ZERO_FLOW_CONSTRAINTS)),
    INTERCONNECTOR = first.(values(_ZERO_FLOW_CONSTRAINTS)),
    FACTOR = last.(values(_ZERO_FLOW_CONSTRAINTS)),
)

const _ZERO_FLOW_EFFECTIVEDATE = Date(2013, 8, 21)

const _ZERO_FLOW_VERSIONNO = 1


# Whether a version is the recognised `2013-08-21 #1` definition of the Interconnector Zero constraints.
function _is_zero_flow_version(effective_date, version_no)
    return !ismissing(effective_date) && !ismissing(version_no) &&
        Date(effective_date) == _ZERO_FLOW_EFFECTIVEDATE && version_no == _ZERO_FLOW_VERSIONNO
end


"""
    _zero_flow_constraint_definitions(gencon_versions) -> (definitions, terms)

Builds definition and term tables for recognised Interconnector Zero constraints (`SVML_ZERO`,
`VSML_ZERO`, `VT_ZERO`, `TV_ZERO`, version `2013-08-21 #1`) in `gencon_versions`. Warns and omits
rows for unrecognised versions of those identifiers.

# Arguments
- `gencon_versions`: `DataFrame` with `GENCONID`, `GENCONID_EFFECTIVEDATE`, and
  `GENCONID_VERSIONNO`.

# Returns
`(definitions, terms)` shaped like [`read_constraint_definitions`](@ref) and
[`read_constraint_terms`](@ref).
"""
function _zero_flow_constraint_definitions(gencon_versions)
    known = subset(unique(gencon_versions), :GENCONID => ByRow(in(keys(_ZERO_FLOW_CONSTRAINTS))))
    for r in eachrow(known)
        _is_zero_flow_version(r.GENCONID_EFFECTIVEDATE, r.GENCONID_VERSIONNO) || @warn "Interconnector Zero constraint $(r.GENCONID) is invoked at an unrecognised version ($(r.GENCONID_EFFECTIVEDATE) #$(r.GENCONID_VERSIONNO)); it has no definition and is skipped"
    end
    recognised = @chain known begin
        subset([:GENCONID_EFFECTIVEDATE, :GENCONID_VERSIONNO] => ByRow(_is_zero_flow_version))
        select(:GENCONID, :GENCONID_EFFECTIVEDATE => :EFFECTIVEDATE, :GENCONID_VERSIONNO => :VERSIONNO)
        innerjoin(_ZERO_FLOW_CONSTRAINTS_TABLE; on = :GENCONID, order = :left)
    end
    definitions = @chain recognised begin
        insertcols(
            :CONSTRAINTTYPE => "<=", :GENERICCONSTRAINTWEIGHT => 1.0, :CONSTRAINTVALUE => 0.0,
            :DESCRIPTION => "Interconnector Zero: " .* recognised.INTERCONNECTOR .* " flow",
            :LIMITTYPE => "Interconnector Zero", :SOURCE => "built-in",
        )
        select(Not(:INTERCONNECTOR, :FACTOR))
    end
    terms = @chain recognised begin
        insertcols(:TERM_KIND => "INTERCONNECTOR", :BIDTYPE => missing)
        select(:GENCONID, :EFFECTIVEDATE, :VERSIONNO, :TERM_KIND, :INTERCONNECTOR => :KEY, :BIDTYPE, :FACTOR)
    end
    return definitions, terms
end


"""
    _pad_to_grid(rows, grid, initial_fill) -> (series, invoked_mask)

Reindexes `rows` onto `grid`, carrying the last known value forward across gaps.

# Arguments
- `rows`: `DataFrame` with `SETTLEMENTDATE` and `RHS`, one row per interval with a value.
- `grid`: the `DateTime` intervals to fill.
- `initial_fill`: the value before the first row.

# Returns
`(series, invoked_mask)`: both `Vector{Float64}` of `length(grid)`; `invoked_mask` is `1.0`
where a value was present, `0.0` where carried forward.
"""
function _pad_to_grid(rows, grid::Vector{DateTime}, initial_fill::Float64, stamp_idx::Dict{DateTime, Int} = Dict(t => i for (i, t) in enumerate(grid)))
    n = length(grid)
    invoked = zeros(Float64, n)
    series = Vector{Float64}(undef, n)
    has_val = falses(n)
    stamps = rows.SETTLEMENTDATE
    rhs_col = rows.RHS
    for j in eachindex(stamps)
        idx = get(stamp_idx, stamps[j], 0)
        idx == 0 && continue
        v = rhs_col[j]
        ismissing(v) && continue
        series[idx] = Float64(v)
        has_val[idx] = true
        invoked[idx] = 1.0
    end
    last_val = initial_fill
    for i in 1:n
        if has_val[i]
            last_val = series[i]
        else
            series[i] = last_val
        end
    end
    return series, invoked
end


# Absolute tolerance (MW) on `0 == RHS` for an equality constraint with an empty left-hand side.
const _VACUOUS_EQ_TOLERANCE = 1.0e-6

# The sense of a GENCONDATA `CONSTRAINTTYPE`; only "<=", ">=" and "=" are defined.
function _constraint_sense(gencon_id, constraint_type)
    isequal(constraint_type, "<=") && return ConstraintSense.LE
    isequal(constraint_type, ">=") && return ConstraintSense.GE
    isequal(constraint_type, "=") && return ConstraintSense.EQ
    throw(
        ArgumentError(
            "GENCONDATA $gencon_id has CONSTRAINTTYPE $(repr(constraint_type)); expected \"<=\", \">=\" or \"=\"",
        ),
    )
end

# Whether `0 sense rhs` holds at every invoked interval; a missing RHS never qualifies.
function _is_vacuous(gencon_id, constraint_type, rhs)
    sense = _constraint_sense(gencon_id, constraint_type)
    any(ismissing, rhs) && return false
    return all(rhs) do r
        sense == ConstraintSense.LE ? r >= 0 :
            sense == ConstraintSense.GE ? r <= 0 : abs(r) <= _VACUOUS_EQ_TOLERANCE
    end
end


# A term dropped from a built or skipped constraint, a skipped constraint version and a staged one.
const _DroppedTerm = @NamedTuple{constraint::String, kind::String, key::String, bid_type::String, factor::Float64}
const _SkippedConstraint = @NamedTuple{constraint::String, reason::String, missing::Vector{String}}
const _EmptyRegionTerm = @NamedTuple{constraint_name::String, region::String, bid_type::BidType}
const _StagedConstraint = @NamedTuple{
    gc::GenericConstraint, contributing_devices::Vector{Device},
    rhs_series::Vector{Float64}, invoked_series::Vector{Float64},
}


# The components of `sys` a constraint term can name, found by name once per build.
struct _TermLookup{S}
    sys::S
    devices::Dict{String, Device}
    areas::Set{String}
    interchanges::Dict{String, AreaInterchange}
    region_devices::Dict{Tuple{String, Bool}, Vector{Device}}  # `_region_devices` scans every device
end

function _TermLookup(sys)
    return _TermLookup(
        sys,
        Dict{String, Device}(get_name(d) => d for d in get_components(Device, sys)),
        Set{String}(get_name(a) for a in get_components(Area, sys)),
        Dict{String, AreaInterchange}(get_name(d) => d for d in get_components(AreaInterchange, sys)),
        Dict{Tuple{String, Bool}, Vector{Device}}(),
    )
end


# Whether a term row's key is absent from `sys`; keyed on `TERM_KIND` only, never builds a term.
function _key_missing(lookup::_TermLookup, row)
    row.TERM_KIND == "UNIT" && return !haskey(lookup.devices, row.KEY)
    row.TERM_KIND == "REGION" && return !(row.KEY in lookup.areas)
    return !haskey(lookup.interchanges, row.KEY)
end


# What resolving the terms of one constraint version against `sys` found.
mutable struct _TermScan
    terms::Vector{ConstraintTerm}
    devices::Vector{Device}
    skip_reason::Union{Nothing, Symbol}  # the kind of the first unresolved term
    missing_keys::Vector{String}
    dropped::Vector{_DroppedTerm}
    unskippable::Bool  # an unresolved term that forces a skip
end

_TermScan() = _TermScan(ConstraintTerm[], Device[], nothing, String[], _DroppedTerm[], false)


# A unit term whose DUID is absent from `sys` is dropped, and the constraint skipped when no term remains.
function _scan_unit_term!(scan::_TermScan, lookup::_TermLookup, row, versioned_name)
    term = UnitTerm(row.KEY, BidType(row.BIDTYPE), row.FACTOR)
    device = get(lookup.devices, get_duid(term), nothing)
    if isnothing(device)
        isnothing(scan.skip_reason) && (scan.skip_reason = :unknown_duid)
        push!(scan.missing_keys, row.KEY)
        push!(
            scan.dropped,
            (constraint = versioned_name, kind = "UNIT", key = row.KEY, bid_type = row.BIDTYPE, factor = row.FACTOR),
        )
        return
    end
    push!(scan.terms, term)
    push!(scan.devices, device)
    return
end


# A region term is never dropped: a region aggregate is never zero. One with no device is recorded in
# `empty_region_terms`, which fails the build.
function _scan_region_term!(scan::_TermScan, lookup::_TermLookup, row, versioned_name, empty_region_terms)
    bid_type = BidType(row.BIDTYPE)
    if !(row.KEY in lookup.areas)
        isnothing(scan.skip_reason) && (scan.skip_reason = :unknown_region)
        push!(scan.missing_keys, row.KEY)
        scan.unskippable = true
        return
    end
    loads = bid_type != BidType.ENERGY
    region_devices = get!(() -> _region_devices(lookup.sys, row.KEY; loads), lookup.region_devices, (row.KEY, loads))
    names = String[get_name(d) for d in region_devices]
    isempty(names) && push!(
        empty_region_terms, (constraint_name = versioned_name, region = row.KEY, bid_type = bid_type),
    )
    push!(scan.terms, RegionTerm(row.KEY, bid_type, row.FACTOR, names))
    # Not a name-based re-lookup: `Device` is ambiguous by name across concrete types (e.g. an
    # interconnector's own `AreaInterchange` vs. a same-named `Line`), so this reuses the typed result.
    append!(scan.devices, region_devices)
    return
end


# An interconnector term is never dropped: a flow is not zero when unmodelled.
function _scan_interconnector_term!(scan::_TermScan, lookup::_TermLookup, row)
    interchange = get(lookup.interchanges, row.KEY, nothing)
    if isnothing(interchange)
        isnothing(scan.skip_reason) && (scan.skip_reason = :unknown_interconnector)
        push!(scan.missing_keys, row.KEY)
        scan.unskippable = true
        return
    end
    push!(scan.terms, InterconnectorTerm(row.KEY, row.FACTOR))
    push!(scan.devices, interchange)
    return
end


# Resolves every term row of one constraint version against `lookup`.
function _scan_constraint_terms(lookup::_TermLookup, term_rows, versioned_name, empty_region_terms)
    scan = _TermScan()
    for row in eachrow(term_rows)
        if scan.unskippable
            # Once the constraint is bound to be skipped, keep scanning only to list every missing key.
            _key_missing(lookup, row) && push!(scan.missing_keys, row.KEY)
        elseif row.TERM_KIND == "UNIT"
            _scan_unit_term!(scan, lookup, row, versioned_name)
        elseif row.TERM_KIND == "REGION"
            _scan_region_term!(scan, lookup, row, versioned_name, empty_region_terms)
        else
            _scan_interconnector_term!(scan, lookup, row)
        end
    end
    return scan
end


# The constraint versions of one build: what was staged, skipped or dropped, and what to report.
struct _ConstraintBuild
    added::Vector{String}
    skipped::Vector{_SkippedConstraint}
    dropped::Vector{_DroppedTerm}  # terms dropped from built constraints
    vacuous::Vector{_DroppedTerm}  # terms dropped from constraints skipped as vacuous
    missing_weight::Vector{String}
    empty_region_terms::Vector{_EmptyRegionTerm}
    staged::Vector{_StagedConstraint}
end

function _ConstraintBuild()
    return _ConstraintBuild(
        String[], _SkippedConstraint[], _DroppedTerm[], _DroppedTerm[], String[], _EmptyRegionTerm[], _StagedConstraint[],
    )
end


# Stages one constraint version: skips it (`no_definition`, `no_terms`, an unresolved term or a vacuous
# constraint) or builds its `GenericConstraint` and series for the write. `inputs` holds the definitions,
# terms, invoked rows and FCAS requirements grouped by version, and the dispatch grid.
function _stage_constraint!(build::_ConstraintBuild, lookup::_TermLookup, inputs, key)
    gencon_id = key.GENCONID
    version_key = (gencon_id, key.GENCONID_EFFECTIVEDATE, key.GENCONID_VERSIONNO)
    versioned_name = "$(gencon_id)@$(string(key.GENCONID_EFFECTIVEDATE))#$(key.GENCONID_VERSIONNO)"
    if !haskey(inputs.definitions, version_key)
        push!(build.skipped, (constraint = versioned_name, reason = "no_definition", missing = String[]))
        return
    end
    if !haskey(inputs.terms, version_key)
        push!(build.skipped, (constraint = versioned_name, reason = "no_terms", missing = String[]))
        return
    end
    def = only(eachrow(inputs.definitions[version_key]))
    scan = _scan_constraint_terms(lookup, inputs.terms[version_key], versioned_name, build.empty_region_terms)

    # Under :drop only unit terms are dropped, and a constraint left with no term is skipped.
    # One whose terms were all dropped has a zero left-hand side: skipped as vacuous if satisfiable.
    if !scan.unskippable && scan.skip_reason == :unknown_duid && isempty(scan.terms) &&
            _is_vacuous(gencon_id, def.CONSTRAINTTYPE, inputs.invoked[version_key].RHS)
        push!(build.skipped, (constraint = versioned_name, reason = "vacuous_unknown_duid", missing = unique(scan.missing_keys)))
        append!(build.vacuous, scan.dropped)
        return
    end
    if scan.unskippable || (!isnothing(scan.skip_reason) && isempty(scan.terms))
        push!(build.skipped, (constraint = versioned_name, reason = String(scan.skip_reason), missing = unique(scan.missing_keys)))
        return
    end
    append!(build.dropped, scan.dropped)

    sense = _constraint_sense(gencon_id, def.CONSTRAINTTYPE)
    # GENCONID alone, not the version triple - fcas_requirements has no version to match
    # against on recent data, so every version of a GENCONID gets the same attribution.
    requirements = if haskey(inputs.requirements, (gencon_id,))
        [
            FCASRequirement(r.REGIONID, r.BIDTYPE)
                for r in eachrow(inputs.requirements[(gencon_id,)])
        ]
    else
        FCASRequirement[]
    end

    raw_rows = inputs.invoked[version_key]
    constraint_rows = issorted(raw_rows.SETTLEMENTDATE) ? raw_rows : sort(raw_rows, :SETTLEMENTDATE)
    default_rhs_mw = coalesce(def.CONSTRAINTVALUE, first(constraint_rows.RHS))
    rhs_series_mw, invoked_series = _pad_to_grid(constraint_rows, inputs.grid, default_rhs_mw, inputs.stamp_idx)
    ismissing(def.GENERICCONSTRAINTWEIGHT) && push!(build.missing_weight, versioned_name)
    gc = GenericConstraint(;
        name = versioned_name,
        sense = sense,
        rhs = default_rhs_mw,
        constraint_weight = coalesce(def.GENERICCONSTRAINTWEIGHT, 1.0),
        description = coalesce(def.DESCRIPTION, ""),
        gencon_id = gencon_id,
        limit_type = def.LIMITTYPE,
        source = def.SOURCE,
        effective_date = def.EFFECTIVEDATE,
        version_no = def.VERSIONNO,
        terms = scan.terms,
        fcas_requirements = requirements,
    )
    push!(
        build.staged,
        (
            gc = gc, contributing_devices = unique(scan.devices), rhs_series = rhs_series_mw,
            invoked_series = invoked_series,
        ),
    )
    push!(build.added, versioned_name)
    return
end


# The `$DUID` constraint rows of the fixed loadings of available devices of `sys`: unit offer data, not generic constraints.
function _fixed_load_constraint_rows(sys, fixed)
    available_duids = Set(get_name(d) for d in get_components(Device, sys) if get_available(d))
    return @chain fixed begin
        subset(:DUID => ByRow(in(available_duids)))
        select(:DUID => ByRow(duid -> "\$" * duid) => :GENCONID, :INTERVAL_DATETIME => :SETTLEMENTDATE)
        unique
    end
end


# Throws an `ArgumentError` when an invoked stamp falls outside `grid`.
function _check_invoked_on_grid(invoked, grid)
    unaligned = setdiff(Set(invoked.SETTLEMENTDATE), Set(grid))
    if !isempty(unaligned)
        shown = sort(collect(unaligned))[1:min(3, length(unaligned))]
        throw(
            ArgumentError(
                "nem constraints: $(length(unaligned)) invoked SETTLEMENTDATE(s) fall outside date_range's grid " *
                    "(e.g. $(join(shown, ", "))); check that date_range's step matches the cache's real dispatch cadence",
            ),
        )
    end
    return
end


# The definitions and long-format terms of the constraint versions `gencon_versions`, with the built-in
# Interconnector Zero constraints for versions GENCONDATA does not define.
function _read_constraint_definitions(db, gencon_versions, date_range)
    definitions = read_constraint_definitions(db, gencon_versions)
    terms_long = read_constraint_terms(db, gencon_versions, date_range)
    # Only versions GENCONDATA does not define: a published definition always wins.
    undefined = antijoin(
        gencon_versions, definitions;
        on = [:GENCONID, :GENCONID_EFFECTIVEDATE => :EFFECTIVEDATE, :GENCONID_VERSIONNO => :VERSIONNO],
        matchmissing = :notequal,
    )
    zero_definitions, zero_terms = _zero_flow_constraint_definitions(undefined)
    if !isempty(zero_definitions)
        definitions = vcat(definitions, zero_definitions; cols = :union)
        terms_long = vcat(terms_long, zero_terms; cols = :union)
    end
    return definitions, terms_long
end


# Warns about what the build skipped, dropped or defaulted, and throws an `ArgumentError` on a region term
# with no device. Returns the skipped-constraint report and the dropped terms.
function _report_constraint_build(build::_ConstraintBuild, db::AEMDB, date_range, n_versions)
    skipped_report = DataFrame(build.skipped)
    if !isempty(build.skipped)
        reason_counts = @chain skipped_report begin
            groupby(:reason)
            combine(nrow => :n)
            sort(:reason)
        end
        @warn "nem constraints: skipped $(nrow(skipped_report)) of $n_versions invoked constraint versions (by reason: $(join(("$(r.reason)=$(r.n)" for r in eachrow(reason_counts)), ", "))); see get_skipped_constraints" reason_counts
    end

    # A dropped DUID registered in the window is a unit the build left out; one that is not was retired or not yet registered.
    dropped = sort(DataFrame(vcat(build.dropped, build.vacuous)), :constraint; alg = MergeSort)
    registered = Readers.registered_duids(db, dropped.key, date_range)
    transform!(dropped, :key => ByRow(in(registered)) => :registered)

    if !isempty(build.dropped)
        @warn "nem constraints: built $(length(unique(getfield.(build.dropped, :constraint)))) constraint(s) without $(length(build.dropped)) unit term(s) whose DUID is absent from sys; see get_dropped_terms"
    end
    if !isempty(build.missing_weight)
        @warn "nem constraints: $(length(build.missing_weight)) constraint(s) have a NULL GENERICCONSTRAINTWEIGHT and were given constraint_weight = 1.0: $(build.missing_weight)"
    end
    if !isempty(build.empty_region_terms)
        # string(bid_type), not "$bid_type" - @scoped_enum overrides Base.show (see bid_types.jl).
        detail = join(
            (
                "constraint=$(e.constraint_name) region=$(e.region) bid_type=$(string(e.bid_type))"
                    for e in build.empty_region_terms
            ), "; ",
        )
        throw(
            ArgumentError(
                "nem constraints: $(length(build.empty_region_terms)) RegionTerm(s) resolved to a region with no Generator/Storage in sys: $detail.",
            ),
        )
    end
    return skipped_report, dropped
end


# Writes the staged constraints and their series to `sys`, hoisting runchecks across the batch.
function _write_constraints!(sys::PSY.System, staged, timestamps, resolution)
    runchecks = PSY.get_runchecks(sys)
    _set_runchecks_quietly!(sys, false)
    try
        for entry in staged
            PSY.add_service!(sys, entry.gc, entry.contributing_devices)
            entry.gc.rhs = add_time_series!(
                sys, entry.gc,
                single_series(NEM_CONSTRAINT_SERIES.rhs, timestamps, entry.rhs_series, resolution),
            )
            entry.gc.invoked = add_time_series!(
                sys, entry.gc,
                single_series(NEM_CONSTRAINT_SERIES.invoked, timestamps, entry.invoked_series, resolution),
            )
        end
    finally
        _set_runchecks_quietly!(sys, runchecks)
    end
    return
end


"""
    add_nem_constraints!(sys, db, date_range; intervention::Integer = 0) -> (added, skipped)

Reads invoked constraints over `date_range` and attaches one [`GenericConstraint`](@ref) per
`(GENCONID, EFFECTIVEDATE, VERSIONNO)` version to `sys`, recording skipped constraints, dropped unit
terms, missing intervals, and defaulted weights in the system's [`NEMBuildReport`](@ref). Throws an
`ArgumentError` without modifying `sys` on misaligned timestamps or empty region terms; a repeat
call on the same system throws when a constraint is already attached.

# Arguments
- `sys`: the `PowerSystems.System`.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
`(added, skipped)`: `added::Vector{String}` of attached constraint names, and
`skipped::Dict{String, Symbol}` mapping skipped constraint names to `:no_definition`, `:no_terms`,
`:unknown_duid`, `:vacuous_unknown_duid`, `:unknown_region`, or `:unknown_interconnector`.
"""
function add_nem_constraints!(sys, db, date_range; intervention::Integer = 0)
    return _add_nem_constraints!(sys, db, date_range; intervention)
end

function _add_nem_constraints!(sys, db, date_range; intervention::Integer = 0, fixed_loads::Union{Nothing, DataFrame} = nothing)
    _require_cached(db, :DISPATCHCONSTRAINT)
    isnothing(fixed_loads) && _require_cached(db, :BIDPEROFFER_D; context = "the constraint build reads FIXEDLOAD from it.")
    # `date_range`'s N+1 timestamps label N interval starts, matching `read_fcas_bids`/`set_demand!`'s half-open convention.
    grid = _dispatch_grid(date_range)
    invoked_all = read_invoked_constraints(db, date_range; intervention)
    modelled = _fixed_load_constraint_rows(sys, something(fixed_loads, read_fixed_loads(db, date_range)))
    missing_intervals = setdiff(grid, invoked_all.SETTLEMENTDATE)
    if isempty(invoked_all) && isempty(modelled)
        set_build_report!(sys, NEMBuildReport(; missing_constraint_intervals = missing_intervals))
        @warn "No constraints invoked over $date_range; nothing added."
        return String[], Dict{String, Symbol}()
    end
    invoked = antijoin(invoked_all, modelled; on = [:GENCONID, :SETTLEMENTDATE])
    if isempty(invoked)
        set_build_report!(sys, NEMBuildReport(; missing_constraint_intervals = missing_intervals))
        return String[], Dict{String, Symbol}()
    end
    _check_invoked_on_grid(invoked, grid)

    gencon_versions = unique(select(invoked, :GENCONID, :GENCONID_EFFECTIVEDATE, :GENCONID_VERSIONNO))
    definitions, terms_long = _read_constraint_definitions(db, gencon_versions, date_range)
    inputs = (;
        definitions = groupby(definitions, [:GENCONID, :EFFECTIVEDATE, :VERSIONNO]),
        terms = groupby(terms_long, [:GENCONID, :EFFECTIVEDATE, :VERSIONNO]),
        # Grouped by the full (GENCONID, EFFECTIVEDATE, VERSIONNO) triple, not GENCONID alone: two
        # versions must never be merged into one constraint's invoked or rhs series.
        invoked = groupby(invoked, [:GENCONID, :GENCONID_EFFECTIVEDATE, :GENCONID_VERSIONNO]),
        # Deliberately GENCONID alone: DISPATCH_FCAS_REQ_CONSTRAINT carries no version columns, so a
        # requirement attaches to every version of its GENCONID.
        requirements = groupby(read_constraint_fcas_requirements(db, date_range; intervention), :GENCONID),
        grid,
        stamp_idx = Dict(t => i for (i, t) in enumerate(grid)),
    )

    lookup = _TermLookup(sys)
    build = _ConstraintBuild()
    for key in eachrow(gencon_versions)
        _stage_constraint!(build, lookup, inputs, key)
    end
    skipped_report, dropped = _report_constraint_build(build, db, date_range, nrow(gencon_versions))

    # sys is mutated only past this point - every throw above leaves it untouched.
    set_build_report!(
        sys,
        NEMBuildReport(;
            skipped_constraints = skipped_report,
            missing_constraint_intervals = missing_intervals,
            defaulted_constraint_weights = build.missing_weight,
            dropped_terms = dropped,
        ),
    )
    _write_constraints!(sys, build.staged, grid, step(date_range))
    return build.added, Dict{String, Symbol}(r.constraint => Symbol(r.reason) for r in build.skipped)
end
