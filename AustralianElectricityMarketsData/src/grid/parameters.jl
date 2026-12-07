# ── Grid electrical parameters: textbook placeholders ────────────────────────────────────────

const _SYSTEM_BASE_MVA = 100.0
const _NOMINAL_FREQUENCY_HZ = 50.0

# Overhead per-circuit values by nominal voltage: r and x in ohm/km, c in nF/km, imax in kA.
# imax from 110 to 500 kV is the median normal rating per circuit of AEMO's NEM lines.
const _LINE_PARAMETER_TABLE = [
    (kv = 500.0, r = 0.02, x = 0.28, c = 12.0, imax = 3.6),
    (kv = 330.0, r = 0.03, x = 0.32, c = 11.0, imax = 2.3),
    (kv = 275.0, r = 0.04, x = 0.33, c = 11.0, imax = 1.5),
    (kv = 220.0, r = 0.059, x = 0.285, c = 10.0, imax = 1.17),
    (kv = 132.0, r = 0.1, x = 0.4, c = 9.0, imax = 0.63),
    (kv = 110.0, r = 0.157, x = 0.4, c = 8.8, imax = 0.8),
    (kv = 66.0, r = 0.18, x = 0.44, c = 8.0, imax = 0.4),
]

# Underground cable at any voltage.
const _CABLE_PARAMETERS = (r = 0.03, x = 0.12, c = 250.0, imax = 0.8)

"""
    RESISTANCE_SCALE_MLF_FIT::Dict{String, Float64}

Multiplier of the table resistance of each resistance class: the nominal voltage in kV of an overhead
row (`"500"`, `"330"`, `"275"`, `"220"`, `"132"`, `"110"`, `"66"`), `"cable"` and `"transformer"`. A class
absent from a scale has factor 1. The table's overhead values are textbook figures at a 75 C conductor
rating temperature, which overstate the losses of the real network. These factors are one per class,
shared by every region, fitted by least squares to AEMO's published marginal loss factors on the odd
calendar months of 2025-07 to 2026-06 (`scripts/grid_validation/layer4_loss_factors.jl`) within [0.5, 1.2].
330 kV sits at the upper bound and 110 kV at the lower one. The 500 kV, 66 kV, cable and transformer
classes carry under 2 percent of the marginal losses, are not identifiable and stay at 1 (the transformers,
whose impedances come from the typical-value table of `_transformer_parameters`, would otherwise fit to the
upper bound). The 220 kV factor is fixed at 1, the textbook value, because Victoria and Tasmania disagree on
it (without Victoria the fit gives 0.67, with it 1.0) and a fitted value made one of them worse than textbook. Fitted to loss factors, they are a calibration of the model's loss scale, not measured resistances.
"""
const RESISTANCE_SCALE_MLF_FIT = Dict{String, Float64}(
    "500" => 1.0, "330" => 1.2, "275" => 0.63, "220" => 1.0, "132" => 0.92, "110" => 0.5, "66" => 1.0,
    "cable" => 1.0, "transformer" => 1.0,
)

"""
    RESISTANCE_SCALE::Dict{String, Float64}

Resistance scale the grid build applies by default (see [`RESISTANCE_SCALE_MLF_FIT`](@ref) for the
classes): a copy of the loss-factor fit. Pass `Dict{String, Float64}()` to the build for the textbook values.
"""
const RESISTANCE_SCALE = copy(RESISTANCE_SCALE_MLF_FIT)

"""
    _resistance_factor(scale, class::AbstractString) -> Float64

Factor of `class` in `scale`, 1 when the class is absent.
"""
function _resistance_factor(scale::AbstractDict, class::AbstractString)
    return Float64(get(scale, class, 1.0))
end

"""
    _nearest_voltage_row(voltage_kv::Real)

Row of the overhead parameter table whose nominal voltage is closest to `voltage_kv`; the
higher row wins a tie. The values are textbook placeholders, not network-specific data.

# Arguments
- `voltage_kv`: line voltage in kV.

# Returns
- `NamedTuple` with fields `kv`, `r`, `x`, `c` and `imax`.
"""
function _nearest_voltage_row(voltage_kv::Real)
    best = _LINE_PARAMETER_TABLE[1]
    for row in _LINE_PARAMETER_TABLE
        abs(row.kv - voltage_kv) < abs(best.kv - voltage_kv) && (best = row)
    end
    return best
end

"""
    _line_parameters(voltage_kv, length_km, circuits, is_cable; resistance_scale = RESISTANCE_SCALE)
        -> NamedTuple{(:r_pu, :x_pu, :b_pu, :rating_mva)}

Per-unit parameters of a branch of `circuits` identical circuits in parallel, on a 100 MVA base
and the line's own voltage (`Z_base = V^2 / 100`). Resistance and reactance are the per-circuit
values times the length divided by the circuit count; susceptance is
`2π·50·c·L·n`; `rating_mva = n·√3·V·I_max`. Per-km values are textbook placeholders chosen by
the nearest nominal voltage (underground cables share one row), not measured data, and the
resistance is multiplied by the factor of its class in `resistance_scale`.

# Arguments
- `voltage_kv`: nominal voltage in kV.
- `length_km`: branch length in km.
- `circuits`: number of parallel circuits.
- `is_cable`: whether the branch is an underground cable.
- `resistance_scale`: factor per resistance class, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `NamedTuple` of `r_pu`, `x_pu`, `b_pu` and thermal `rating_mva` (all circuits, no security factor).
"""
function _line_parameters(
        voltage_kv::Real, length_km::Real, circuits::Integer, is_cable::Bool;
        resistance_scale::AbstractDict = RESISTANCE_SCALE,
    )
    row = is_cable ? _CABLE_PARAMETERS : _nearest_voltage_row(voltage_kv)
    factor = _resistance_factor(resistance_scale, is_cable ? "cable" : string(round(Int, row.kv)))
    z_base = voltage_kv^2 / _SYSTEM_BASE_MVA
    n = max(circuits, 1)
    b_siemens = 2 * pi * _NOMINAL_FREQUENCY_HZ * row.c * 1.0e-9 * length_km * n
    return (
        r_pu = factor * row.r * length_km / n / z_base,
        x_pu = row.x * length_km / n / z_base,
        b_pu = b_siemens * z_base,
        rating_mva = n * sqrt(3) * voltage_kv * row.imax,
    )
end

# Typical two-winding power transformers by nominal voltage pair (kV, high then low): leakage reactance
# `x` in per unit on the unit's own rating, X/R ratio `xr` and unit rating `mva`. Reactances sit at or above
# the IEC 60076-5 minimum short-circuit impedances (12.5 percent from 63 MVA, by agreement above 100 MVA),
# within the 12 to 18 percent common for EHV units and 10 to 14 percent at sub-transmission; X/R ratios are
# typical values, 50 to 60 above 100 MVA and 30 to 35 below. These are assumptions, not equipment data.
# Unit ratings are the median normal rating of AEMO's rated units of the pair in
# NETWORK_STATICRATING (2025-01 archive; 1200 MVA 500/330 kV, 675 MVA 500/220 kV, 280 MVA 330/132 kV,
# 200 MVA 275/132 kV, 333 MVA 275/110 kV, 147 MVA 275/66 kV, 200 MVA 220/110 kV, 65 MVA 132/66 kV);
# pairs AEMO lists no rating for (330/275, 330/220, 500/275, 500/132, 500/66, 330/110, 330/66, 220/132,
# 220/66, 132/110, 110/66, the 33 kV pairs) use the common size of the class.
const _TRANSFORMER_PAIR_TABLE = [
    (hv = 500.0, lv = 330.0, x = 0.18, xr = 60.0, mva = 1200.0),
    (hv = 500.0, lv = 275.0, x = 0.18, xr = 60.0, mva = 750.0),
    (hv = 500.0, lv = 220.0, x = 0.18, xr = 60.0, mva = 675.0),
    (hv = 500.0, lv = 132.0, x = 0.16, xr = 55.0, mva = 250.0),
    (hv = 500.0, lv = 66.0, x = 0.15, xr = 50.0, mva = 150.0),
    (hv = 330.0, lv = 275.0, x = 0.18, xr = 60.0, mva = 1136.0),
    (hv = 330.0, lv = 220.0, x = 0.16, xr = 55.0, mva = 375.0),
    (hv = 330.0, lv = 132.0, x = 0.14, xr = 50.0, mva = 280.0),
    (hv = 330.0, lv = 110.0, x = 0.14, xr = 50.0, mva = 250.0),
    (hv = 330.0, lv = 66.0, x = 0.13, xr = 45.0, mva = 150.0),
    (hv = 275.0, lv = 132.0, x = 0.14, xr = 50.0, mva = 200.0),
    (hv = 275.0, lv = 110.0, x = 0.14, xr = 50.0, mva = 330.0),
    (hv = 275.0, lv = 66.0, x = 0.13, xr = 45.0, mva = 150.0),
    (hv = 220.0, lv = 132.0, x = 0.14, xr = 50.0, mva = 200.0),
    (hv = 220.0, lv = 110.0, x = 0.14, xr = 50.0, mva = 200.0),
    (hv = 220.0, lv = 66.0, x = 0.13, xr = 45.0, mva = 200.0),
    (hv = 132.0, lv = 110.0, x = 0.12, xr = 30.0, mva = 100.0),
    (hv = 132.0, lv = 66.0, x = 0.12, xr = 35.0, mva = 65.0),
    (hv = 132.0, lv = 33.0, x = 0.1, xr = 30.0, mva = 45.0),
    (hv = 110.0, lv = 66.0, x = 0.12, xr = 35.0, mva = 60.0),
    (hv = 110.0, lv = 33.0, x = 0.1, xr = 30.0, mva = 30.0),
]

# Autotransformer reduction as in Britto et al. (arXiv 2605.04289, transformer parameters): a
# transformer of ratio below 3 with both sides at 220 kV or more is an autotransformer, whose impedance
# on its own rating is the two-winding value times (1 - V_LV / V_HV), clamped to this range.
const _AUTOTRANSFORMER_FACTOR_RANGE = (0.2, 0.65)
const _AUTOTRANSFORMER_MIN_KV = 220.0
const _AUTOTRANSFORMER_MAX_RATIO = 3.0
const _TRANSFORMER_MAX_UNITS = 8

"""
    _transformer_pair_row(primary_kv::Real, secondary_kv::Real)

Row of the transformer table for the voltage pair: the exact pair when listed, else the row whose
two voltages are closest in log ratio (the first listed wins a tie).

# Arguments
- `primary_kv`: higher nominal voltage in kV.
- `secondary_kv`: lower nominal voltage in kV.

# Returns
- `NamedTuple` with fields `hv`, `lv`, `x`, `xr` and `mva`.
"""
function _transformer_pair_row(primary_kv::Real, secondary_kv::Real)
    best = _TRANSFORMER_PAIR_TABLE[1]
    best_distance = Inf
    for row in _TRANSFORMER_PAIR_TABLE
        d = abs(log(row.hv / primary_kv)) + abs(log(row.lv / secondary_kv))
        if d < best_distance
            best, best_distance = row, d
        end
    end
    return best
end

"""
    _autotransformer_factor(primary_kv::Real, secondary_kv::Real) -> Float64

Autotransformer reduction `1 - V_LV / V_HV` clamped to [0.20, 0.65] when the ratio is below 3 and both
voltages are at least 220 kV, else 1.

# Arguments
- `primary_kv`: higher nominal voltage in kV.
- `secondary_kv`: lower nominal voltage in kV.

# Returns
- `Float64`: the multiplier of the two-winding leakage reactance.
"""
function _autotransformer_factor(primary_kv::Real, secondary_kv::Real)::Float64
    (secondary_kv >= _AUTOTRANSFORMER_MIN_KV && primary_kv / secondary_kv < _AUTOTRANSFORMER_MAX_RATIO) || return 1.0
    lo, hi = _AUTOTRANSFORMER_FACTOR_RANGE
    return clamp(1 - secondary_kv / primary_kv, lo, hi)
end

"""
    _transformer_parameters(primary_kv, secondary_kv, connected_mva; units = nothing, rating_mva = NaN,
        resistance_scale = RESISTANCE_SCALE) -> NamedTuple{(:r_pu, :x_pu, :rating_mva, :units)}

Parameters of an inferred transformer of the voltage pair on the 100 MVA system base, from a typical-value
table by voltage pair (`_TRANSFORMER_PAIR_TABLE`: leakage reactance on the unit's own rating, X/R and unit
rating), not equipment data. The units in parallel are `units` when given (AEMO's count), else the
connected capacity over the typical unit rating, rounded, from 1 to 8; the rating is `rating_mva` when it is
finite, else units times the typical rating. The reactance is the table value times the
autotransformer reduction ([`_autotransformer_factor`](@ref)) on the own rating, `x_pu = x·100/rating`, and
`r_pu = x_pu / (X/R)` times the `"transformer"` factor of `resistance_scale`.

# Arguments
- `primary_kv`, `secondary_kv`: nominal voltages in kV, higher first.
- `connected_mva`: largest rating of the lines at the lower-voltage bus, the capacity the units serve.
- `units`: transformers in parallel known from AEMO's equipment list, or `nothing`.
- `rating_mva`: AEMO's summed normal rating of those units, or `NaN`.
- `resistance_scale`: factor per resistance class, see [`RESISTANCE_SCALE`](@ref).

# Returns
- `NamedTuple` of `r_pu`, `x_pu`, the applied `rating_mva` and `units`.
"""
function _transformer_parameters(
        primary_kv::Real, secondary_kv::Real, connected_mva::Real;
        units::Union{Nothing, Integer} = nothing, rating_mva::Real = NaN,
        resistance_scale::AbstractDict = RESISTANCE_SCALE,
    )
    row = _transformer_pair_row(primary_kv, secondary_kv)
    n = isnothing(units) ? clamp(round(Int, connected_mva / row.mva), 1, _TRANSFORMER_MAX_UNITS) : max(Int(units), 1)
    rating = isfinite(rating_mva) && rating_mva > 0 ? Float64(rating_mva) : n * row.mva
    x_pu = row.x * _autotransformer_factor(primary_kv, secondary_kv) * _SYSTEM_BASE_MVA / rating
    r_pu = _resistance_factor(resistance_scale, "transformer") * x_pu / row.xr
    return (r_pu = r_pu, x_pu = x_pu, rating_mva = rating, units = n)
end
