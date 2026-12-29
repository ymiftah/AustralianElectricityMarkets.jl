# Batteries AEMO registered as separate generator and load units, with the bidirectional unit that replaced each pair.
# Storage capacity (MWh) and efficiencies are those of the first DUDETAIL version of the bidirectional unit;
# DUDETAIL has none for the pair. KEPBG1/KEPBL1 have no bidirectional unit, so no storage data.
const SPLIT_BATTERIES = [
    (generator = "ADPBA1G", load = "ADPBA1L", bidirectional = "ADPBA1", storage_capacity = 6.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "BALBG1", load = "BALBL1", bidirectional = "BALB1", storage_capacity = 30.0, efficiency = (in = 0.8367, out = 1.0)),
    (generator = "BBATTERY", load = "BBATRYL1", bidirectional = "BBATTERY1", storage_capacity = 100.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "BHBG1", load = "BHBL1", bidirectional = "BHB1", storage_capacity = 50.0, efficiency = (in = 0.84, out = 0.98)),
    (generator = "BOWWBA1G", load = "BOWWBA1L", bidirectional = "BOWWBA1", storage_capacity = 2.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "BULBESG1", load = "BULBESL1", bidirectional = "BULBES1", storage_capacity = 34.0, efficiency = (in = 1.0, out = 1.0)),
    (generator = "CAPBES1G", load = "CAPBES1L", bidirectional = "CAPBES1", storage_capacity = 200.0, efficiency = (in = 1.0, out = 1.0)),
    (generator = "CBWWBA1G", load = "CBWWBA1L", bidirectional = "CBWWBA1", storage_capacity = 2.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "CHBESSG1", load = "CHBESSL1", bidirectional = "CHBESS1", storage_capacity = 200.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "DALNTH01", load = "DALNTHL1", bidirectional = "DALNTH1", storage_capacity = 12.2, efficiency = (in = 0.84, out = 0.98)),
    (generator = "DPNTBG1", load = "DPNTBL1", bidirectional = "DPNTB1", storage_capacity = 50.0, efficiency = (in = 0.868, out = 1.0)),
    (generator = "GANNBG1", load = "GANNBL1", bidirectional = "GANNB1", storage_capacity = 49.85, efficiency = (in = 0.85, out = 1.0)),
    (generator = "HBESSG1", load = "HBESSL1", bidirectional = "HBESS1", storage_capacity = 150.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "HPRG1", load = "HPRL1", bidirectional = "HPR1", storage_capacity = 194.0, efficiency = (in = 1.0, out = 1.0)),
    (generator = "HVWWBA1G", load = "HVWWBA1L", bidirectional = "HVWWBA1", storage_capacity = 4.0, efficiency = (in = 0.92, out = 0.92)),
    (generator = "LBBG1", load = "LBBL1", bidirectional = "LBB1", storage_capacity = 52.0, efficiency = (in = 0.93, out = 0.93)),
    (generator = "PIBESSG1", load = "PIBESSL1", bidirectional = "PIBESS1", storage_capacity = 11.9264, efficiency = (in = 0.9148, out = 0.9709)),
    (generator = "QBYNBG1", load = "QBYNBL1", bidirectional = "QBYNB1", storage_capacity = 20.0, efficiency = (in = 0.946, out = 0.949)),
    (generator = "RESS1G", load = "RESS1L", bidirectional = "RESS1", storage_capacity = 120.0, efficiency = (in = 0.82325, out = 0.82325)),
    (generator = "RIVNBG2", load = "RIVNBL2", bidirectional = "RIVNB2", storage_capacity = 130.0, efficiency = (in = 1.0, out = 1.0)),
    (generator = "TB2BG1", load = "TB2BL1", bidirectional = "TB2B1", storage_capacity = 41.0, efficiency = (in = 0.927, out = 0.927)),
    (generator = "TIBG1", load = "TIBL1", bidirectional = "TIB1", storage_capacity = 250.0, efficiency = (in = 0.84, out = 0.97)),
    (generator = "VBBG1", load = "VBBL1", bidirectional = "VBB1", storage_capacity = 450.0, efficiency = (in = 1.0, out = 1.0)),
    (generator = "WALGRVG1", load = "WALGRVL1", bidirectional = "WALGRV1", storage_capacity = 78.0, efficiency = (in = 0.93, out = 0.93)),
    (generator = "WANDBG1", load = "WANDBL1", bidirectional = "WANDB1", storage_capacity = 150.0, efficiency = (in = 0.84, out = 0.98)),
    (generator = "WDBESSG1", load = "WDBESSL1", bidirectional = "WDBESS1", storage_capacity = 400.0, efficiency = (in = 1.0, out = 1.0)),
]

# The load unit of each split battery, by generator unit.
const _SPLIT_BATTERY_LOADS = Dict(b.generator => b.load for b in SPLIT_BATTERIES)

"""
    _with_split_batteries(batteries_df, scheduled_loads_df, bus_df, units) -> (batteries_df, scheduled_loads_df)

Adds to `batteries_df` one battery, named after its generator unit, for each pair of `SPLIT_BATTERIES` registered in
`units`, and removes the load unit of the pair from `scheduled_loads_df`. A bidirectional unit registered beside its
pair is marked unavailable.

# Arguments
- `batteries_df`: a `DataFrame` as returned by `get_batteries_dataframe`.
- `scheduled_loads_df`: a `DataFrame` as returned by `get_scheduled_loads_dataframe`.
- `bus_df`: a `DataFrame` of bus data, as returned by `get_bus_dataframe`.
- `units`: a `DataFrame` of unit data with `TECHNOLOGY::PrimeMovers` mapped.

# Returns
The two `DataFrame`s, unchanged when `units` has no such pair.
"""
function _with_split_batteries(batteries_df, scheduled_loads_df, bus_df, units)
    capacity = Dict(String(r.DUID) => r.MAXCAPACITY for r in eachrow(units))
    pairs = filter(b -> haskey(capacity, b.generator) && haskey(capacity, b.load), SPLIT_BATTERIES)
    isempty(pairs) && return batteries_df, scheduled_loads_df
    storage = DataFrame(
        DUID = [b.generator for b in pairs],
        MAXSTORAGECAPACITY = [b.storage_capacity for b in pairs],
        STORAGEIMPORTEFFICIENCYFACTOR = [b.efficiency.in for b in pairs],
        STORAGEEXPORTEFFICIENCYFACTOR = [b.efficiency.out for b in pairs],
    )
    split_df = @chain units begin
        select(Not([:MAXSTORAGECAPACITY, :STORAGEIMPORTEFFICIENCYFACTOR, :STORAGEEXPORTEFFICIENCYFACTOR]))
        innerjoin(storage; on = :DUID)
        transform(:DUID => ByRow(d -> PrimeMovers.BA) => :TECHNOLOGY)
        get_batteries_dataframe(bus_df, _)
        transform(:name => ByRow(n -> capacity[_SPLIT_BATTERY_LOADS[n]] / capacity[n]) => :input_limit)
    end
    # Both registrations overlap for some weeks. Market bids make both available, with a zero MAXAVAIL on the idle one.
    replaced = Set(b.bidirectional for b in pairs)
    batteries = transform(batteries_df, [:name, :available] => ByRow((n, a) -> a && !(n in replaced)) => :available)
    loads = subset(scheduled_loads_df, :name => ByRow(!in(Set(b.load for b in pairs))))
    return vcat(batteries, split_df), loads
end
