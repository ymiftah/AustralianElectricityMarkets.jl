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
    _line_parameters(voltage_kv, length_km, circuits, is_cable)
        -> NamedTuple{(:r_pu, :x_pu, :b_pu, :rating_mva)}

Per-unit parameters of a branch of `circuits` identical circuits in parallel, on a 100 MVA base
and the line's own voltage (`Z_base = V^2 / 100`). Resistance and reactance are the per-circuit
values times the length divided by the circuit count; susceptance is
`2π·50·c·L·n`; `rating_mva = n·√3·V·I_max`. Per-km values are textbook placeholders chosen by
the nearest nominal voltage (underground cables share one row), not measured data.

# Arguments
- `voltage_kv`: nominal voltage in kV.
- `length_km`: branch length in km.
- `circuits`: number of parallel circuits.
- `is_cable`: whether the branch is an underground cable.

# Returns
- `NamedTuple` of `r_pu`, `x_pu`, `b_pu` and thermal `rating_mva` (all circuits, no security factor).
"""
function _line_parameters(
        voltage_kv::Real, length_km::Real, circuits::Integer, is_cable::Bool
    )
    row = is_cable ? _CABLE_PARAMETERS : _nearest_voltage_row(voltage_kv)
    z_base = voltage_kv^2 / _SYSTEM_BASE_MVA
    n = max(circuits, 1)
    b_siemens = 2 * pi * _NOMINAL_FREQUENCY_HZ * row.c * 1.0e-9 * length_km * n
    return (
        r_pu = row.r * length_km / n / z_base,
        x_pu = row.x * length_km / n / z_base,
        b_pu = b_siemens * z_base,
        rating_mva = n * sqrt(3) * voltage_kv * row.imax,
    )
end

"""
    _transformer_parameters(rating_mva::Real) -> NamedTuple{(:r_pu, :x_pu, :rating_mva)}

Placeholder inferred-transformer parameters: the rating is raised to at least 100 MVA, the
leakage reactance is 0.12 pu on the transformer's own rating (`x_pu = 0.12·100/rating`) and
`r_pu = x_pu / 40`, all on the 100 MVA system base.

# Arguments
- `rating_mva`: largest rating of the lines at the lower-voltage bus.

# Returns
- `NamedTuple` of `r_pu`, `x_pu` and the applied `rating_mva`.
"""
function _transformer_parameters(rating_mva::Real)
    rating = max(Float64(rating_mva), 100.0)
    x_pu = 0.12 * _SYSTEM_BASE_MVA / rating
    return (r_pu = x_pu / 40, x_pu = x_pu, rating_mva = rating)
end
