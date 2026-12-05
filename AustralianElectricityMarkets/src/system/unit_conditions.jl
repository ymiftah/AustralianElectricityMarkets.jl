"""
    set_unit_conditions!(sys, db, date_range; intervention = 0)

Reads [`read_unit_conditions`](@ref) over `date_range` (including one preceding interval for initial
fast-start state) and attaches [`NEMTelemetry`](@ref) and [`NEMObservedState`](@ref) time series in
natural units to each available NEM dispatch device in `sys`. Throws an `ArgumentError` without
modifying `sys` if any device has missing or invalid required inputs; a repeat call replaces the
written series and structs.

# Arguments
- `sys`: the `PowerSystems.System` containing NEM dispatch devices.
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of five-minute interval-ending stamps (`first <= t < last`).
- `intervention`: `0` for the pricing run, or `1` for the physical run where present (else the
  pricing run).

# Returns
`nothing`.
"""
function set_unit_conditions!(sys, db, date_range; intervention::Integer = 0)
    step(date_range) == DISPATCH_INTERVAL || throw(ArgumentError("unit conditions require five-minute intervals"))
    length(date_range) > 1 || throw(ArgumentError("unit conditions require at least one interval"))
    # One interval before the grid, for the dispatch mode at the first stamp.
    conditions = read_unit_conditions(db, (first(date_range) - DISPATCH_INTERVAL):DISPATCH_INTERVAL:last(date_range); intervention)
    return _set_unit_conditions!(sys, conditions, date_range)
end

function _set_unit_conditions!(sys, conditions::DataFrame, date_range)
    step(date_range) == DISPATCH_INTERVAL || throw(ArgumentError("unit conditions require five-minute intervals"))
    grid = _dispatch_grid(date_range)
    isempty(grid) && throw(ArgumentError("unit conditions require at least one interval"))
    devices = _unit_condition_devices(sys)
    rows = _unit_condition_rows(devices, conditions, grid)
    _check_unit_conditions(devices, rows, conditions, grid)
    _write_unit_conditions!(sys, rows, grid)
    return
end


# One row per available NEM dispatch device of `sys`: whether it is pinned (non-scheduled) or semi-scheduled, and its registration.
function _unit_condition_devices(sys)
    devices = DataFrame(
        order = Int[], device = Any[], DUID = String[], pinned = Bool[], semi = Bool[],
        registration = NEMRegistration[],
    )
    _foreach_nem_dispatch_device(sys) do device
        registration = get_registration(device)
        storage = device isa PSY.Storage
        pinned = is_non_scheduled(device)
        semi = !pinned && !storage && registration.schedule_type == ScheduleType.SEMI_SCHEDULED
        push!(devices, (; order = nrow(devices) + 1, device, DUID = get_name(device), pinned, semi, registration))
        return
    end
    return devices
end


# One row per device and interval of `grid`: the metered conditions, and the previous interval's dispatch mode.
function _unit_condition_rows(devices, conditions, grid)
    metered = _with_has_row(transform(conditions, :DUID => ByRow(String) => :DUID))
    previous = select(
        metered, :DUID, :SETTLEMENTDATE => ByRow(t -> t + DISPATCH_INTERVAL) => :SETTLEMENTDATE,
        :DISPATCHMODE => :PREV_MODE, :DISPATCHMODETIME => :PREV_MODE_TIME, :TOTALCLEARED => :PREV_TOTALCLEARED,
    )
    # `crossjoin` lists each device's stamps in grid order, and `leftjoin!` keeps that order.
    return @chain crossjoin(devices, DataFrame(SETTLEMENTDATE = grid)) begin
        leftjoin!(metered; on = [:DUID, :SETTLEMENTDATE])
        leftjoin!(previous; on = [:DUID, :SETTLEMENTDATE])
        transform!(:HAS_ROW => ByRow(!ismissing) => :HAS_ROW)
        transform!([:registration, :SETTLEMENTDATE] => ByRow(_is_registered) => :registered)
    end
end


# Throws an `ArgumentError` naming the first problem of each device whose `rows` lack or misreport its conditions.
function _check_unit_conditions(devices, rows, conditions, grid)
    # Each problem kind is one subset. A device reports its first: device-wide problems, then the earliest
    # interval, then the kind in the order below.
    report(frame, stage, kind, message) = DataFrame(
        order = frame.order, DUID = frame.DUID, message = map(message, eachrow(frame)),
        priority = [(stage, r.SETTLEMENTDATE, kind) for r in eachrow(frame)],
    )
    present = Set(conditions.DUID)
    live = subset(rows, :pinned => ByRow(!), :HAS_ROW)
    no_rows = @chain devices begin
        subset(:pinned => ByRow(!), :DUID => ByRow(!in(present)))
        insertcols(:SETTLEMENTDATE => first(grid))
    end
    unexplained = @chain rows begin
        subset(:pinned => ByRow(!), :HAS_ROW => ByRow(!), :registered)
        transform(groupby(_, :DUID), nrow => :n)
    end
    missing_value = subset(
        live, [:INITIALMW, :RAMPUPRATE, :RAMPDOWNRATE] =>
            ByRow((mw, up, down) -> any(ismissing, (mw, up, down))),
    )
    negative_ramp = subset(
        live, [:RAMPUPRATE, :RAMPDOWNRATE] => ByRow((up, down) -> coalesce((up < 0) | (down < 0), false)),
    )
    bad_uigf = subset(live, [:UIGF, :semi] => ByRow((uigf, semi) -> semi && (ismissing(uigf) || !isfinite(uigf) || uigf < 0)))
    problems = @chain vcat(
        report(no_rows, 1, 0, r -> "$(r.DUID): no DISPATCHLOAD rows in $(first(grid)) to $(last(grid))"),
        report(
            unexplained, 2, 0,
            r -> "$(r.DUID): missing DISPATCHLOAD row(s) for $(r.n) of $(length(grid)) interval(s) (e.g. $(r.SETTLEMENTDATE))",
        ),
        report(
            missing_value, 4, 1,
            r -> "$(r.DUID): missing INITIALMW/RAMPUPRATE/RAMPDOWNRATE at $(r.SETTLEMENTDATE)",
        ),
        report(
            negative_ramp, 4, 2,
            r -> "$(r.DUID): negative RAMPUPRATE/RAMPDOWNRATE ($(r.RAMPUPRATE)/$(r.RAMPDOWNRATE)) at $(r.SETTLEMENTDATE)",
        ),
        report(bad_uigf, 4, 4, r -> "$(r.DUID) at $(r.SETTLEMENTDATE): missing or invalid UIGF");
        cols = :union,
    ) begin
        sort([:order, :priority])
        unique(:DUID)
    end
    isempty(problems) || throw(ArgumentError("set_unit_conditions!: " * join(problems.message, "; ") * "."))
    return
end


# The series of one device's `unit` rows by name: the observed state and telemetry, with the semi-scheduled UIGF.
function _unit_condition_series(unit, pinned::Bool, semi::Bool)
    # Missing values are NaN, except that a unit with no row has zero initial output and UIGF.
    nan(column) = Float64.(coalesce.(column, NaN))
    enablement(lo, hi) = ismissing(lo) || ismissing(hi) ? (NaN, NaN) : (Float64(lo), Float64(hi))
    series = Pair{String, Vector}[
        NEM_OBSERVED_SERIES.initial_mw => pinned ? zeros(nrow(unit)) : Float64.(coalesce.(unit.INITIALMW, 0.0)),
        NEM_OBSERVED_SERIES.dispatch_mode => nan(unit.PREV_MODE),
        NEM_OBSERVED_SERIES.dispatch_mode_time => nan(unit.PREV_MODE_TIME),
        NEM_OBSERVED_SERIES.previous_target => nan(unit.PREV_TOTALCLEARED),
        NEM_TELEMETRY_SERIES.agc_status => nan(unit.AGCSTATUS),
        NEM_TELEMETRY_SERIES.ramp_up_limit => nan(unit.RAMPUPRATE),
        NEM_TELEMETRY_SERIES.ramp_down_limit => nan(unit.RAMPDOWNRATE),
        NEM_TELEMETRY_SERIES.raise_reg_enablement => enablement.(unit.RAISEREGENABLEMENTMIN, unit.RAISEREGENABLEMENTMAX),
        NEM_TELEMETRY_SERIES.lower_reg_enablement => enablement.(unit.LOWERREGENABLEMENTMIN, unit.LOWERREGENABLEMENTMAX),
        NEM_TELEMETRY_SERIES.raise_reg_max_avail => nan(unit.RAISEREGAVAILABILITY),
        NEM_TELEMETRY_SERIES.lower_reg_max_avail => nan(unit.LOWERREGAVAILABILITY),
    ]
    semi && push!(series, NEM_TELEMETRY_SERIES.uigf => Float64.(coalesce.(unit.UIGF, 0.0)))
    return series
end


# Writes the condition series of every device of `rows` and records their keys in its telemetry and observed state.
function _write_unit_conditions!(sys, rows, grid)
    for unit in groupby(rows, :DUID)
        (; device, pinned, semi) = first(unit)
        series_keys = Dict{String, IS.StaticTimeSeriesKey}()
        for (name, values) in _unit_condition_series(unit, pinned, semi)
            series_keys[name] = replace_single_series!(sys, device, single_series(name, first(grid), values, DISPATCH_INTERVAL))
        end
        _set_unit_data!(sys, device, semi, series_keys)
    end
    return
end


# Holds the keys `series_keys` of the series just written for `device` in its telemetry and observed
# state. `uigf` is removed when the unit is not semi-scheduled, so a repeat call leaves no stale series.
function _set_unit_data!(sys, device, semi::Bool, series_keys::AbstractDict{String, IS.StaticTimeSeriesKey})
    if semi
        uigf = series_keys[NEM_TELEMETRY_SERIES.uigf]
    else
        remove_single_series!(sys, device, NEM_TELEMETRY_SERIES.uigf)
        uigf = nothing
    end
    set_telemetry!(
        device,
        NEMTelemetry(;
            agc_status = series_keys[NEM_TELEMETRY_SERIES.agc_status], uigf,
            ramp_up_limit = series_keys[NEM_TELEMETRY_SERIES.ramp_up_limit],
            ramp_down_limit = series_keys[NEM_TELEMETRY_SERIES.ramp_down_limit],
            raise_reg_enablement = series_keys[NEM_TELEMETRY_SERIES.raise_reg_enablement],
            lower_reg_enablement = series_keys[NEM_TELEMETRY_SERIES.lower_reg_enablement],
            raise_reg_max_avail = series_keys[NEM_TELEMETRY_SERIES.raise_reg_max_avail],
            lower_reg_max_avail = series_keys[NEM_TELEMETRY_SERIES.lower_reg_max_avail],
        ),
    )
    set_observed_state!(
        device,
        NEMObservedState(;
            initial_mw = series_keys[NEM_OBSERVED_SERIES.initial_mw],
            dispatch_mode = series_keys[NEM_OBSERVED_SERIES.dispatch_mode],
            dispatch_mode_time = series_keys[NEM_OBSERVED_SERIES.dispatch_mode_time],
            previous_target = series_keys[NEM_OBSERVED_SERIES.previous_target],
        ),
    )
    return
end
