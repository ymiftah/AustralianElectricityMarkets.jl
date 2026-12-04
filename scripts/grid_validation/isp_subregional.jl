# ISP layer: the ISP sub-regional aggregation of the open-data grid against the 2026 ISP PLEXOS model.
#   julia --project=AustralianElectricityMarketsSimulations/test scripts/grid_validation/isp_subregional.jl [hive [report [date]]]
#
# `ISPSubregionalConfiguration` labels every grid bus with an ISP node and reduces the nodal branches that cross
# each ISP line to one equivalent. This script reads the same ISP cache (`populate_isp(config, source_dir)` builds
# it) and checks, with no fitting: the structure of the reduction, the line ratings against PLEXOS `Max Flow` and
# `Min Flow`, the node demand shares against the node `Load`, the node capacities against ISP generators and
# batteries, the line loss coefficients beside the reduced resistances, and the bus labelling of units held out
# of the seeds. `hive` defaults to `AEM_HIVE` or `~/.nemdb_cache`, `report` to
# `docs/analysis/grid-validation/isp-subregional.md` and `date` to 2025-01-15; further `key=path` arguments
# (`overrides`, `node_overrides`, `connection_points`) replace the shipped CSVs, for a test grid.
module ISPSubregionalValidation

    include(joinpath(@__DIR__, "common.jl"))
    using .GridValidation
    using AustralianElectricityMarkets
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
    const LINE_PROPERTIES = ["Max Flow", "Min Flow", "Loss Incr", "Loss Incr Back", "Loss Base", "Marginal Loss Factor"]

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
    scenario `schema` of the ISP cache at `path`. The rule follows the Portfolio package's `resolve_property`:
    properties are those of the object's membership in the System collection; a record applies when its band is
    `band`, its date window holds at `at` and it is untagged or tagged to a timeslice active in the month of `at`;
    a timeslice-tagged record beats an untagged one, then the latest `date_from` wins, then the smallest data id;
    with no applicable record the property default is used. Values tagged to a Data File or Variable (traces) are
    not read: their `source` is `trace`.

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
    function _topology(db, cfg, units)
        topo = AEM.RegionModel._isp_topology(db, cfg, units)
        snapshot = cfg.snapshot
        lines = read_grid_lines(db; snapshot)
        transformers = read_grid_transformers(db; snapshot)
        unit_nodes = read_isp_unit_nodes(db; cfg.scenario)
        overrides = AEM._read_isp_node_overrides(cfg.node_overrides)
        node_map = AEM._isp_node_bus_map(topo.buses, lines, transformers, topo.placement, topo.nodes, unit_nodes, overrides)
        return (; topo..., lines, transformers, unit_nodes, overrides, node_map, scenario = cfg.scenario)
    end

    # Structure of the reduction: per ISP line, the crossing nodal branches, and the labelling statistics.
    function structure_tables(db, t)
        pair(a, b) = a < b ? (a, b) : (b, a)
        voltage = Dict{Int, Float64}(zip(t.buses.bus_id, t.buses.voltage_kv))
        crossing = Dict{Tuple{String, String}, Vector{String}}()
        for df in (t.lines, t.transformers), r in eachrow(df)
            a, b = t.node_of_id[r.from_bus], t.node_of_id[r.to_bus]
            a == b && continue
            kv = sort([voltage[r.from_bus], voltage[r.to_bus]]; rev = true)
            push!(get!(crossing, pair(a, b), String[]), kv[1] == kv[2] ? string(round(Int, kv[1])) : "$(round(Int, kv[1]))/$(round(Int, kv[2]))")
        end
        isp_lines = read_isp_lines(db; scenario = t.scenario)
        joined = Set(pair(r.node_from, r.node_to) for r in eachrow(isp_lines))
        eq = t.equivalents
        lines = DataFrame(
            isp_line = eq.isp_line, node_from = eq.node_from, node_to = eq.node_to,
            crossing_branches = eq.n_branches, dc_links = eq.n_dc_links,
            voltages_kv = [join(sort(unique(get(crossing, pair(r.node_from, r.node_to), String[])); rev = true), ", ") for r in eachrow(eq)],
            rating_mva = eq.rating_mva, x_pu = eq.x_pu, r_pu = eq.r_pu,
            flag = [ismissing(r.x_pu) ? (r.n_dc_links > 0 ? "DC link only" : "NO CROSSING BRANCH") : "" for r in eachrow(eq)],
        )
        unmatched = DataFrame(
            node_a = String[], node_b = String[], branches = Int[], voltages_kv = String[],
        )
        for ((a, b), v) in sort!(collect(crossing); by = first)
            (a, b) in joined && continue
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

    # Per node: region share of demand from LOAD_PARTICIPATION against the PLEXOS Load.
    function demand_table(db, t, load::DataFrame, snapshot)
        participation = leftjoin(t.buses, read_load_participation(db; snapshot); on = [:bus_id, :region], makeunique = true)
        dropmissing!(participation, :weight)
        participation.node = [t.node_of[n] for n in participation.bus_name]
        model = combine(groupby(participation, :node), :weight => sum => :model_share)
        out = leftjoin(select(t.nodes, :node, :region), model; on = :node)
        out.model_share = coalesce.(out.model_share, 0.0)
        out.region = [ismissing(r) ? "" : AEM._isp_region_id(r) for r in out.region]
        out = leftjoin(out, rename(select(load, :object, :value, :source), :object => :node, :value => :plexos_load, :source => :load_source); on = :node)
        out.plexos_share = Vector{Union{Missing, Float64}}(missing, nrow(out))
        out.status = fill("", nrow(out))
        for g in groupby(out, :region)
            total_model = sum(g.model_share)
            resolved = all(!ismissing, g.plexos_load) && all(==("record"), g.load_source)
            # Per-node status first; the region is compared only when every node has a numeric Load.
            if resolved && sum(g.plexos_load) > 0
                g.plexos_share .= g.plexos_load ./ sum(g.plexos_load)
                g.status .= "compared"
            else
                for i in 1:nrow(g)
                    g.status[i] = g.load_source[i] == "trace" ? "Load is a trace: not compared" : ismissing(g.plexos_load[i]) ? "no Load: not compared" : "region has unresolved nodes: not compared"
                end
            end
            g.model_share .= total_model > 0 ? g.model_share ./ total_model : g.model_share
        end
        out.difference = [ismissing(p) ? missing : m - p for (m, p) in zip(out.model_share, out.plexos_share)]
        return select(sort(out, :node), :node, :region, :model_share, :plexos_load, :plexos_share, :difference, :status)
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
        plexos = combine(groupby(capacity, :node), :mw => sum => :plexos_mw, nrow => :plexos_objects)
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
        registered = combine(
            groupby(placed, :node), :mw => sum => :registered_mw, nrow => :units,
            [:mw, :matches_isp] => ((m, k) -> sum(m[k])) => :registered_matched_mw,
        )
        out = leftjoin(select(t.nodes, :node), registered; on = :node)
        out = leftjoin(out, plexos; on = :node)
        for c in (:registered_mw, :units, :registered_matched_mw, :plexos_mw, :plexos_objects)
            out[!, c] = coalesce.(out[!, c], 0)
        end
        out.registered_over_plexos = [p > 0 ? r / p : missing for (r, p) in zip(out.registered_mw, out.plexos_mw)]
        return select(sort(out, :node), :node, :units, :registered_mw, :registered_matched_mw, :plexos_objects, :plexos_mw, :registered_over_plexos)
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

    # ---------------------------------------------------------------------------------------------------------------
    # Report.

    """
        main(; hive, report, date) -> String

    Run every check on the grid and ISP caches under `hive` and write the markdown `report` (by default
    `docs/analysis/grid-validation/isp-subregional.md`). Returns the report path.
    """
    function main(; hive::AbstractString = HIVE, report::Union{Nothing, AbstractString} = nothing, date::Date = Date(2025, 1, 15), configuration = nothing)::String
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
        t = _topology(db, cfg, units)
        n_ac = length(PSY.get_components(PSY.Line, sys))
        n_dc = length(PSY.get_components(PSY.TwoTerminalGenericHVDCLine, sys))
        n_bus = length(PSY.get_components(PSY.ACBus, sys))
        structure = structure_tables(db, t)

        lineprops = plexos_properties(path, schema, "Line", LINE_PROPERTIES, HORIZON)
        wide(name) = rename(_wide(lineprops, name), :value => Symbol(name), :source => Symbol(name * " source"))
        eq = structure.lines
        ratings = @chain eq begin
            select(:isp_line, :rating_mva)
            leftjoin(select(wide("Max Flow"), :object => :isp_line, Symbol("Max Flow"), Symbol("Max Flow source"), :n_records => :n_max_flow_records); on = :isp_line)
            leftjoin(select(wide("Min Flow"), :object => :isp_line, Symbol("Min Flow"), Symbol("Min Flow source")); on = :isp_line)
        end
        # A default of 1e30 means PLEXOS leaves the flow unlimited, so there is no rating to compare.
        ratings.reduced_over_max_flow = [ismissing(f) || f <= 0 || f >= 1.0e29 || r == 0 ? missing : r / f for (r, f) in zip(ratings.rating_mva, ratings[!, "Max Flow"])]
        ratings = select(ratings, :isp_line, :rating_mva, "Max Flow", "Max Flow source", "Min Flow", "Min Flow source", :reduced_over_max_flow, :n_max_flow_records)

        loss = @chain eq begin
            select(:isp_line, :r_pu)
            leftjoin(select(wide("Loss Incr"), :object => :isp_line, Symbol("Loss Incr")); on = :isp_line)
            leftjoin(select(wide("Loss Incr Back"), :object => :isp_line, Symbol("Loss Incr Back")); on = :isp_line)
            leftjoin(select(wide("Loss Base"), :object => :isp_line, Symbol("Loss Base")); on = :isp_line)
            leftjoin(select(wide("Marginal Loss Factor"), :object => :isp_line, Symbol("Marginal Loss Factor")); on = :isp_line)
        end

        nodeload = plexos_properties(path, schema, "Node", ["Load"], HORIZON)
        demand = demand_table(db, t, _wide(nodeload, "Load"), cfg.snapshot)
        capacity = capacity_table(db, t, units, cfg.scenario, path, schema)
        held = held_out_table(t)

        missing_lines = eq.isp_line[eq.flag .== "NO CROSSING BRANCH"]
        fallback = t.node_map[t.node_map.method .== "reference", :]
        lines = String[
            "# ISP sub-regional aggregation against the 2026 ISP PLEXOS model",
            "",
            "Generated by `scripts/grid_validation/isp_subregional.jl` on $(today()). `nem_system(db, ISPSubregionalConfiguration(); date_range)` " *
                "over $(first(date_range)) to $(last(date_range)) on scenario `$(cfg.scenario)`; PLEXOS properties resolved at $HORIZON, the start of the first ISP year.",
            "",
            "PLEXOS property rule: the property rows of an object's System membership; a row applies when its band is 1, its date window holds at the " *
                "horizon date and it is untagged or tagged to a timeslice active in the horizon month (an `Include` of -1 whose `M<months>` expression, or " *
                "own name `M<month>`, contains the month). A timeslice-tagged row beats an untagged one, then the latest `date_from` wins, then the " *
                "smallest data id; with no applicable row the property default applies. Rows tagged to a Data File or Variable (traces) are not read and " *
                "are reported as `trace`. This is the precedence of the Portfolio package's `resolve_property`.",
            "",
            "## Structure",
            "",
            "The system has $n_bus buses, $n_ac AC lines and $n_dc HVDC lines. $(length(missing_lines)) ISP line(s) have no crossing nodal branch" *
                (isempty(missing_lines) ? "." : ": " * join(missing_lines, ", ") * ". These get x = 0.1 and rating zero in the system.") *
                " $(t.unmatched) nodal branch(es) cross between node pairs that no ISP line joins (listed below). " *
                "$(nrow(fallback)) bus(es) took the reference node of their region because no label reached them" *
                (isempty(fallback) ? "." : ": " * join(fallback.bus_name, ", ") * "."),
            "",
            "### ISP lines",
            "",
            "Rating is the unscaled sum of the crossing branch ratings; x and r the parallel equivalents (per unit on the system base).",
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
            "## Line ratings against PLEXOS",
            "",
            "`Max Flow` and `Min Flow` (MW) of each ISP line at the horizon date, band 1; `n_max_flow_records` counts the dated, banded or tagged rows behind the value. " *
                "`reduced_over_max_flow` is the summed nodal rating over `Max Flow`, blank where either is missing, zero or the unlimited default of 1e30. A `source` of `record` is a resolved data row, `default` the property default.",
            "",
            md_table(ratings; digits = 3)...,
            "",
            "## Node demand",
            "",
            "`model_share` is the share of its region's demand that the nodal `LOAD_PARTICIPATION` weights summed over the node's buses give; " *
                "`plexos_share` is the node `Load` over the sum of `Load` of the region's nodes. A region is compared only when every one of its nodes has a numeric " *
                "`Load` at the horizon; a `Load` tagged to a Data File or Variable is a trace, which this check does not read.",
            "",
            md_table(demand; digits = 3)...,
            "",
            "## Node capacity",
            "",
            "`registered_mw` sums `REGISTEREDCAPACITY` of the generating units (`DISPATCHTYPE = GENERATOR`) placed on the node's buses; `registered_matched_mw` only of those whose DUID " *
                "equals an ISP object name. `plexos_mw` sums `Max Capacity` (generators) and `Max Power` (batteries) times `Units` over the ISP objects on the node, " *
                "keeping those with `Units` above zero at the horizon date (the ISP's candidate and retired objects carry `Units` of zero or a later date).",
            "",
            md_table(capacity; digits = 3)...,
            "",
            "## Line losses",
            "",
            "PLEXOS loss coefficients of each ISP line beside the reduced resistance; no fitting.",
            "",
            md_table(loss; digits = 5)...,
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
    # Optional `overrides=`, `node_overrides=` and `connection_points=` paths replace the shipped CSVs (a test grid).
    options = Dict(Symbol(first(p)) => last(p) for p in split.(args[min(4, end + 1):end], "="))
    configuration = ISPSubregionalConfiguration(; options...)
    ISPSubregionalValidation.main(; hive, report, date, configuration)
end
