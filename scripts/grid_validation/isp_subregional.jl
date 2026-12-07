# ISP layer: the ISP sub-regional aggregation of the open-data grid against the 2026 ISP PLEXOS model.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/isp_subregional.jl [hive [report [date]]]
#
# `ISPSubregionalConfiguration` labels every grid bus with an ISP node and reduces the nodal branches that cross
# each ISP line to one equivalent. This script reads the same ISP cache (`populate_isp(config, source_dir)` builds
# it; `populate_iasr(config, workbook)` adds the IASR tables the system reads) and checks, with no fitting: the structure
# of the reduction, the line ratings in the system (IASR limits by default) against PLEXOS `Max Flow` and
# `Min Flow` and the IASR flow path transfer capability, the node capacities against ISP generators and batteries,
# the IASR loss equations beside the reduced resistances, the IASR sub-regional reference nodes against the bus
# labelling, and the bus labelling of units held out of the seeds. `hive` defaults to `AEM_HIVE` or
# `~/.nemdb_cache`, `report` to `docs/analysis/grid-validation/isp-subregional.md` and `date` to 2025-01-15; further
# `key=path` arguments replace the shipped CSVs for a test grid (`overrides`, `node_overrides`, `connection_points`)
# or set the IASR workbook (`iasr`, default `<hive>/ISP/2026/archives/2026-isp-inputs-and-assumptions-workbook.xlsm`;
# the IASR sections are skipped when it is absent).
module ISPSubregionalValidation

    include(joinpath(@__DIR__, "common.jl"))
    using .GridValidation
    using AustralianElectricityMarkets
    using AustralianElectricityMarketsData: iasr_line_flow_paths, read_iasr_flow_paths, read_iasr_loss_equations, read_iasr_reference_nodes, read_iasr_transfer_capability
    using Chain
    using DataFrames
    using Dates
    using DuckDB
    using Logging
    import AustralianElectricityMarkets as AEM
    import PowerSystems as PSY

    # First day of the first ISP year (2026-27): the date every PLEXOS property is resolved at.
    const HORIZON = Date(2026, 7, 1)
    const HELD_OUT_SHARE = 0.2
    const HELD_OUT_SEED = 2026
    const LINE_PROPERTIES = ["Loss Incr", "Loss Incr Back", "Loss Base", "Marginal Loss Factor"]
    const IASR_FILE = joinpath("ISP", "2026", "archives", "2026-isp-inputs-and-assumptions-workbook.xlsm")
    # The PLEXOS line `Max Flow` and `Min Flow` rows are tagged to a timeslice named `<region> <suffix>`.
    const CONDITION_OF_SUFFIX = ["Hot Day" => "peak_demand", "Typical Summer" => "summer_typical", "Winter" => "winter_reference"]
    # PLEXOS line => IASR flow paths of the transfer capability table (limits are summed when there are several) and the
    # flow path of the loss table (the path itself, or the line's own name when it maps to several), from the map that
    # `populate_iasr` stores in the cache. A line with no row, such as the future Marinus, has no IASR flow path.
    function iasr_line_map(lines)
        links = iasr_line_flow_paths()
        return [
            (line = l, paths = String.(links.flow_path[links.plexos_line .== l]), loss = count(==(l), links.plexos_line) == 1 ? only(links.flow_path[links.plexos_line .== l]) : (l in links.plexos_line ? l : ""))
                for l in lines
        ]
    end

    # ---------------------------------------------------------------------------------------------------------------
    # PLEXOS property resolution over the raw cache tables.

    "Run `sql` on the `schema` of the ISP cache database `path`, opened read-only, and return a `DataFrame`."
    function _isp_sql(path::AbstractString, schema::AbstractString, sql::AbstractString)::DataFrame
        conn = DuckDB.DB(path; readonly = true)
        try
            return DataFrame(DuckDB.execute(conn, replace(sql, "{schema}" => schema)))
        finally
            DuckDB.close(conn)
        end
    end

    # Whether a timeslice `Include` expression of the form `M<item>[,<item>...]` (items a month or an `a-b` range)
    # contains `month`. Other expressions (day or hour slices) never match.
    function _month_expression_matches(expression::AbstractString, month::Integer)::Bool
        m = match(r"^M(.+)$", strip(expression))
        isnothing(m) && return false
        for item in strip.(split(m.captures[1], ','))
            range = match(r"^(\d+)-(\d+)$", item)
            if !isnothing(range)
                parse(Int, range.captures[1]) <= month <= parse(Int, range.captures[2]) && return true
            elseif tryparse(Int, item) == month
                return true
            end
        end
        return false
    end

    # Object ids of the active timeslices (an `Include` value of -1) that contain the month of `at`. A slice without
    # a text expression matches by its own name, `M<month>`; an active slice with neither never matches.
    function _matched_timeslices(path::AbstractString, schema::AbstractString, at::Date)::Set{String}
        rows = _isp_sql(
            path, schema, """
            SELECT CAST(o.object_id AS VARCHAR) AS object_id, o.name, CAST(d.value AS VARCHAR) AS value, tx.value AS expression
            FROM {schema}.t_data d
            JOIN {schema}.t_membership m ON m.membership_id = d.membership_id
            JOIN {schema}.t_class cc ON cc.class_id = m.child_class_id
            JOIN {schema}.t_property p ON p.property_id = d.property_id
            JOIN {schema}.t_object o ON o.object_id = m.child_object_id
            LEFT JOIN {schema}.t_text tx ON tx.data_id = d.data_id
            WHERE cc.name = 'Timeslice' AND p.name = 'Include'
            """
        )
        month = Dates.month(at)
        matched = Set{String}()
        for g in groupby(rows, :object_id)
            any(==("-1"), skipmissing(g.value)) || continue
            expressions = collect(skipmissing(g.expression))
            name = first(g.name)
            hit = isempty(expressions) ? tryparse(Int, replace(name, r"^M" => "")) == month && occursin(r"^M\d+$", name) :
                any(e -> _month_expression_matches(e, month), expressions)
            hit && push!(matched, first(g.object_id))
        end
        return matched
    end

    # The winner among `records` (a DataFrame of one object's rows of one property) at `at`. A row applies when its
    # value is numeric, its band is `band`, its date window holds, and it is untagged or tagged to a matched
    # timeslice. Applicable rows rank: timeslice-tagged first, then the latest `date_from` (undated last), then the
    # smallest data id. With none applicable the property default applies; a row tagged to a Data File or Variable
    # never applies and marks the value `trace`.
    function _resolve_records(records::AbstractDataFrame, default, matched::Set{String}, at::Date; band::Int = 1)
        n = nrow(records)
        stamp = DateTime(at)
        applicable = Int[]
        for (i, r) in enumerate(eachrow(records))
            ismissing(r.value) && continue
            r.band == band || continue
            (!ismissing(r.date_from) && r.date_from > stamp) && continue
            (!ismissing(r.date_to) && r.date_to < stamp) && continue
            tags = ismissing(r.tag_objects) ? String[] : split(r.tag_objects, ',')
            (isempty(tags) || any(in(matched), tags)) && push!(applicable, i)
        end
        if isempty(applicable)
            traced = any(r -> !ismissing(r.tag_classes) && occursin(r"Data File|Variable", r.tag_classes), eachrow(records))
            traced && return (; value = missing, source = "trace", n_records = n)
            return (; value = default, source = n == 0 ? "default (no record)" : "default (no applicable record)", n_records = n)
        end
        key(i) = (
            ismissing(records.tag_objects[i]) ? 1 : 0, ismissing(records.date_from[i]) ? 1 : 0,
            ismissing(records.date_from[i]) ? 0 : -Dates.value(records.date_from[i]),
            something(tryparse(Int, string(records.data_id[i])), typemax(Int)),
        )
        winner = argmin(map(key, applicable))
        return (; value = records.value[applicable[winner]], source = "record", n_records = n)
    end

    """
        plexos_properties(path, schema, class, names, at; band = 1) -> DataFrame

    Resolve the numeric properties `names` of every object of PLEXOS class `class` at date `at` from the
    scenario `schema` of the ISP cache at `path`. Properties are those of the object's membership in the System
    collection; a record applies when its band is `band` (a record without a band row is band 1), its date window
    holds at `at` and it is untagged or tagged to a timeslice active in the month of `at`; a timeslice-tagged record
    beats an untagged one, then the latest `date_from` wins, then the smallest data id; with no applicable record the
    property default is used. Values tagged to a Data File or Variable (traces) are not read: their `source` is
    `trace`. Line `Max Flow` and `Min Flow` are not resolved here: see [`plexos_line_limits`](@ref).

    The result has one row per object and name: `object`, `property`, `value`, `source` (`record`, `default (...)` or
    `trace`) and `n_records`, the number of rows the object holds for the property.
    """
    function plexos_properties(path::AbstractString, schema::AbstractString, class::AbstractString, names, at::Date; band::Int = 1)::DataFrame
        names = String.(collect(names))
        quoted = join(["'" * replace(n, "'" => "''") * "'" for n in names], ", ")
        objects = _isp_sql(
            path, schema, """
            SELECT o.name FROM {schema}.t_object o JOIN {schema}.t_class c ON c.class_id = o.class_id
            WHERE c.name = '$class' ORDER BY o.name"""
        )
        defaults = _isp_sql(
            path, schema, """
            SELECT p.name, any_value(p.default_value) AS default_value
            FROM {schema}.t_property p
            JOIN {schema}.t_collection col ON col.collection_id = p.collection_id
            JOIN {schema}.t_class pc ON pc.class_id = col.parent_class_id
            JOIN {schema}.t_class cc ON cc.class_id = col.child_class_id
            WHERE pc.name = 'System' AND cc.name = '$class' AND p.name IN ($quoted) GROUP BY p.name"""
        )
        default_of = Dict{String, Union{Float64, Missing}}(
            String(n) => ismissing(d) ? missing : something(tryparse(Float64, strip(string(d))), missing) for (n, d) in zip(defaults.name, defaults.default_value)
        )
        records = _isp_sql(
            path, schema, """
            SELECT CAST(d.data_id AS VARCHAR) AS data_id, o.name AS object, p.name AS property, TRY_CAST(d.value AS DOUBLE) AS value,
                   CAST(df.date AS TIMESTAMP) AS date_from, CAST(dt.date AS TIMESTAMP) AS date_to,
                   COALESCE(TRY_CAST(b.band_id AS INTEGER), 1) AS band,
                   (SELECT string_agg(CAST(tg.object_id AS VARCHAR), ',') FROM {schema}.t_tag tg WHERE tg.data_id = d.data_id) AS tag_objects,
                   (SELECT string_agg(tc.name, ',') FROM {schema}.t_tag tg JOIN {schema}.t_object tob ON tob.object_id = tg.object_id
                        JOIN {schema}.t_class tc ON tc.class_id = tob.class_id WHERE tg.data_id = d.data_id) AS tag_classes
            FROM {schema}.t_data d
            JOIN {schema}.t_membership m ON m.membership_id = d.membership_id
            JOIN {schema}.t_collection col ON col.collection_id = m.collection_id
            JOIN {schema}.t_class pc ON pc.class_id = col.parent_class_id
            JOIN {schema}.t_class cc ON cc.class_id = m.child_class_id
            JOIN {schema}.t_property p ON p.property_id = d.property_id
            JOIN {schema}.t_object o ON o.object_id = m.child_object_id
            LEFT JOIN {schema}.t_date_from df ON df.data_id = d.data_id
            LEFT JOIN {schema}.t_date_to dt ON dt.data_id = d.data_id
            LEFT JOIN {schema}.t_band b ON b.data_id = d.data_id
            WHERE pc.name = 'System' AND cc.name = '$class' AND p.name IN ($quoted)"""
        )
        matched = _matched_timeslices(path, schema, at)
        by_key = Dict(
            (String(k.object), String(k.property)) => g for (k, g) in pairs(groupby(records, [:object, :property]))
        )
        empty = records[1:0, :]
        rows = NamedTuple{(:object, :property, :value, :source, :n_records), Tuple{String, String, Union{Float64, Missing}, String, Int}}[]
        for object in objects.name, name in names
            resolved = _resolve_records(get(by_key, (String(object), name), empty), get(default_of, name, missing), matched, at; band)
            push!(rows, (; object = String(object), property = name, resolved...))
        end
        return DataFrame(rows)
    end

    """
        plexos_line_limits(path, schema, at) -> DataFrame

    The `Max Flow` and `Min Flow` of every PLEXOS line in force at date `at`, per system condition. Each row of these
    properties is tagged to a timeslice object named `<region> Hot Day`, `<region> Typical Summer` or
    `<region> Winter`, which gives the condition (`peak_demand`, `summer_typical`, `winter_reference`). Per line,
    property and condition the rows with no `date_from` or one not after `at` (and no `date_to` before it) apply, and
    the latest `date_from` wins, an undated row being the earliest. Columns: `line`, `condition`, `max_flow`,
    `min_flow` (MW, `missing` when no row applies).
    """
    function plexos_line_limits(path::AbstractString, schema::AbstractString, at::Date)::DataFrame
        rows = _isp_sql(
            path, schema, """
            SELECT o.name AS line, p.name AS property, TRY_CAST(d.value AS DOUBLE) AS value, tob.name AS timeslice,
                   CAST(df.date AS TIMESTAMP) AS date_from, CAST(dt.date AS TIMESTAMP) AS date_to
            FROM {schema}.t_data d
            JOIN {schema}.t_membership m ON m.membership_id = d.membership_id
            JOIN {schema}.t_collection col ON col.collection_id = m.collection_id
            JOIN {schema}.t_class pc ON pc.class_id = col.parent_class_id
            JOIN {schema}.t_class cc ON cc.class_id = m.child_class_id
            JOIN {schema}.t_property p ON p.property_id = d.property_id
            JOIN {schema}.t_object o ON o.object_id = m.child_object_id
            JOIN {schema}.t_tag tg ON tg.data_id = d.data_id
            JOIN {schema}.t_object tob ON tob.object_id = tg.object_id
            JOIN {schema}.t_class tc ON tc.class_id = tob.class_id AND tc.name = 'Timeslice'
            LEFT JOIN {schema}.t_date_from df ON df.data_id = d.data_id
            LEFT JOIN {schema}.t_date_to dt ON dt.data_id = d.data_id
            WHERE pc.name = 'System' AND cc.name = 'Line' AND p.name IN ('Max Flow', 'Min Flow')"""
        )
        stamp = DateTime(at)
        condition_of(name) = something(findfirst(p -> endswith(name, first(p)), CONDITION_OF_SUFFIX), 0)
        found = Dict{Tuple{String, String, String}, Tuple{DateTime, Float64}}()
        for r in eachrow(rows)
            ismissing(r.value) && continue
            k = condition_of(r.timeslice)
            k == 0 && continue
            (!ismissing(r.date_from) && r.date_from > stamp) && continue
            (!ismissing(r.date_to) && r.date_to < stamp) && continue
            key = (String(r.line), String(r.property), last(CONDITION_OF_SUFFIX[k]))
            rank = ismissing(r.date_from) ? DateTime(0) : DateTime(r.date_from)
            haskey(found, key) && first(found[key]) >= rank && continue
            found[key] = (rank, r.value)
        end
        out = DataFrame(line = String[], condition = String[], max_flow = Union{Float64, Missing}[], min_flow = Union{Float64, Missing}[])
        for line in sort(unique(String(r.line) for r in eachrow(rows))), (_, condition) in CONDITION_OF_SUFFIX
            get_value(p) = haskey(found, (line, p, condition)) ? last(found[(line, p, condition)]) : missing
            push!(out, (line, condition, get_value("Max Flow"), get_value("Min Flow")))
        end
        return out
    end

    # One column per property of `plexos_properties`, values and sources.
    function _wide(props::DataFrame, name::AbstractString)
        sub = props[props.property .== name, :]
        return DataFrame(object = sub.object, value = sub.value, source = sub.source, n_records = sub.n_records)
    end

    # ---------------------------------------------------------------------------------------------------------------
    # Checks.

    # A deterministic shuffle (xorshift) of `v`, so the held-out draw is reproducible without the Random stdlib.
    function _shuffle(v::AbstractVector, seed::Integer)
        state = UInt64(seed) * 0x9e3779b97f4a7c15 + 0x01
        next() = (state ⊻= state << 13; state ⊻= state >> 7; state ⊻= state << 17; state)
        out = collect(v)
        for i in length(out):-1:2
            j = Int(next() % UInt64(i)) + 1
            out[i], out[j] = out[j], out[i]
        end
        return out
    end

    # The buses, branches, placement, ISP tables and bus labelling of the configuration's topology.
    function _topology(db, cfg, units, date_range)
        topo = AEM.RegionModel._isp_topology(db, cfg, units, AEM.RegionModel._isp_mnsp_ids(db, date_range), date_range)
        snapshot = cfg.snapshot
        lines = AEM.RegionModel._lines_in_service(read_grid_lines(db; snapshot), date_range)
        transformers = read_grid_transformers(db; snapshot)
        unit_nodes = read_isp_unit_nodes(db; cfg.scenario)
        overrides = AEM._read_isp_node_overrides(cfg.node_overrides)
        node_map = AEM._isp_node_bus_map(topo.buses, lines, transformers, topo.placement, topo.nodes, unit_nodes, overrides)
        return (; topo..., lines, transformers, unit_nodes, overrides, node_map, scenario = cfg.scenario, cutsets = AEM._read_isp_line_cutsets(cfg.line_cutsets))
    end

    # Structure of the reduction: per ISP line, the crossing nodal branches, and the labelling statistics.
    function structure_tables(db, t)
        pair(a, b) = a < b ? (a, b) : (b, a)
        voltage = Dict{Int, Float64}(zip(t.buses.bus_id, t.buses.voltage_kv))
        substation = Dict{Int, String}(zip(t.buses.bus_id, t.buses.substation_id))
        isp_lines = read_isp_lines(db; scenario = t.scenario)
        by_pair = Dict{Tuple{String, String}, Vector{Int}}()
        for (i, r) in enumerate(eachrow(isp_lines))
            push!(get!(by_pair, pair(r.node_from, r.node_to), Int[]), i)
        end
        # The branches of each ISP line as the builder assigns them: voltage and end substations.
        mnsp = Set{String}(t.equivalents.isp_line[t.equivalents.mnsp])
        crossing = Dict{Int, Vector{String}}()
        ends = Dict{Int, Vector{String}}()
        orphans = Set{Tuple{String, String}}()
        for df in (t.lines, t.transformers), r in eachrow(df)
            a, b = t.node_of_id[r.from_bus], t.node_of_id[r.to_bus]
            a == b && continue
            haskey(by_pair, pair(a, b)) || (push!(orphans, pair(a, b)); continue)
            i, _ = AEM.RegionModel._isp_branch_line(by_pair[pair(a, b)], isp_lines.line, t.cutsets, mnsp, substation[r.from_bus], substation[r.to_bus])
            i == 0 && continue
            kv = sort([voltage[r.from_bus], voltage[r.to_bus]]; rev = true)
            push!(get!(crossing, i, String[]), kv[1] == kv[2] ? string(round(Int, kv[1])) : "$(round(Int, kv[1]))/$(round(Int, kv[2]))")
            push!(get!(ends, i, String[]), "$(substation[r.from_bus])-$(substation[r.to_bus])")
        end
        eq = t.equivalents
        lines = DataFrame(
            isp_line = eq.isp_line, node_from = eq.node_from, node_to = eq.node_to,
            crossing_branches = eq.n_branches, dc_links = eq.n_dc_links,
            voltages_kv = [join(sort(unique(get(crossing, i, String[])); rev = true), ", ") for i in 1:nrow(eq)],
            branch_substations = [join(sort(get(ends, i, String[])), ", ") for i in 1:nrow(eq)],
            rating_mva = eq.rating_mva, x_pu = eq.x_pu, r_pu = eq.r_pu,
            flag = [
                r.mnsp ? (r.n_absorbed > 0 ? "HVDC (MNSP); $(r.n_absorbed) branch(es) absorbed by MNSP" : "HVDC (MNSP)") :
                    (ismissing(r.x_pu) ? (r.n_dc_links > 0 ? "DC link only" : "NOT BUILT: NO CROSSING BRANCH") : "") for r in eachrow(eq)
            ],
        )
        unmatched = DataFrame(
            node_a = String[], node_b = String[], branches = Int[], voltages_kv = String[],
        )
        for (a, b) in sort!(collect(orphans))
            v = String[]
            for df in (t.lines, t.transformers), r in eachrow(df)
                pair(t.node_of_id[r.from_bus], t.node_of_id[r.to_bus]) == (a, b) || continue
                kv = sort([voltage[r.from_bus], voltage[r.to_bus]]; rev = true)
                push!(v, kv[1] == kv[2] ? string(round(Int, kv[1])) : "$(round(Int, kv[1]))/$(round(Int, kv[2]))")
            end
            push!(unmatched, (a, b, length(v), join(sort(unique(v); rev = true), ", ")))
        end
        per_node = @chain t.node_map begin
            groupby(:isp_node)
            combine(
                nrow => :buses,
                :method => (m -> count(==("seed"), m)) => :seed,
                :method => (m -> count(==("override"), m)) => :override,
                :method => (m -> count(==("propagated"), m)) => :propagated,
                :method => (m -> count(==("reference"), m)) => :reference,
            )
            leftjoin(select(t.nodes, :node => :isp_node, :region), _; on = :isp_node)
            sort(:isp_node)
        end
        for c in (:buses, :seed, :override, :propagated, :reference)
            per_node[!, c] = coalesce.(per_node[!, c], 0)
        end
        return (; lines, unmatched, per_node)
    end

    # Per node: the region share of demand that the nodal LOAD_PARTICIPATION weights give.
    function demand_table(db, t, snapshot)
        participation = leftjoin(t.buses, read_load_participation(db; snapshot); on = [:bus_id, :region], makeunique = true)
        dropmissing!(participation, :weight)
        participation.node = [t.node_of[n] for n in participation.bus_name]
        model = combine(groupby(participation, :node), :weight => sum => :model_share)
        out = leftjoin(select(t.nodes, :node, :region), model; on = :node)
        out.model_share = coalesce.(out.model_share, 0.0)
        out.region = [ismissing(r) ? "" : AEM._isp_region_id(r) for r in out.region]
        for g in groupby(out, :region)
            total = sum(g.model_share)
            g.model_share .= total > 0 ? g.model_share ./ total : g.model_share
        end
        return select(sort(out, :node), :node, :region, :model_share)
    end

    # Registered MW of units placed on each node against the summed ISP capacity of existing generators and batteries.
    function capacity_table(db, t, units, scenario, path, schema)
        gen = plexos_properties(path, schema, "Generator", ["Max Capacity", "Units"], HORIZON)
        bat = plexos_properties(path, schema, "Battery", ["Max Power", "Units"], HORIZON)
        capacity = DataFrame(unit = String[], class = String[], node = String[], mw = Float64[])
        unit_nodes = Dict((u, c) => n for (u, c, n) in zip(t.unit_nodes.unit, t.unit_nodes.class, t.unit_nodes.node))
        for (class, props, cap_name) in (("Generator", gen, "Max Capacity"), ("Battery", bat, "Max Power"))
            cap, units_on = _wide(props, cap_name), _wide(props, "Units")
            count_of = Dict(zip(units_on.object, units_on.value))
            for r in eachrow(cap)
                (ismissing(r.value) || !haskey(unit_nodes, (r.object, class))) && continue
                n = coalesce(get(count_of, r.object, 1.0), 1.0)
                n > 0 || continue
                push!(capacity, (r.object, class, unit_nodes[(r.object, class)], r.value * n))
            end
        end
        isp_duids = Set(lowercase.(t.unit_nodes.unit))
        bus_node = t.node_of
        mw = Dict(String(d) => _capacity(u) for (d, u) in zip(units.DUID, eachrow(units)))
        placed = DataFrame(
            duid = String.(t.placement.DUID), node = [get(bus_node, b, "") for b in t.placement.bus_name],
            method = String.(t.placement.method),
        )
        placed.mw = [get(mw, d, 0.0) for d in placed.duid]
        placed.generator = [get(Dict(String(d) => String(coalesce(k, "")) for (d, k) in zip(units.DUID, units.DISPATCHTYPE)), d, "") == "GENERATOR" for d in placed.duid]
        placed.matches_isp = [lowercase(d) in isp_duids for d in placed.duid]
        placed = placed[placed.generator .& (placed.node .!= ""), :]
        # DG_ and RT_ units are synthetic placeholders without an ISP counterpart.
        placed.synthetic = startswith.(placed.duid, "DG_") .| startswith.(placed.duid, "RT_")
        registered = combine(
            groupby(placed, :node), nrow => :units,
            [:mw, :synthetic] => ((m, k) -> sum(m[.!k])) => :registered_mw,
            [:mw, :synthetic] => ((m, k) -> sum(m[k])) => :synthetic_mw,
            [:mw, :matches_isp, :synthetic] => ((m, k, y) -> sum(m[k .& .!y])) => :registered_matched_mw,
        )
        placed_names = Set(lowercase.(placed.duid[.!placed.synthetic]))
        capacity.matched = [lowercase(u) in placed_names for u in capacity.unit]
        plexos = combine(
            groupby(capacity, :node), :mw => sum => :plexos_mw, nrow => :plexos_objects,
            [:mw, :matched] => ((m, k) -> sum(m[k])) => :plexos_matched_mw,
        )
        out = leftjoin(select(t.nodes, :node), registered; on = :node)
        out = leftjoin(out, plexos; on = :node)
        for c in (:units, :registered_mw, :synthetic_mw, :registered_matched_mw, :plexos_objects, :plexos_mw, :plexos_matched_mw)
            out[!, c] = coalesce.(out[!, c], 0)
        end
        out.matched_over_plexos = [p > 0 ? r / p : missing for (r, p) in zip(out.registered_matched_mw, out.plexos_matched_mw)]
        return select(
            sort(out, :node), :node, :units, :registered_matched_mw, :plexos_matched_mw, :matched_over_plexos,
            :registered_mw, :synthetic_mw, :plexos_objects, :plexos_mw,
        )
    end

    function _capacity(u)::Float64
        for c in (:REGISTEREDCAPACITY, :MAXCAPACITY)
            hasproperty(u, c) || continue
            v = u[c]
            ismissing(v) && continue
            v isa Real && return Float64(v)
            parsed = tryparse(Float64, string(v))
            isnothing(parsed) || return parsed
        end
        return 0.0
    end

    # Per region: a fixed-seed 20% of the units that seed the bus labelling are removed from the placement and the
    # labelling is recomputed; a held-out unit is correct when its bus takes the node PLEXOS gives the unit.
    function held_out_table(t)
        node_region = Dict(String(n) => AEM._isp_region_id(r) for (n, r) in zip(t.nodes.node, t.nodes.region) if !ismissing(r))
        plexos_node = Dict(lowercase(u) => n for (u, n) in zip(t.unit_nodes.unit, t.unit_nodes.node))
        bus_region = Dict(zip(t.buses.bus_name, t.buses.region))
        candidates = DataFrame(duid = String[], bus_name = String[], region = String[], node = String[])
        for r in eachrow(t.placement)
            r.method == "fallback" && continue
            node = get(plexos_node, lowercase(r.DUID), nothing)
            (isnothing(node) || get(node_region, node, nothing) != get(bus_region, r.bus_name, nothing)) && continue
            push!(candidates, (String(r.DUID), String(r.bus_name), bus_region[r.bus_name], node))
        end
        rows = NamedTuple[]
        for region in sort(unique(candidates.region))
            pool = sort(candidates[candidates.region .== region, :], :duid)
            k = max(1, round(Int, HELD_OUT_SHARE * nrow(pool)))
            order = _shuffle(1:nrow(pool), HELD_OUT_SEED + sum(codeunits(region)))
            held = pool[order[1:min(k, nrow(pool))], :]
            remaining = t.placement[[!(String(d) in held.duid) for d in t.placement.DUID], :]
            relabelled = AEM._isp_node_bus_map(t.buses, t.lines, t.transformers, remaining, t.nodes, t.unit_nodes, t.overrides)
            label = Dict(zip(relabelled.bus_name, relabelled.isp_node))
            how = Dict(zip(relabelled.bus_name, relabelled.method))
            correct = [label[b] == n for (b, n) in zip(held.bus_name, held.node)]
            free = [how[b] in ("propagated", "reference") for b in held.bus_name]
            push!(
                rows, (;
                    region, seed_units = nrow(pool), held_out = nrow(held), correct = count(correct), correct_pct = pct(count(correct), nrow(held)),
                    bus_still_seeded = count(.!free), propagated_held_out = count(free), propagated_correct = count(correct .& free),
                    propagated_correct_pct = pct(count(correct .& free), count(free)),
                ),
            )
        end
        return DataFrame(rows)
    end

    # Per ISP line and condition: PLEXOS limits in force, the IASR limits of the mapped flow paths (summed when a line
    # maps to several) and the summed nodal rating. `capability` is `nothing` without the IASR workbook.
    function line_limit_table(limits::DataFrame, eq::DataFrame, capability::Union{Nothing, DataFrame}, system::DataFrame, condition::AbstractString)
        rating = Dict(zip(eq.isp_line, eq.rating_mva))
        in_system = Dict(r.line => r for r in eachrow(system))
        iasr_limit(paths, direction, condition) = isempty(paths) ? missing : sum(
                only(capability.limit_mw[(capability.flow_path .== p) .& (capability.direction .== direction) .& (capability.condition .== condition)]) for p in paths
            )
        out = DataFrame(
            line = String[], condition = String[], system_source = Union{String, Missing}[], system_rating_mva = Union{Float64, Missing}[],
            system_forward = Union{Float64, Missing}[], system_reverse = Union{Float64, Missing}[], plexos_max_flow = Union{Float64, Missing}[], plexos_min_flow = Union{Float64, Missing}[],
            iasr_paths = String[], iasr_forward = Union{Float64, Missing}[], iasr_reverse = Union{Float64, Missing}[],
            plexos_matches_iasr = String[], rating_mva = Union{Float64, Missing}[],
            rating_over_plexos_max = Union{Float64, Missing}[], rating_over_iasr_max = Union{Float64, Missing}[],
        )
        for m in iasr_line_map(sort(unique(limits.line))), g in groupby(limits[limits.line .== m.line, :], :condition)
            r = only(eachrow(g))
            fwd = isnothing(capability) ? missing : iasr_limit(m.paths, "forward", r.condition)
            rev = isnothing(capability) ? missing : iasr_limit(m.paths, "reverse", r.condition)
            agree = ismissing(fwd) || ismissing(rev) || ismissing(r.max_flow) || ismissing(r.min_flow) ? "n/a" : (abs(r.max_flow - fwd) <= 0.5 && abs(-r.min_flow - rev) <= 0.5 ? "yes" : "no")
            rt = get(rating, m.line, missing)
            plexos_max = ismissing(r.max_flow) || ismissing(r.min_flow) ? missing : max(r.max_flow, -r.min_flow)
            iasr_max = ismissing(fwd) || ismissing(rev) ? missing : max(fwd, rev)
            ratio(num, den) = ismissing(num) || ismissing(den) || den <= 0 ? missing : num / den
            sys = r.condition == condition ? get(in_system, m.line, nothing) : nothing
            sys_value(f) = isnothing(sys) ? missing : getproperty(sys, f)
            push!(out, (m.line, r.condition, sys_value(:limit_source), sys_value(:rating_mva), sys_value(:forward_mw), sys_value(:reverse_mw), r.max_flow, r.min_flow, join(m.paths, " + "), fwd, rev, agree, rt, ratio(rt, plexos_max), ratio(rt, iasr_max)))
        end
        return out
    end

    # Per ISP line: reduced resistance against the IASR quadratic loss coefficient. With loss = a F + b F^2 (MW) a lossy
    # line of resistance r on base S has loss r F^2 / S, so the implied r is b S.
    function loss_table(eq::DataFrame, losses::Union{Nothing, DataFrame}, plexos_loss::DataFrame, base_mva::Real, system::DataFrame)
        out = select(eq, :isp_line, :node_from, :node_to, :r_pu)
        map_of = Dict(m.line => m.loss for m in iasr_line_map(eq.isp_line))
        in_system = Dict(r.line => r for r in eachrow(system))
        out.loss_source = [haskey(in_system, l) ? in_system[l].loss_source : missing for l in out.isp_line]
        out.system_r_pu = [haskey(in_system, l) ? in_system[l].r_pu : missing for l in out.isp_line]
        out.iasr_path = [get(map_of, l, "") for l in out.isp_line]
        if !isnothing(losses)
            by_path = Dict(zip(losses.flow_path, eachrow(losses)))
            row(p) = get(by_path, p, nothing)
            out.iasr_nodes_agree = [isnothing(row(p)) ? "n/a" : ((row(p).from_node, row(p).to_node) == (a, b) ? "yes" : "no") for (p, a, b) in zip(out.iasr_path, out.node_from, out.node_to)]
            out.iasr_b = [isnothing(row(p)) ? missing : row(p).quadratic_coefficient for p in out.iasr_path]
            out.iasr_r_pu = [ismissing(b) ? missing : base_mva * b for b in out.iasr_b]
            out.r_over_iasr_r = [ismissing(i) || i <= 0 || ismissing(r) ? missing : r / i for (r, i) in zip(out.r_pu, out.iasr_r_pu)]
            out.system_over_iasr_r = [ismissing(i) || i <= 0 || ismissing(r) ? missing : r / i for (r, i) in zip(out.system_r_pu, out.iasr_r_pu)]
            out.iasr_a = [isnothing(row(p)) ? missing : row(p).linear_coefficient for p in out.iasr_path]
        end
        out = leftjoin(out, plexos_loss; on = :isp_line => :object)
        for c in names(plexos_loss, Not(:object))
            all(v -> ismissing(v) || v == 0, out[!, c]) && select!(out, Not(c))
        end
        return select(out, Not(:node_from, :node_to))
    end

    # The lines of the built system: where each limit and resistance came from, the rating and the directional limits in MW.
    function system_line_table(sys)
        base = PSY.get_base_power(sys)
        out = DataFrame(
            line = String[], kind = String[], limit_source = Union{String, Missing}[], loss_source = Union{String, Missing}[],
            rating_mva = Float64[], forward_mw = Union{Float64, Missing}[], reverse_mw = Union{Float64, Missing}[], r_pu = Union{Float64, Missing}[],
        )
        for l in PSY.get_components(PSY.Line, sys)
            ext = PSY.get_ext(l)
            push!(
                out, (
                    PSY.get_name(l), "AC", get(ext, "limit_source", missing), get(ext, "loss_source", missing), base * PSY.get_rating(l),
                    get(ext, "flow_limit_from_to_mw", missing), get(ext, "flow_limit_to_from_mw", missing), PSY.get_r(l),
                )
            )
        end
        for l in PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys)
            lim = PSY.get_active_power_limits_from(l)
            push!(out, (PSY.get_name(l), "DC", get(PSY.get_ext(l), "limit_source", missing), missing, base * max(lim.max, -lim.min), base * lim.max, -base * lim.min, missing))
        end
        return sort!(out, :line)
    end

    # Per IASR reference node: the buses at substations whose name contains the reference substation (case-insensitive)
    # and the ISP node label they carry; the bus nearest the IASR voltage is the one judged.
    function reference_node_table(t, substations::DataFrame, reference_nodes::DataFrame)
        names_lower = lowercase.(coalesce.(substations.name, ""))
        out = DataFrame(
            isp_node = String[], reference_node = String[], substations = Int[], buses = Int[], bus_labels = String[],
            nearest_bus = String[], nearest_label = String[], status = String[],
        )
        for r in eachrow(reference_nodes)
            m = match(r"^(.*?)\s+(\d+(?:\.\d+)?)\s*kV$", r.reference_node)
            base, kv = isnothing(m) ? (r.reference_node, NaN) : (String(m.captures[1]), parse(Float64, m.captures[2]))
            subs = substations[occursin.(lowercase(base), names_lower), :]
            buses = t.buses[in.(t.buses.substation_id, Ref(Set(subs.substation_id))), :]
            if nrow(buses) == 0
                push!(out, (r.isp_node, r.reference_node, nrow(subs), 0, "", "", "", "no substation match"))
                continue
            end
            labels = [t.node_of[b] for b in buses.bus_name]
            counts = sort(collect(Dict(l => count(==(l), labels) for l in unique(labels))); by = p -> (-last(p), first(p)))
            nearest = isnan(kv) ? 1 : argmin(abs.(buses.voltage_kv .- kv))
            status = labels[nearest] == r.isp_node ? "ok" : "label differs"
            push!(out, (r.isp_node, r.reference_node, nrow(subs), nrow(buses), join(["$l:$n" for (l, n) in counts], ", "), "$(buses.bus_name[nearest]) @ $(round(Int, buses.voltage_kv[nearest])) kV", labels[nearest], status))
        end
        return out
    end

    # ---------------------------------------------------------------------------------------------------------------
    # Report.

    """
        main(; hive, report, date, configuration, iasr) -> String

    Run every check on the grid and ISP caches under `hive` and write the markdown `report` (by default
    `docs/analysis/grid-validation/isp-subregional.md`). `iasr` is the path of the IASR workbook, by default the one
    under `hive`; the IASR sections are skipped when no such file exists. Returns the report path.
    """
    function main(; hive::AbstractString = HIVE, report::Union{Nothing, AbstractString} = nothing, date::Date = Date(2025, 1, 15), configuration = nothing, iasr::Union{Nothing, AbstractString} = nothing)::String
        config = HiveConfiguration(; hive_location = hive, filesystem = "file")
        path = AEM.AustralianElectricityMarketsCache.isp_cache_path(config)
        isfile(path) || error("no ISP cache at $path; run `populate_isp(config, source_dir)` (AustralianElectricityMarketsData) first")
        cfg = isnothing(configuration) ? ISPSubregionalConfiguration() : configuration
        schema = AEM.AustralianElectricityMarketsCache.isp_scenario_schema(cfg.scenario)
        db = aem_connect(config)
        date_range = DateTime(date, Time(0, 5)):Minute(5):DateTime(date, Time(1, 0))
        units = read_units(db, date_range)
        sys = with_logger(NullLogger()) do
            nem_system(db, cfg; date_range)
        end
        t = _topology(db, cfg, units, date_range)
        n_ac = length(PSY.get_components(PSY.Line, sys))
        n_dc = length(PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys))
        n_bus = length(PSY.get_components(PSY.ACBus, sys))
        structure = structure_tables(db, t)

        iasr_path = something(iasr, joinpath(hive, IASR_FILE))
        have_iasr = isfile(iasr_path)
        capability = have_iasr ? read_iasr_transfer_capability(iasr_path) : nothing
        loss_equations = have_iasr ? read_iasr_loss_equations(iasr_path) : nothing
        reference_nodes = have_iasr ? read_iasr_reference_nodes(iasr_path) : nothing
        eq = structure.lines
        system_lines = system_line_table(sys)
        ratings = line_limit_table(plexos_line_limits(path, schema, HORIZON), eq, capability, system_lines, String(cfg.condition))
        lineprops = plexos_properties(path, schema, "Line", LINE_PROPERTIES, HORIZON)
        plexos_loss = DataFrame(object = sort(unique(lineprops.object)))
        for name in LINE_PROPERTIES
            col = _wide(lineprops, name)
            plexos_loss = leftjoin(plexos_loss, select(col, :object, :value => Symbol(name)); on = :object)
        end
        base_mva = PSY.get_base_power(sys)
        loss = loss_table(eq, loss_equations, plexos_loss, base_mva, system_lines)
        references = have_iasr ? reference_node_table(t, read_grid_substations(db; cfg.snapshot), reference_nodes) : nothing

        demand = demand_table(db, t, cfg.snapshot)
        capacity = capacity_table(db, t, units, cfg.scenario, path, schema)
        held = held_out_table(t)

        missing_lines = eq.isp_line[startswith.(eq.flag, "NOT BUILT")]
        fallback = t.node_map[t.node_map.method .== "reference", :]
        lines = String[
            "# ISP sub-regional aggregation against the 2026 ISP PLEXOS model",
            "",
            "Generated by `scripts/grid_validation/isp_subregional.jl` on $(today()). `nem_system(db, ISPSubregionalConfiguration(); date_range)` " *
                "over $(first(date_range)) to $(last(date_range)) on scenario `$(cfg.scenario)`; PLEXOS properties resolved at $HORIZON, the start of the first ISP year.",
            "",
            "PLEXOS line limits: `Max Flow` and `Min Flow` rows of a Line are each tagged to a timeslice object (`<region> Hot Day`, `<region> Typical Summer`, " *
                "`<region> Winter`, which are the IASR peak demand, summer typical and winter reference conditions). Per line, property and condition the rows with no " *
                "`date_from`, or one not after the horizon date, apply, and the latest `date_from` wins (an undated row is the earliest). Other properties (loss " *
                "coefficients, generator and battery capacity) are the rows of the object's System membership whose band is 1 (a row without a band row is band 1), whose date " *
                "window holds at the horizon and that are untagged or tagged to a timeslice active in the horizon month; a timeslice-tagged row beats an untagged one, " *
                "then the latest `date_from` wins, then the smallest data id; with no applicable row the property default applies. Rows tagged to a Data File or Variable " *
                "are traces and are not read.",
            "",
            have_iasr ? "IASR workbook: `$(replace(iasr_path, homedir() => "~"))`." : "IASR workbook not found at `$(replace(iasr_path, homedir() => "~"))`: the IASR comparisons are skipped.",
            "",
            "## Structure",
            "",
            "The system has $n_bus buses, $n_ac AC lines and $n_dc HVDC lines. $(length(missing_lines)) ISP line(s) have no crossing nodal branch" *
                (isempty(missing_lines) ? "." : ": " * join(missing_lines, ", ") * ". These have neither a crossing branch nor a DC link and are not built.") *
                (isempty(t.dc_internal) ? "" : " DC link(s) with both ends in one ISP node are internal to it and not built: " * join(t.dc_internal, ", ") * ".") *
                (isempty(t.dc_unattached) ? "" : " DC link(s) no ISP line is named after: " * join(t.dc_unattached, ", ") * ".") *
                " $(t.unmatched) nodal branch(es) cross between node pairs that no ISP line joins (listed below). " *
                "$(nrow(fallback)) bus(es) took the reference node of their region because no label reached them" *
                (isempty(fallback) ? "." : ": " * join(fallback.bus_name, ", ") * "."),
            "",
            "### ISP lines",
            "",
            "Rating is the unscaled sum of the crossing branch ratings; x and r the parallel equivalents (per unit on the system base). Where several ISP lines join one node pair, each crossing branch (`branch_substations`) is assigned to the line whose cut-set (`data/grid/isp_line_cutsets.csv`) holds one of its end substations, so the branch sets are disjoint. A DC link joins the ISP line named like its interconnector. An ISP line named like a NEMWEB MNSP interconnector is built as a controllable HVDC line whether or not a nodal DC link crosses it; the AC branches the cut-set file assigns to it carry the MNSP flow, are absorbed by it and enter no AC equivalent (`flag`), and a branch that matches no cut-set never goes to an MNSP line. " *
                "The system uses the IASR limits (`line_limits = :$(cfg.line_limits)`, condition `$(cfg.condition)`) and resistances (`losses = :$(cfg.losses)`) as set in the sections below.",
            "",
            md_table(eq; digits = 4)...,
            "",
            "### Nodal branches crossing node pairs without an ISP line",
            "",
            isempty(structure.unmatched) ? "None." : join(md_table(structure.unmatched), "\n"),
            "",
            "### Buses per ISP node",
            "",
            "`seed` buses host a unit named like an ISP generator or battery, `override` buses come from the node overrides, `propagated` buses took the nearest label by reactance, `reference` buses had none.",
            "",
            md_table(structure.per_node)...,
            "",
            "## Line ratings",
            "",
            "Per ISP line and condition: the PLEXOS `Max Flow` and `Min Flow` (MW) in force at the horizon date, the IASR \"Network capability\" forward and reverse limit of the mapped flow path(s) " *
                "(summed when a line maps to two, as `CNSW-SNW` to its north and south paths) and `rating_mva`, the unscaled sum of the crossing nodal branch ratings, for information. " *
                "`system_source`, `system_rating_mva`, `system_forward` and `system_reverse` are the value in the system built with `line_limits = :$(cfg.line_limits)` for the condition `$(cfg.condition)` " *
                "(other conditions are blank): the source is `iasr`, `thermal` (no IASR value, the security factor times `rating_mva`) or `interconnector` (a DC link without IASR limits); the rating of an AC line is the larger of its two directional limits, " *
                "which are the IASR forward and reverse limits (blank for `thermal`). DC links carry both limits in their active power limits. " *
                "`plexos_matches_iasr` is `yes` when `Max Flow` equals the forward and `-Min Flow` the reverse limit within 0.5 MW. `rating_over_iasr_max` is `rating_mva` over the larger of the two IASR limits; " *
                "`rating_over_plexos_max` the same over the larger PLEXOS flow. `Marinus` is a future project with no existing IASR flow path.",
            "",
            md_table(ratings; digits = 3)...,
            "",
            "## Node demand",
            "",
            "`model_share` is the share of its region's demand that the nodal `LOAD_PARTICIPATION` weights summed over the node's buses give. It is not compared with the ISP: the node `Load` is tagged to a Data File " *
                "(`Traces\\demand\\<node>_RefYear_...`), and the demand traces are a separate AEMO publication, not in the release archives.",
            "",
            md_table(demand; digits = 3)...,
            "",
            "## Node capacity",
            "",
            "Like-for-like columns first: `registered_matched_mw` sums `REGISTEREDCAPACITY` of the placed generating units (`DISPATCHTYPE = GENERATOR`) whose DUID equals an ISP object name, " *
                "and `plexos_matched_mw` the `Max Capacity` (generators) and `Max Power` (batteries) times `Units` of the ISP objects on the node whose name is such a placed DUID " *
                "(objects with `Units` above zero at the horizon date). `matched_over_plexos` is their ratio. The remaining columns are information: `registered_mw` is all placed generators except the synthetic " *
                "`DG_` and `RT_` placeholders, which `synthetic_mw` sums, and `plexos_mw` all ISP objects on the node.",
            "",
            md_table(capacity; digits = 3)...,
            "",
            "## Line losses",
            "",
            "`r_pu` is the reduced resistance of the ISP line on the system base of $base_mva MVA. The IASR loss equation is loss = a F + b F^2 (F and loss in MW); a lossy line of resistance r has loss r F^2 / S, " *
                "so the resistance implied by the quadratic coefficient is `iasr_r_pu` = $base_mva b. `r_pu` and `r_over_iasr_r` are the reduced resistance and its ratio to `iasr_r_pu`, for information; " *
                "`loss_source` is `iasr` when the system's AC line takes `iasr_r_pu` (`losses = :$(cfg.losses)`) and `reduced` otherwise, `system_r_pu` its resistance and `system_over_iasr_r` the ratio. " *
                "`iasr_a` is the linear coefficient, which an AC branch cannot represent; it is kept in the line's `ext`, for information. " *
                "`iasr_nodes_agree` checks the ISP line's from and to node against the IASR table. The IASR equations of Terranora, Murraylink and Basslink are prose and have no coefficient. " *
                "PLEXOS `Loss Incr`, `Loss Incr Back` and `Loss Base` are shown only where non-zero on some line.",
            "",
            md_table(loss; digits = 6)...,
            "",
            "## IASR reference nodes",
            "",
            have_iasr ? join(
                    [
                        "For each ISP node, the grid buses at substations whose name contains the IASR sub-regional reference substation (case-insensitive) and the ISP node label they carry " *
                        "(`bus_labels` counts per label). The bus nearest the IASR voltage is judged: `ok` when it carries the node, `label differs` otherwise.",
                        "",
                        join(md_table(references), "\n"),
                    ], "\n"
                ) : "Skipped: no IASR workbook.",
            "",
            "## Held-out node assignment",
            "",
            "Per region, a fixed-seed $(round(Int, 100 * HELD_OUT_SHARE))% of the units that can seed the labelling (DUID equal to an ISP object, on a bus of the object's " *
                "region, not a fallback placement) are removed from the placement and the labelling is recomputed. `correct` counts held-out units whose bus takes the node PLEXOS gives " *
                "the unit. `bus_still_seeded` counts those whose bus is still labelled by a seed or override, which is not an independent test; " *
                "`propagated_*` count the ones the reactance propagation decides alone.",
            "",
            md_table(held; digits = 1)...,
        ]
        target = isnothing(report) ? GridValidation.report_path("isp-subregional.md") : String(report)
        mkpath(dirname(target))
        write(target, join(lines, "\n") * "\n")
        println("wrote ", normpath(target))
        return target
    end

end # module

if abspath(PROGRAM_FILE) == @__FILE__
    using Dates: Date
    using AustralianElectricityMarkets: ISPSubregionalConfiguration
    args = ARGS
    hive = length(args) >= 1 ? args[1] : ISPSubregionalValidation.HIVE
    report = length(args) >= 2 ? args[2] : nothing
    date = length(args) >= 3 ? Date(args[3]) : Date(2025, 1, 15)
    # Optional `overrides=`, `node_overrides=` and `connection_points=` paths replace the shipped CSVs (a test grid); `iasr=` is the
    # workbook; `line_limits=thermal`, `losses=reduced` and `condition=<name>` select the line values (the defaults are IASR).
    options = Dict{Symbol, Any}(Symbol(first(p)) => last(p) for p in split.(args[min(4, end + 1):end], "="))
    iasr = pop!(options, :iasr, nothing)
    for key in (:line_limits, :condition, :losses)
        haskey(options, key) && (options[key] = Symbol(options[key]))
    end
    configuration = ISPSubregionalConfiguration(; options...)
    ISPSubregionalValidation.main(; hive, report, date, configuration, iasr)
end
