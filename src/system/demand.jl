"""
    set_demand!(sys, db, date_range; kwargs...)

Reads [`read_demand`](@ref) over `date_range` and attaches `TOTALDEMAND` (`"max_active_power"`)
and `LOSSDEMAND` (`"loss_demand"`) to each `PowerLoad` in `sys`. Throws an `ArgumentError` if any
available load or area lacks a demand row in `date_range` or has a non-finite value; a repeat call
replaces both series.

# Arguments
- `sys`: the `PowerSystems.System`.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `kwargs`: additional keyword arguments passed to [`read_demand`](@ref).

# Returns
`nothing`.
"""
function set_demand!(sys, db, date_range; kwargs...)
    return set_demand!(sys, read_demand(db, date_range; kwargs...), date_range; resolution = get(kwargs, :resolution, Minute(5)))
end


"""
    set_demand!(sys, demand::DataFrame, date_range; resolution = Minute(5))

Attaches `TOTALDEMAND` (`"max_active_power"`) and `LOSSDEMAND` (`"loss_demand"`) time series from
`demand` to the `PowerLoad` components of `sys`. Throws an `ArgumentError` if any available load or
area lacks a row in `date_range` or has a non-finite value; a repeat call replaces both series.

# Arguments
- `sys`: the `PowerSystems.System`.
- `demand`: demand rows over `date_range`, as returned by [`read_demand`](@ref).
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`).
- `resolution`: interval spacing; defaults to five minutes.

# Returns
`nothing`.
"""
function set_demand!(sys, demand::DataFrame, date_range; resolution = Minute(5))
    grid = DateTime(first(date_range)):resolution:(DateTime(last(date_range)) - resolution)
    demand = @chain demand begin
        subset(:SETTLEMENTDATE => ByRow(in(Set(grid))))
        transform(:REGIONID => ByRow(x -> x * " Load") => :name)
    end
    present = Set(zip(demand.SETTLEMENTDATE, demand.name))
    required_names::Set{String} = union(
        Set(get_name(load) for load in get_components(get_available, PowerLoad, sys)),
        Set(get_name(area) * " Load" for area in get_components(Area, sys)),
    )
    missing_rows = [(name, t) for name in sort!(collect(required_names)), t in grid if !((t, name) in present)]
    isempty(missing_rows) || throw(
        ArgumentError(
            "missing regional demand inputs: $(join(string.(first(missing_rows, 5)), ", "))",
        )
    )
    all(isfinite, demand.TOTALDEMAND) && all(isfinite, demand.LOSSDEMAND) ||
        throw(ArgumentError("regional demand inputs must be finite"))
    # One series pair per load; a load with no demand rows gets zeros.
    stamps = collect(grid)
    by_load = Dict(only(unique(g.name)) => g for g in groupby(demand, :name))
    for load in get_components(PowerLoad, sys)
        rows = get(by_load, get_name(load), nothing)
        max_active_power = with_units_base(() -> get_max_active_power(load), sys, "NATURAL_UNITS")
        for (name, column) in (("loss_demand", :LOSSDEMAND), (NEM_SERIES.max_active_power, :TOTALDEMAND))
            values = isnothing(rows) ? zeros(length(stamps)) : Float64.(sort(rows, :SETTLEMENTDATE)[!, column])
            replace_single_series!(
                sys, load,
                SingleTimeSeries(;
                    name, data = TimeArray(stamps, values ./ max_active_power),
                    scaling_factor_multiplier = get_max_active_power,
                ),
            )
        end
    end
    return
end
