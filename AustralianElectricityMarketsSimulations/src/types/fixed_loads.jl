"""
    FixedLoadTimeSeriesParameter

Time-series parameter for a unit's participant fixed loading, as net injection in system-base
per-unit.
"""
struct FixedLoadTimeSeriesParameter <: PSI.TimeSeriesParameter end

"""
    FixedLoadInvokedTimeSeriesParameter

Time-series parameter that is `1.0` at intervals where a unit's fixed loading applies and `0.0`
elsewhere.
"""
struct FixedLoadInvokedTimeSeriesParameter <: PSI.TimeSeriesParameter end
