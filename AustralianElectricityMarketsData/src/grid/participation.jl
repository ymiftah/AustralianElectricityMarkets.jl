# ── Load participation: placeholder allocation of regional demand to buses ───────────────────

const _PARTICIPATION_MAX_KV = 132.0

"""
    build_load_participation!(con::DuckDB.DB) -> Nothing

Write `LOAD_PARTICIPATION` from `NETWORK_BUS` and `NETWORK_TRANSFORMER`. This is a placeholder
method (`transformer_capacity`): a bus of at most 132 kV gets a weight proportional to the summed
rating of the inferred transformers stepping down into it. A region with no such bus shares its
demand equally across its buses at the lowest voltage (`equal`). Weights are normalised to sum
to 1 per region; buses without a region are skipped.

# Arguments
- `con`: open DuckDB database holding the network tables.

# Returns
- `nothing`.
"""
function build_load_participation!(con::DuckDB.DB)
    buses = DataFrame(
        DuckDB.execute(con, "SELECT bus_id, region, voltage_kv FROM NETWORK_BUS ORDER BY bus_id")
    )
    transformers = DataFrame(
        DuckDB.execute(con, "SELECT to_bus, rating_mva FROM NETWORK_TRANSFORMER")
    )
    capacity = Dict{Int, Float64}()
    for r in 1:nrow(transformers)
        b = Int(transformers.to_bus[r])
        capacity[b] = get(capacity, b, 0.0) + Float64(transformers.rating_mva[r])
    end
    bus_id = Int[]
    region = String[]
    weight = Float64[]
    method = String[]
    for rows in groupby(dropmissing(buses, :region), :region)
        reg = String(first(rows.region))
        ids = Int.(rows.bus_id)
        stepped = [
            (id, get(capacity, id, 0.0)) for (id, kv) in zip(ids, rows.voltage_kv) if
                kv <= _PARTICIPATION_MAX_KV && get(capacity, id, 0.0) > 0
        ]
        if isempty(stepped)
            lowest = minimum(rows.voltage_kv)
            stepped = [(id, 1.0) for (id, kv) in zip(ids, rows.voltage_kv) if kv == lowest]
            label = "equal"
        else
            label = "transformer_capacity"
        end
        total = sum(last, stepped)
        for (id, w) in stepped
            push!(bus_id, id)
            push!(region, reg)
            push!(weight, w / total)
            push!(method, label)
        end
    end
    frame = DataFrame(bus_id = bus_id, region = region, weight = weight, method = method)
    DuckDB.register_data_frame(con, frame, "_grid_stage")
    try
        DuckDB.execute(
            con,
            """
            CREATE OR REPLACE TABLE LOAD_PARTICIPATION AS
            SELECT CAST(bus_id AS INTEGER) AS bus_id, CAST(region AS VARCHAR) AS region,
                   CAST(weight AS DOUBLE) AS weight, CAST(method AS VARCHAR) AS method
            FROM _grid_stage
            ORDER BY region, bus_id
            """,
        )
    finally
        DuckDB.unregister_table(con, "_grid_stage")
    end
    return nothing
end
