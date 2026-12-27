# The fast-start state of each unit whose energy offer carries a fast-start profile, read per interval.


# The energy bid of `device` whose profile is fast-start at some stamp, the generation side first; `nothing` without one.
# With a `cache` (a dictionary kept by a caller that reads every step), the bid is found once per device.
function _fast_start_bid(device, cache = nothing)
    isnothing(cache) && return _fast_start_bid_uncached(device)
    return get!(() -> _fast_start_bid_uncached(device), cache, (PSY.get_name(device), :bid))
end

function _fast_start_bid_uncached(device)
    cost = nem_offer_cost(device)
    isnothing(cost) && return nothing
    for side in (OfferSide.GEN, OfferSide.LOAD)
        bid = energy_bid(cost, side)
        (isnothing(bid) || isnothing(bid.fast_start_profile)) && continue
        _any_fast_start(device, bid.fast_start_profile) && return bid
    end
    return nothing
end

# Whether a profile held as a static value or a series key is fast-start at some stamp.
_any_fast_start(_, profile::FastStartProfile) = is_fast_start(profile)
function _any_fast_start(device, key::IS.StaticTimeSeriesKey)
    raw = IS.get_time_series_values(device, key)::Vector{NTuple{4, Float64}}
    return any(t -> is_fast_start(FastStartProfile(t)), raw)
end

"""
    cached_window(read_full, cache, key, start_time, len, read_window) -> AbstractVector

Returns the `len` values of a time-series window starting at `start_time`, slicing from a
whole-series read cached under `key` via `read_full()`. Falls back to `read_window()` when
`cache` is `nothing` or the cached read does not cover the window.

# Arguments
- `read_full`: zero-argument callable returning `(timestamps, values)` of the full series.
- `cache`: an `AbstractDict` of cached series reads, or `nothing`.
- `key`: cache key for the series.
- `start_time`: first timestamp of the window.
- `len`: number of intervals in the window.
- `read_window`: zero-argument callable reading the window directly from storage.

# Returns
An `AbstractVector` of the window's values.
"""
function cached_window(read_full::Function, cache, key, start_time::DateTime, len::Integer, read_window::Function)
    isnothing(cache) && return read_window()
    stamps, values = get!(read_full, cache, key)
    i = searchsortedfirst(stamps, start_time)
    if i <= length(stamps) && stamps[i] == start_time && i + len - 1 <= length(values)
        return values[i:(i + len - 1)]
    end
    return read_window()
end

# Converts a whole-series read of the bid field `field` to the values `bid_value` gives for it.
_field_values(::Val{:fast_start_profile}, raw) = FastStartProfile[FastStartProfile(t) for t in raw]
_field_values(::Val{:minimum_load}, raw) = Vector{Float64}(raw)

# The window of the bid field `field` of `device`, as `bid_value`, read through `cache` when one is given.
function _bid_field_window(device, bid, field::Symbol, start_time::DateTime, len::Integer, cache)
    value = getproperty(bid, field)
    value isa IS.StaticTimeSeriesKey || return bid_value(device, bid, field, start_time, len)
    read_full() = (IS.get_time_series_timestamps(device, value), _field_values(Val(field), IS.get_time_series_values(device, value)))
    read_window() = bid_value(device, bid, field, start_time, len)
    return cached_window(read_full, cache, (PSY.get_name(device), field), start_time, len, read_window)
end


"""
    has_fast_start_profile(device) -> Bool

Returns whether any energy bid of `device` carries a fast-start profile
([`is_fast_start`](@ref)) at some interval. For per-interval status, see the `fast_start` field
of [`FastStartUnitInputs`](@ref).

# Arguments
- `device`: the NEM device.

# Returns
`Bool`.
"""
has_fast_start_profile(device) = !isnothing(_fast_start_bid(device))


# The fast-start profile of `device` at each of `stamps`, `nothing` at every stamp without a profile bid.
function _fast_start_profile_window(device, stamps::AbstractVector{DateTime})
    bid = _fast_start_bid(device)
    isnothing(bid) && return fill(nothing, length(stamps))
    value = bid_value(device, bid, :fast_start_profile, first(stamps), length(stamps))
    return value isa AbstractVector ? value : fill(value, length(stamps))
end


"""
    FastStartUnitInputs

The fast-start inputs of one unit at one interval, from [`fast_start_unit_inputs`](@ref), in natural units.

# Fields
- `fast_start`: whether the offer's profile makes the unit fast-start in the interval ([`is_fast_start`](@ref)).
- `side`: the [`OfferSide`](@ref) of the energy bid carrying the profile; the profile applies to the target on
  that side's axis (consumption for a load).
- `start_mode`: the dispatch mode at the start of the interval, from 0 to 4.
- `time_in_mode`: the minutes in `start_mode` at the start of the interval, capped at the mode's length.
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval, minutes.
- `minimum_load`: the offer's `MINIMUMLOAD` at the interval, MW, `0.0` where unpublished.
"""
struct FastStartUnitInputs
    fast_start::Bool
    side::OfferSide
    start_mode::Int
    time_in_mode::Float64
    profile::FastStartProfile
    minimum_load::Float64
end


"""
    fast_start_unit_inputs(device, start_time::DateTime, len::Integer; cache = nothing) -> Vector{FastStartUnitInputs}

Reads the [`FastStartUnitInputs`](@ref) of `device` for `len` intervals starting at `start_time`
from its [`NEM_FAST_START_SERIES`](@ref) time series and fast-start energy bid.

# Arguments
- `device`: a NEMDE unit with [`has_fast_start_profile`](@ref) whose fast-start series have been written.
- `start_time`: first timestamp of the window.
- `len`: number of intervals.
- `cache`: optional `AbstractDict` caching full-series reads across calls, or `nothing`.

# Returns
A `Vector{FastStartUnitInputs}` of length `len`. Throws `ArgumentError` when `device` has no
fast-start profile or its fast-start series are missing.
"""
function fast_start_unit_inputs(device, start_time::DateTime, len::Integer; cache = nothing)
    name = PSY.get_name(device)
    bid = _fast_start_bid(device, cache)
    isnothing(bid) && throw(ArgumentError("\"$name\" has no energy bid with a fast-start profile."))
    PSY.has_time_series(device, PSY.SingleTimeSeries, NEM_FAST_START_SERIES.start_mode) || throw(
        ArgumentError("\"$name\" has no fast-start series; build the System with nem_system."),
    )
    function window(series)
        read_full() = (
            PSY.get_time_series_timestamps(PSY.SingleTimeSeries, device, series),
            PSY.get_time_series_values(PSY.SingleTimeSeries, device, series; ignore_scaling_factors = true),
        )
        read_window() = PSY.get_time_series_values(
            PSY.SingleTimeSeries, device, series; start_time, len, ignore_scaling_factors = true,
        )
        return cached_window(read_full, cache, (name, series), start_time, len, read_window)
    end
    flag, mode, time = window.((NEM_FAST_START_SERIES.flag, NEM_FAST_START_SERIES.start_mode, NEM_FAST_START_SERIES.time_in_mode))
    profiles = _bid_field_window(device, bid, :fast_start_profile, start_time, len, cache)
    loads = isnothing(bid.minimum_load) ? 0.0 : _bid_field_window(device, bid, :minimum_load, start_time, len, cache)
    side = _energy_offer_side(bid.direction)
    return [
        FastStartUnitInputs(
            !iszero(flag[i]), side, Int(mode[i]), time[i], profiles isa AbstractVector ? profiles[i] : profiles,
            loads isa AbstractVector ? loads[i] : Float64(loads),
        ) for i in 1:len
    ]
end


"""
    _set_fast_start_inputs!(sys::PSY.System, grid; observed_cache) -> Nothing

Attaches or replaces the [`NEM_FAST_START_SERIES`](@ref) time series on `grid` (fast-start flag,
starting mode and capped time in mode) for each NEM dispatch device of `sys` with
[`has_fast_start_profile`](@ref) and a time-series observed starting output.

# Arguments
- `sys`: the `System` to update.
- `grid`: the shared single-time-series timestamps.
- `observed_cache`: cache of observed unit states shared across `nemde_inputs` writers.

# Returns
`nothing`.
"""
function _set_fast_start_inputs!(sys::PSY.System, grid; observed_cache)
    stamps = collect(grid)
    res = step(grid)
    _foreach_nem_dispatch_device(sys) do device
        has_fast_start_profile(device) || return
        observed = get_observed_state(device)
        observed.initial_mw isa IS.StaticTimeSeriesKey || return
        states = _cached_observed_states(device, grid, observed_cache)
        flags = [is_fast_start(p) ? 1.0 : 0.0 for p in _fast_start_profile_window(device, grid)]
        series = (
            NEM_FAST_START_SERIES.flag => flags,
            NEM_FAST_START_SERIES.start_mode => [Float64(s.dispatch_mode) for s in states],
            NEM_FAST_START_SERIES.time_in_mode => [s.time_in_mode for s in states],
        )
        for (series_name, values) in series
            replace_single_series!(sys, device, single_series(series_name, stamps, values, res))
        end
        return
    end
    return
end
