# The per-unit availability of a unit in one interval: the first available of its own UIGF (renewables only),
# its dispatch availability, the regional UIGF factor (renewables only) and full availability, within [0, 1].
function _per_unit_availability(renewable, capacity, uigf, availability, regional, denominator)
    capacity > 0 || return 0.0
    # A region without a positive denominator has no capacity to scale by: full availability.
    regional_factor = ismissing(regional) ? missing :
        coalesce(denominator, 0.0) > 0 ? regional / denominator : 1.0
    per_unit = coalesce(
        renewable ? uigf / capacity : missing,
        availability / capacity,
        renewable ? regional_factor : missing,
        1.0,
    )
    return clamp(per_unit, 0.0, 1.0)
end


"""
    set_regional_availability!(sys, db, date_range; resolution::Dates.Period = Minute(5), intervention::Integer = 0)

Attaches a per-unit `"max_active_power"` time series (clamped to `[0, 1]`) to every available
`RenewableGen` and `HydroGen` in `sys`. Each interval takes the first available value from
[`read_uigf`](@ref) (renewables only), [`read_dispatch_limits`](@ref) `AVAILABILITY`, regional
semi-scheduled solar/wind UIGF scaled by the region's semi-scheduled capacity (solar/wind renewables
only), or `1.0` (`0.0` when capacity is non-positive); a repeat call replaces the series.

# Arguments
- `sys`: the `PowerSystems.System`.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps (`first <= t < last`); `first(date_range)`
  must align with `resolution` on the epoch grid.
- `resolution`: interval spacing; defaults to five minutes.
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
`nothing`.

# Example
```julia
db = aem_connect()
sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2))
set_regional_availability!(sys, db, Date(2025, 1, 2):Date(2025, 1, 3))
```
"""
function set_regional_availability!(
        sys, db, date_range; resolution::Dates.Period = Minute(5), intervention::Integer = 0,
    )
    start = DateTime(first(date_range))
    floor(start, resolution) == start || throw(
        ArgumentError("the start $start is not a multiple of the resolution $resolution on the epoch grid"),
    )
    fuels = Dict(PrimeMovers.PVe => "solar", PrimeMovers.WT => "wind", PrimeMovers.WS => "wind")
    device_rows = [
        (;
            device,
            name = get_name(device),
            available = get_available(device),
            renewable = device isa RenewableGen,
            fuel = device isa RenewableGen ? get(fuels, get_prime_mover_type(device), missing) : missing,
            region = device isa RenewableGen ? device_region(device) : missing,
            capacity = with_units_base(() -> get_max_active_power(device), sys, "NATURAL_UNITS"),
        ) for device in Iterators.flatten((get_components(RenewableGen, sys), get_components(HydroGen, sys)))
    ]
    isempty(device_rows) && return

    stamps = _dispatch_grid(date_range, resolution)
    # The readers use only the first and last values, so the bounds pass as a pair.
    bounds = (start, DateTime(last(date_range)))
    uigf = read_uigf(db, bounds; resolution, intervention)
    limits = read_dispatch_limits(db, bounds; intervention, resolution)
    regional = select(
        read_demand(db, bounds; resolution, intervention),
        :SETTLEMENTDATE, :REGIONID => :region, :SS_SOLAR_UIGF => :solar, :SS_WIND_UIGF => :wind,
    )

    devices = DataFrame(device_rows)
    # Summed NATURAL capacity of the semi-scheduled units per region and fuel, over all units in sys.
    denominators = @chain devices begin
        subset(:name => ByRow(in(Set(uigf.DUID))), :fuel => ByRow(!ismissing))
        groupby([:region, :fuel])
        combine(:capacity => sum => :denominator)
    end
    regional_uigf = stack(regional, [:solar, :wind]; variable_name = :fuel, value_name = :regional_uigf)

    series = @chain devices begin
        subset(:available)
        crossjoin(DataFrame(SETTLEMENTDATE = stamps))
        leftjoin(select(uigf, :DUID => :name, :SETTLEMENTDATE, :UIGF), on = [:name, :SETTLEMENTDATE])
        leftjoin(select(limits, :DUID => :name, :SETTLEMENTDATE, :AVAILABILITY), on = [:name, :SETTLEMENTDATE])
        leftjoin(regional_uigf; on = [:region, :fuel, :SETTLEMENTDATE], matchmissing = :notequal)
        leftjoin(denominators; on = [:region, :fuel], matchmissing = :notequal)
        sort([:name, :SETTLEMENTDATE])
        transform(
            [:renewable, :capacity, :UIGF, :AVAILABILITY, :regional_uigf, :denominator] =>
                ByRow(_per_unit_availability) => :per_unit,
        )
    end
    for group in groupby(series, :name)
        device = first(group.device)
        replace_single_series!(
            sys, device,
            single_series(
                NEM_SERIES.max_active_power, group.SETTLEMENTDATE, group.per_unit, resolution;
                scaling_factor_multiplier = get_max_active_power,
            ),
        )
    end
    return
end
