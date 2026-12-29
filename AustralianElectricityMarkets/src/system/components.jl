const LOAD_SUFFIX = "_LOAD_BUS"

const GEN_SUFFIX = "_GEN_BUS"

const BASE_POWER = 100.0  # MVA


const MATCH_TYPE_TO_PRIMEMOVER = Dict(
    :RenewableDispatch => Set((PrimeMovers.WT, PrimeMovers.WS, PrimeMovers.PVe)),
    :ThermalStandard => Set(
        (
            PrimeMovers.BT, PrimeMovers.CA, PrimeMovers.CC, PrimeMovers.CS,
            PrimeMovers.CT, PrimeMovers.GT, PrimeMovers.IC, PrimeMovers.OT, PrimeMovers.ST,
        )
    ),
    :HydroDispatch => Set((PrimeMovers.HA, PrimeMovers.HB, PrimeMovers.HK, PrimeMovers.HY)),
)


const _GENERATOR_KINDS = Dict(
    primemover => kind for (kind, type) in (
            :renewable => :RenewableDispatch, :hydro => :HydroDispatch, :thermal => :ThermalStandard,
        ) for primemover in MATCH_TYPE_TO_PRIMEMOVER[type]
)


"""
    _map_unit_technology(units) -> DataFrame

Copy of a [`read_units`](@ref) DataFrame with `:TECHNOLOGY::PrimeMovers` and
`:FUELTYPE::ThermalFuels` columns derived from its raw `:CO2E_ENERGY_SOURCE` via
`AEMO_PM_MAPPING` and `AEMO_FUEL_MAPPING`; both are `missing` where the source is.
"""
function _map_unit_technology(units)
    return transform(
        units,
        :CO2E_ENERGY_SOURCE => ByRow(x -> AEMO_PM_MAPPING[x]) => :TECHNOLOGY,
        :CO2E_ENERGY_SOURCE => ByRow(x -> AEMO_FUEL_MAPPING[x]) => :FUELTYPE,
    )
end


"""
    get_bus_dataframe(interconnectors)

Generates a DataFrame of bus information: a generator bus and a load bus for every region an
interconnector connects.

# Arguments
- `interconnectors`: A `DataFrame` of interconnector data, as returned by [`read_interconnectors`](@ref).

# Returns
A `DataFrame` containing bus details.

# Example
```julia
db = aem_connect()
date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
bus_df = get_bus_dataframe(read_interconnectors(db, date_range))
println(bus_df)
```
"""
function get_bus_dataframe(interconnectors)
    regions = @chain interconnectors begin
        select(:REGIONFROM => :region)
        vcat(select(interconnectors, :REGIONTO => :region))
        unique
        sort!(:region)
    end

    # The first region (alphabetically) holds the reference bus.
    ref_bus = first(regions.region)
    gen_buses = @chain regions begin
        insertcols!(
            :angle => 0.0,
            :base_voltage => 130,
            :voltage_limits_min => 0.9,
            :voltage_limits_max => 1.1,
            :magnitude => 1.0,
        )
        transform!(
            :region =>
                ByRow(x -> x == ref_bus ? ACBusTypes.REF : ACBusTypes.PV) => :bustype,
            :region => ByRow(x -> x * GEN_SUFFIX) => :name,
        )
    end
    load_buses = @chain gen_buses begin
        transform(
            :bustype => ByRow(x -> ACBusTypes.PQ) => :bustype,
            :region => ByRow(x -> x * LOAD_SUFFIX) => :name,
        )
    end
    return @chain vcat(gen_buses, load_buses) begin
        insertcols!(_, :bus_id => 1:nrow(_))
    end
end


"""
    get_load_dataframe(bus_df)

Generates a DataFrame of load information.

# Arguments
- `bus_df`: A `DataFrame` of bus data, as returned by `get_bus_dataframe`.

# Returns
A `DataFrame` containing load details.

# Example
```julia
db = aem_connect()
date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
bus_df = get_bus_dataframe(read_interconnectors(db, date_range))
load_df = get_load_dataframe(bus_df)
println(load_df)
```
"""
function get_load_dataframe(bus_df)
    loads = @chain copy(bus_df) begin
        select!(:bus_id, :region, :name)
        subset!(:name => ByRow(contains(LOAD_SUFFIX)))
        transform!(:region => ByRow(x -> x * " Load") => :name)
        insertcols!(
            :base_power => BASE_POWER,
            :active_power => 0.1,
            :available => true,
            :max_active_power => 20,
        )
    end
    return loads
end


"""
    get_branch_dataframe(bus_df, interconnectors)

Generates a DataFrame of branch information.

# Arguments
- `bus_df`: A `DataFrame` of bus data, as returned by `get_bus_dataframe`.
- `interconnectors`: A `DataFrame` of interconnector data, as returned by `read_interconnectors`.

# Returns
A `DataFrame` containing branch details.

# Example
```julia
db = aem_connect()
date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
bus_df = get_bus_dataframe(read_interconnectors(db, date_range))
branch_df = get_branch_dataframe(bus_df, read_interconnectors(db, date_range))
println(branch_df)
```
"""
function get_branch_dataframe(bus_df, interconnectors)
    bus = select(bus_df, :bus_id, :name, :region)
    load_buses = subset(bus, :name => ByRow(contains(LOAD_SUFFIX)))
    gen_buses = subset(bus, :name => ByRow(contains(GEN_SUFFIX)))
    load_branches = @chain copy(interconnectors) begin
        select!(
            :INTERCONNECTORID => :name,
            :REGIONFROM => ByRow(x -> x * LOAD_SUFFIX) => :from,
            :REGIONTO => ByRow(x -> x * LOAD_SUFFIX) => :to,
            :MAXMWOUT => (x -> x / BASE_POWER) => :rate
        )
        leftjoin!(load_buses; on = :from => :name)
        rename!(:bus_id => :bus_from)
        leftjoin!(select(load_buses, Not(:region)); on = :to => :name)
        rename!(:bus_id => :bus_to)
        insertcols!(:r => 0.01, :x => 0.01, :b => 0)
        select(Not(:region))
    end

    # Add branches from Load buses to the Gen buses
    gen_branches = @chain gen_buses begin
        select!(:bus_id => :bus_from, :region, :name => :from)
        leftjoin!(select(load_buses, :bus_id => :bus_to, :region, :name => :to), on = :region)
        select!(
            [:from, :to] => ByRow((x, y) -> *(x, "-", y)) => :name,
            :from,
            :to,
            :bus_from,
            :bus_to,
        )
        insertcols!(:r => 0.01, :x => 0.01, :b => 0, :rate => 10.0)
    end
    return vcat(load_branches, gen_branches)
end


# `units` with a `DISPATCHSUBTYPE` column, all `missing` when the cache predates it.
function _with_dispatch_subtype(units)
    hasproperty(units, :DISPATCHSUBTYPE) && return units
    return insertcols(units, :DISPATCHSUBTYPE => missing)
end


# `value` per-unitised by `capacity`, zero where the capacity is not positive.
_per_unit_of_capacity(value, capacity) = capacity > 0 ? value / capacity : 0.0


"""
    get_generators_dataframe(bus_df, units)

Builds a DataFrame of generators, one row per non-load unit with a mapped prime mover and per
wholesale demand response unit ([`is_wholesale_demand_response`](@ref), mapped to `PrimeMovers.OT`
and `ThermalFuels.OTHER`).

# Arguments
- `bus_df`: `DataFrame` of bus data from `get_bus_dataframe`.
- `units`: `DataFrame` of unit data from [`read_units`](@ref) with `TECHNOLOGY::PrimeMovers` and
  `FUELTYPE::ThermalFuels` mapped.

# Returns
A `DataFrame` of generator attributes including `kind` (`:renewable`, `:hydro`, `:thermal` or
`:other`) and per-unitized `ramp_limits`.
"""
function get_generators_dataframe(bus_df, units)
    bus = select(bus_df, :bus_id, :name)
    return @chain _with_dispatch_subtype(units) begin
        # Scheduled loads (some have a GENUNITS row) are built by `get_scheduled_loads_dataframe`.
        subset([:DISPATCHTYPE, :DISPATCHSUBTYPE] => ByRow((t, s) -> !isequal(t, "LOAD") || is_wholesale_demand_response(t, s)))
        transform(
            [:DISPATCHTYPE, :DISPATCHSUBTYPE, :TECHNOLOGY] =>
                ByRow((t, s, x) -> is_wholesale_demand_response(t, s) ? PrimeMovers.OT : x) => :TECHNOLOGY,
            [:DISPATCHTYPE, :DISPATCHSUBTYPE, :FUELTYPE] =>
                ByRow((t, s, x) -> is_wholesale_demand_response(t, s) ? ThermalFuels.OTHER : x) => :FUELTYPE,
        )
        select(
            # A battery registered as separate generator and load units: its generator half has no storage data.
            [:TECHNOLOGY, :DISPATCHTYPE] =>
                ByRow((t, d) -> isequal(t, PrimeMovers.BA) && isequal(d, "GENERATOR")) => :legacy_battery,
            :TECHNOLOGY => ByRow(t -> get(_GENERATOR_KINDS, t, :other)) => :kind,
            :REGIONID => ByRow(x -> x * GEN_SUFFIX) => :bus_name,
            :REGIONID => :region,
            :DUID => :name,
            :REGISTEREDCAPACITY => :base_power,
            [:MINCAPACITY, :REGISTEREDCAPACITY] => ByRow(_per_unit_of_capacity) => :min_active_power,
            [:MAXCAPACITY, :REGISTEREDCAPACITY] => ByRow(_per_unit_of_capacity) => :max_active_power,
            [:MAXRATEOFCHANGEUP, :MAXRATEOFCHANGEDOWN, :REGISTEREDCAPACITY] =>
                ByRow((up, down, r) -> ismissing(up) ? nothing : (up = _per_unit_of_capacity(up, r), down = _per_unit_of_capacity(down, r))) => :ramp_limits,
            :STATIONID => :station_id,
            :STATIONNAME => :station_name,
            :TECHNOLOGY => :technology,
            :FUELTYPE => :fuel_type,
            :POSTCODE => :postcode,
        )
        insertcols!(:rating => 1.0, :available => true, :active_power => 0.0, :reactive_power => 0.0)
        leftjoin!(bus; on = :bus_name => :name)
        transform!(:min_active_power => ByRow(x -> coalesce(x, 0.0)) => :min_active_power)
        dropmissing!(:technology)
        unique(:name)
    end
end


"""
    get_batteries_dataframe(bus_df, units)

Builds a DataFrame of battery storage units with mapped technology and storage efficiency.

# Arguments
- `bus_df`: `DataFrame` of bus data from `get_bus_dataframe`.
- `units`: `DataFrame` of unit data from [`read_units`](@ref) with `TECHNOLOGY::PrimeMovers` mapped.

# Returns
A `DataFrame` containing battery attributes.
"""
function get_batteries_dataframe(bus_df, units)
    bus = select(bus_df, :bus_id, :name)
    # A battery without a technology or storage efficiency is left out.
    batteries = @chain units begin
        dropmissing([:TECHNOLOGY, :STORAGEIMPORTEFFICIENCYFACTOR])
        subset(:TECHNOLOGY => ByRow(==(PrimeMovers.BA)))
        select(
            :DUID => :name,
            :STATUS => ByRow(==("COMMISSIONED")) => :available,
            :REGIONID => ByRow(x -> x * GEN_SUFFIX) => :bus_name,
            :REGIONID => :region,
            :TECHNOLOGY => :prime_mover_type,
            :TECHNOLOGY => ByRow(x -> StorageTech.LIB) => :storage_technology_type,  # NEMWEB does not record battery chemistry: assumed lithium-ion.
            :MAXSTORAGECAPACITY => :storage_capacity,
            [:STORAGEIMPORTEFFICIENCYFACTOR, :STORAGEEXPORTEFFICIENCYFACTOR] => ByRow(tuple) => :efficiency,
            :MAXCAPACITY => :base_power,
            :DUID => :load_duid,
        )
        leftjoin(bus; on = :bus_name => :name)
        insertcols!(
            :rating => 1.0,
            :input_limit => 1.0,
            :active_power => 0.0,
            :reactive_power => 0.0,
            :storage_level_limits => (0.0, 1.0),
            :initial_storage_capacity_level => 0.5,
        )
    end
    # A battery missing any of these (an unmapped region, no capacity) is left out.
    required = [
        :name, :available, :bus_name, :region, :prime_mover_type, :storage_technology_type,
        :storage_capacity, :efficiency, :base_power, :bus_id,
    ]
    incomplete = batteries.name[.!completecases(batteries, required)]
    isempty(incomplete) || @warn "get_batteries_dataframe: leaving out $(length(incomplete)) battery unit(s) with a missing value: $(join(incomplete, ", "))"
    # A battery registered more than once in the window keeps one row.
    return @chain batteries begin
        dropmissing(required)
        unique(:name)
    end
end


"""
    get_scheduled_loads_dataframe(bus_df, units)

Generates a DataFrame of `DISPATCHTYPE = LOAD` units (excluding wholesale demand response units)
on each region's generator bus. Non-scheduled loads have `available = false`.

# Arguments
- `bus_df`: a `DataFrame` of bus data, as returned by `get_bus_dataframe`.
- `units`: a `DataFrame` of unit data, as returned by [`read_units`](@ref).

# Returns
A `DataFrame` with `name`, `bus_id`, `region`, `base_power`, `max_active_power` (per-unit of
`base_power`), `available`, `scheduled`, and `commissioned`.
"""
function get_scheduled_loads_dataframe(bus_df, units)
    bus = select(bus_df, :bus_id, :name)
    loads = @chain _with_dispatch_subtype(units) begin
        subset(
            [:DISPATCHTYPE, :DISPATCHSUBTYPE] => ByRow((t, s) -> isequal(t, "LOAD") && !is_wholesale_demand_response(t, s)),
            :SCHEDULE_TYPE => ByRow(in(("SCHEDULED", "NON-SCHEDULED"))),
            :REGISTEREDCAPACITY => ByRow(x -> !ismissing(x) && x > 0),
        )
        select(
            :DUID => :name,
            :REGIONID => ByRow(x -> x * GEN_SUFFIX) => :bus_name,
            :REGIONID => :region,
            :REGISTEREDCAPACITY => (x -> Float64.(x)) => :base_power,
            [:MAXCAPACITY, :REGISTEREDCAPACITY] =>
                ByRow((m, r) -> ismissing(m) ? 1.0 : Float64(m / r)) => :max_active_power,
            [:STATUS, :SCHEDULE_TYPE] => ByRow((s, t) -> s == "COMMISSIONED" && t == "SCHEDULED") => :available,
            :SCHEDULE_TYPE => ByRow(==("SCHEDULED")) => :scheduled,
            :STATUS => ByRow(==("COMMISSIONED")) => :commissioned,
        )
        leftjoin(bus; on = :bus_name => :name)
        select(Not(:bus_name))
        unique(:name)
    end
    return loads
end

"""
    _with_split_batteries(db, batteries_df, scheduled_loads_df, bus_df, units) -> (batteries_df, scheduled_loads_df)

Adds to `batteries_df` one battery, named after its generator unit, for each battery that `units` registers as
separate scheduled generator and load units at one station, and removes the load unit from `scheduled_loads_df`.
The storage capacity and efficiencies are those of the first bidirectional unit of the station, which is marked
unavailable when registered beside the pair. Throws an `ArgumentError` when no cached archive holds that unit.

# Arguments
- `db`: an `AEMDB` connection.
- `batteries_df`: a `DataFrame` as returned by `get_batteries_dataframe`.
- `scheduled_loads_df`: a `DataFrame` as returned by `get_scheduled_loads_dataframe`.
- `bus_df`: a `DataFrame` of bus data, as returned by `get_bus_dataframe`.
- `units`: a `DataFrame` of unit data with `TECHNOLOGY::PrimeMovers` mapped.

# Returns
The two `DataFrame`s, unchanged when `units` has no such pair.
"""
function _with_split_batteries(db, batteries_df, scheduled_loads_df, bus_df, units)
    scheduled = subset(units, :SCHEDULE_TYPE => ByRow(isequal("SCHEDULED")))
    load_units = @chain scheduled begin
        subset(:DISPATCHTYPE => ByRow(isequal("LOAD")))
        select(:STATIONID, :DUID => :load_duid, :MAXCAPACITY => :load_capacity)
    end
    pairs = @chain scheduled begin
        subset(:DISPATCHTYPE => ByRow(isequal("GENERATOR")), :TECHNOLOGY => ByRow(isequal(PrimeMovers.BA)))
        select(Not([:MAXSTORAGECAPACITY, :STORAGEIMPORTEFFICIENCYFACTOR, :STORAGEEXPORTEFFICIENCYFACTOR]))
        innerjoin(load_units; on = :STATIONID)
    end
    isempty(pairs) && return batteries_df, scheduled_loads_df

    # DUDETAIL has no storage data for the pair, only for the bidirectional unit that replaced it.
    replacements = rename(_read_first_bidirectional_units(db), :DUID => :replacement)
    unknown = antijoin(pairs, replacements; on = :STATIONID).DUID
    isempty(unknown) || throw(
        ArgumentError(
            "no cached archive holds the bidirectional units that replaced $(join(unknown, ", ")), which give their storage " *
                "data: run `populate(db, Date(2024, 12, 1), Date(2024, 12, 31); tables = [:DUDETAIL, :DUDETAILSUMMARY])` first.",
        ),
    )
    split = innerjoin(pairs, replacements; on = :STATIONID)
    charging = select(split, :DUID => :name, :load_duid, [:load_capacity, :MAXCAPACITY] => ByRow(/) => :input_limit)
    split_df = innerjoin(select(get_batteries_dataframe(bus_df, split), Not([:load_duid, :input_limit])), charging; on = :name)

    # Both registrations overlap for some weeks. Market bids make both available, with a zero MAXAVAIL on the idle one.
    replaced = Set(split.replacement)
    batteries = transform(batteries_df, [:name, :available] => ByRow((n, a) -> a && !(n in replaced)) => :available)
    loads = subset(scheduled_loads_df, :name => ByRow(!in(Set(split.load_duid))))
    return vcat(batteries, split_df), loads
end


"""
    get_interfaces_dataframe(interconnectors)

Generates a DataFrame of Interfaces information. `kind` is the interconnector's
`InterconnectorKind`, `missing` for an unknown `ICTYPE`.

# Arguments
- `interconnectors`: A `DataFrame` of interconnector data, as returned by `read_interconnectors`.

# Returns
A `DataFrame` containing interfaces details.

# Example
```julia
db = aem_connect()
date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
interfaces_df = get_interfaces_dataframe(read_interconnectors(db, date_range))
println(interfaces_df)
```
"""
function get_interfaces_dataframe(interconnectors)
    interconnectors = copy(interconnectors)
    select!(
        interconnectors,
        :INTERCONNECTORID => :name,
        :REGIONFROM => :from_area,
        :REGIONTO => :to_area,
        :MAXMWIN => :max_flow_from,
        :MAXMWOUT => :max_flow_to,
        :ICTYPE => ByRow(t -> get(_INTERCONNECTOR_KINDS, t, missing)) => :kind,
        # SNOWY1 interfaces are unavailable by default.
        [:REGIONFROM, :REGIONTO] => ByRow((from_, to_) -> (from_ != "SNOWY1") && (to_ != "SNOWY1")) => :available
    )
    return interconnectors
end


"""
    _add_buses!(sys, bus_df)

Adds one `Area` per region and the `ACBus` components of `bus_df` to `sys`.

# Arguments
- `sys`: the `PowerSystems.System`.
- `bus_df`: a `DataFrame` of bus data.
"""
function _add_buses!(sys::PSY.System, bus_df::AbstractDataFrame)
    areas = (Area(; name = row.region) for row in eachrow(unique(bus_df, :region)))
    add_components!(sys, areas)
    buses = (
        ACBus(;
            number = row.bus_id,
            name = row.name,
            base_voltage = row.base_voltage,
            bustype = row.bustype,
            angle = row.angle,
            magnitude = row.magnitude,
            area = get_component(Area, sys, row.region),
            voltage_limits = (min = row.voltage_limits_min, max = row.voltage_limits_max),
            available = true,
        ) for row in eachrow(bus_df)
    )
    return add_components!(sys, buses)
end


"""
    _add_branches!(sys, branch_df)

Adds branches to the system.

# Arguments
- `sys`: The `PowerSystems.System` object.
- `branch_df`: A `DataFrame` of branch data.
"""
function _add_branches!(sys::PSY.System, branch_df::AbstractDataFrame)
    lines = (
        Line(;
            name = row.name,
            available = true,
            active_power_flow = 0.0,
            reactive_power_flow = 0.0,
            arc = Arc(; from = get_bus(sys, row.bus_from), to = get_bus(sys, row.bus_to)),
            r = row.r, # Per-unit
            x = row.x, # Per-unit
            b = (from = row.b / 2, to = row.b / 2), # Per-unit
            rating = row.rate, # Per-unitized by system base_power
            angle_limits = (min = -0.7, max = 0.7),
        ) for row in eachrow(branch_df)
    )
    return add_components!(sys, lines)
end


"""
    _add_loads!(sys, loads_df)

Adds loads to the system.

# Arguments
- `sys`: The `PowerSystems.System` object.
- `loads_df`: A `DataFrame` of load data.
"""
function _add_loads!(sys::PSY.System, loads_df::AbstractDataFrame)
    loads = (
        PowerLoad(;
            name = row.name,
            available = row.available,
            bus = get_bus(sys, row.bus_id),
            active_power = row.active_power, # Per-unitized by device base_power
            reactive_power = 0.0, # Per-unitized by device base_power
            base_power = BASE_POWER, # MVA
            max_active_power = row.max_active_power, # Per-unitized by device base_power
            max_reactive_power = row.max_active_power,
        ) for row in eachrow(loads_df)
    )
    return add_components!(sys, loads)
end


# Median of the non-missing values of `x`, `missing` when there are none.
_group_median(x) = all(ismissing, x) ? missing : median(skipmissing(x))

# `x` with its missing values replaced by the median of its non-missing values.
_fill_group_median(x) = coalesce.(x, _group_median(x))


"""
    _fill_opex(df, variable_opex_df, fixed_opex_df, pm_var_medians, pm_fix_medians) -> DataFrame

A copy of the generators `df` (with `:kind` and `:isp_technology` columns) with the OPEX columns joined
and filled, taking for each missing value the first available of:
1. the unit's own value (`:name => :unit`);
2. the prime-mover median (`:technology => :primemover`);
3. the median of its `kind` and `isp_technology` group;
4. the median of its `kind`.

Values that are present are never replaced. The thermal heat-rate and fuel-price columns are filled
by steps 3 and 4 only.
"""
function _fill_opex(df, variable_opex_df, fixed_opex_df, pm_var_medians, pm_fix_medians)
    median_cols = [
        :variable_opex_aud_mwh, :fixed_opex_aud_kw_year,
        :price_aud, :no_load_heat_input_GJ_per_h, :marginal_heat_rate_GJ_per_MWH,
    ]
    return @chain df begin
        leftjoin(variable_opex_df; on = :name => :unit)
        leftjoin(select(fixed_opex_df, :unit, :fixed_opex_aud_kw_year); on = :name => :unit)
        leftjoin(pm_var_medians; on = :technology => :primemover)
        leftjoin(pm_fix_medians; on = :technology => :primemover)
        transform(
            [:variable_opex_aud_mwh, :variable_opex_aud_mwh_pm] => ByRow(coalesce) => :variable_opex_aud_mwh,
            [:fixed_opex_aud_kw_year, :fixed_opex_aud_kw_year_pm] => ByRow(coalesce) => :fixed_opex_aud_kw_year,
        )
        select(Not([:variable_opex_aud_mwh_pm, :fixed_opex_aud_kw_year_pm]))
        groupby([:kind, :isp_technology])
        transform(median_cols .=> _fill_group_median .=> median_cols)
        groupby(:kind)
        transform(median_cols .=> _fill_group_median .=> median_cols)
    end
end


# Generator of a `kind` (`:renewable`, `:hydro` or `:thermal`) from a row of `get_generators_dataframe`, with a zero
# operation cost.
function _generator(kind::Symbol, row, bus)
    if kind === :renewable
        return RenewableDispatch(;
            name = row.name, available = row.available, bus, active_power = row.active_power,
            reactive_power = row.reactive_power, rating = row.rating, prime_mover_type = row.technology,
            reactive_power_limits = nothing, power_factor = 1.0,
            operation_cost = RenewableGenerationCost(nothing), base_power = row.base_power,
        )
    elseif kind === :hydro
        return HydroDispatch(;
            name = row.name, available = row.available, bus, active_power = row.active_power,
            reactive_power = row.reactive_power, rating = row.rating, prime_mover_type = row.technology,
            active_power_limits = (min = row.min_active_power, max = row.max_active_power),
            reactive_power_limits = nothing, ramp_limits = row.ramp_limits, time_limits = nothing,
            operation_cost = HydroGenerationCost(nothing), base_power = row.base_power,
        )
    elseif kind === :thermal
        return ThermalStandard(;
            name = row.name, available = row.available, status = true, bus, active_power = row.active_power,
            reactive_power = row.reactive_power, rating = row.rating,
            active_power_limits = (min = row.min_active_power, max = row.max_active_power),
            reactive_power_limits = nothing, ramp_limits = row.ramp_limits,
            operation_cost = ThermalGenerationCost(nothing), base_power = row.base_power,
            time_limits = (up = 8.0, down = 8.0), must_run = false, prime_mover_type = row.technology,
            fuel = row.fuel_type,
        )
    end
    throw(ArgumentError("no generator type for kind $kind"))
end


"""
    _add_generation!(sys, gen_df; legacy_batteries = false)

Adds the renewable, hydro, and thermal generators of `gen_df` to `sys` with zero operation costs,
attaching a shared [`NEMStation`](@ref) per station.

# Arguments
- `sys`: the `PowerSystems.System`.
- `gen_df`: a `DataFrame` of generator data.
- `legacy_batteries`: when `true`, also adds the generator unit of each legacy split battery as a
  `ThermalStandard`.

# Returns
`sys`.
"""
function _add_generation!(sys::PSY.System, gen_df::AbstractDataFrame; legacy_batteries::Bool = false)
    stations = Dict(
        String(r.station_id) => NEMStation(; station_id = String(r.station_id), station_name = r.station_name, postcode = r.postcode)
            for r in eachrow(unique(gen_df, :station_id))
    )
    for row in eachrow(gen_df)
        kind = legacy_batteries && row.legacy_battery ? :thermal : row.kind
        kind === :other && continue
        generator = _generator(kind, row, get_bus(sys, row.bus_id))
        add_component!(sys, generator)
        add_supplemental_attribute!(sys, generator, stations[String(row.station_id)])
    end
    return sys
end


# Operation cost of a `kind` (`:renewable`, `:hydro` or `:thermal`) from a row of `_fill_opex`'s output.
function _isp_operation_cost(kind::Symbol, row, variable, fixed)
    if kind === :renewable
        return RenewableGenerationCost(; variable = CostCurve(LinearCurve(variable, 0.0)), fixed)
    elseif kind === :hydro
        return HydroGenerationCost(; variable = CostCurve(LinearCurve(variable)), fixed)
    elseif kind === :thermal
        return ThermalGenerationCost(;
            variable = FuelCurve(;
                value_curve = LinearCurve(row.marginal_heat_rate_GJ_per_MWH, row.no_load_heat_input_GJ_per_h),
                fuel_cost = row.price_aud,
                vom_cost = LinearCurve(variable),
            ),
            fixed, start_up = 100.0, shut_down = 100.0,
        )
    end
    throw(ArgumentError("no operation cost for kind $kind"))
end


"""
    _set_isp_generation_costs!(sys, gen_df)

Replaces the operation cost of each renewable, hydro, and thermal generator of `gen_df` in `sys`
with its ISP 2025 variable/fixed O&M and (for thermal units) affine heat-rate and fuel-price
parameters.

# Arguments
- `sys`: the `PowerSystems.System` containing the generators.
- `gen_df`: a `DataFrame` of generator data, as returned by `get_generators_dataframe`.

# Returns
`sys`.
"""
function _set_isp_generation_costs!(sys, gen_df)
    primemover(x) = PM_MAPPING[x]
    variable_opex_df = transform(read_isp_variable_opex(), :isp_technology => ByRow(primemover) => :primemover)
    fixed_opex_df = transform(read_isp_fixed_opex(), :isp_technology => ByRow(primemover) => :primemover)
    pm_var_medians = combine(
        groupby(variable_opex_df, :primemover),
        :variable_opex_aud_mwh => median ∘ skipmissing => :variable_opex_aud_mwh_pm,
    )
    pm_fix_medians = combine(
        groupby(fixed_opex_df, :primemover),
        :fixed_opex_aud_kw_year => median ∘ skipmissing => :fixed_opex_aud_kw_year_pm,
    )
    # Thermal costs use the 2025 ISP Step Change scenario.
    affine_heatrates = read_isp_thermal_costs_parameters(2025, "Step Change")

    costs = @chain gen_df begin
        subset(:kind => ByRow(!=(:other)))
        leftjoin(affine_heatrates; on = :name => :unit, makeunique = true)
        _fill_opex(variable_opex_df, fixed_opex_df, pm_var_medians, pm_fix_medians)
    end
    for row in eachrow(costs)
        variable = coalesce(row.variable_opex_aud_mwh, 0.0)
        fixed = coalesce(row.fixed_opex_aud_kw_year, 0.0) * row.base_power * 1000.0 / 8760.0
        set_operation_cost!(get_component(Generator, sys, row.name), _isp_operation_cost(row.kind, row, variable, fixed))
    end
    return sys
end

function _add_batteries!(sys::PSY.System, batteries_df::AbstractDataFrame)
    battery_components = (
        EnergyReservoirStorage(;
            name = row.name,
            available = row.available,
            bus = get_bus(sys, row.bus_id),
            prime_mover_type = row.prime_mover_type,
            storage_technology_type = row.storage_technology_type,
            storage_capacity = row.storage_capacity / row.base_power,
            storage_level_limits = row.storage_level_limits,
            initial_storage_capacity_level = row.initial_storage_capacity_level,
            rating = row.rating,
            active_power = 0.0,
            reactive_power = 0,
            reactive_power_limits = (-1.0, 1.0),
            efficiency = row.efficiency,
            base_power = row.base_power,
            input_active_power_limits = (0.0, row.input_limit),
            output_active_power_limits = (0.0, 1.0),
            ext = row.load_duid == row.name ? Dict{String, Any}() : Dict{String, Any}("load_duid" => row.load_duid),
        ) for row in eachrow(batteries_df)
    )
    return add_components!(sys, battery_components)
end


"""
    _add_scheduled_loads!(sys, scheduled_loads_df; nemde = false)

Adds each row of `scheduled_loads_df` to `sys` as an `InterruptiblePowerLoad` with a zero
`LoadCost`. When `nemde` is `false`, non-scheduled loads record `non_scheduled` and `commissioned`
in `ext`.

# Arguments
- `sys`: the `PowerSystems.System`.
- `scheduled_loads_df`: a `DataFrame` as returned by `get_scheduled_loads_dataframe`.
- `nemde`: when `true`, leaves `ext` empty.

# Returns
The result of `add_components!`.
"""
function _add_scheduled_loads!(sys::PSY.System, scheduled_loads_df::AbstractDataFrame; nemde::Bool = false)
    loads = (
        InterruptiblePowerLoad(;
            name = row.name,
            available = row.available,
            bus = get_bus(sys, row.bus_id),
            active_power = 0.0,
            reactive_power = 0.0,
            max_active_power = row.max_active_power,
            max_reactive_power = 0.0,
            base_power = row.base_power,
            operation_cost = LoadCost(; variable = CostCurve(LinearCurve(0.0)), fixed = 0.0),
            # A run build records both flags on the load's registration instead.
            ext = if !nemde && !row.scheduled
                Dict{String, Any}("non_scheduled" => true, "commissioned" => row.commissioned)
            else
                Dict{String, Any}()
            end,
        ) for row in eachrow(scheduled_loads_df)
    )
    return add_components!(sys, loads)
end


function _add_area_interfaces!(sys::PSY.System, interfaces_df::AbstractDataFrame)
    for row in eachrow(interfaces_df)
        ismissing(row.kind) && throw(ArgumentError("interconnector $(row.name) has no valid ICTYPE"))
        interchange = AreaInterchange(;
            name = row.name,
            available = row.available,
            active_power_flow = 0.0,
            from_area = get_component(Area, sys, row.from_area),
            to_area = get_component(Area, sys, row.to_area),
            flow_limits = (row.max_flow_from / BASE_POWER, row.max_flow_to / BASE_POWER),
        )
        add_component!(sys, interchange)
        add_supplemental_attribute!(sys, interchange, NEMInterconnectorRegistration(; kind = row.kind))
    end
    return
end

const _INTERCONNECTOR_KINDS = Dict("REGULATED" => InterconnectorKind.REGULATED, "MNSP" => InterconnectorKind.MNSP)
