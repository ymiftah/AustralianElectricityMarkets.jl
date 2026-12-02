"""
    NEMUnitSlack

Non-negative elastic slack of a unit row under an [`AbstractNEMDispatch`](@ref) formulation, one
container per device type and variant. The key meta is `"<family>|<variant>"`:

- energy offer (`"energy_offer|..."`): `surplus`, `deficit`, `decremental_surplus` and `decremental_deficit`,
  the dispatch above or below the cleared incremental or decremental energy bands.
- energy limit (`"energy_limit|..."`): `max_avail`, `uigf`, `max_avail_out` and `max_avail_in`, the dispatch
  above a raw or forecast availability limit.
- fixed load (`"fixed_load|..."`): `surplus` and `deficit`, the net energy above or below a fixed loading.
- unit ramp (`"unit_ramp|..."`): `up` and `down`, the excess over a ramp rate's base.
- fast-start profile (`"fast_start|..."`): `lower` and `upper`, the energy target below or above a fast-start
  unit's inflexibility profile in the dispatch run of [`nem_dispatch_sequence`](@ref).

Slacks are in system-base per-unit; results read in MW.
"""
struct NEMUnitSlack <: PSI.VariableType end

"""
    AreaBalanceSlack

Variable type of the regional demand-supply balance slacks, keyed by `PSY.Area` with meta `"deficit"` (demand left
unserved, added to the balance as supply) or `"surplus"` (excess generation, removed from it). System-base per-unit.
"""
struct AreaBalanceSlack <: PSI.VariableType end

const AREA_BALANCE_DEFICIT = "deficit"
const AREA_BALANCE_SURPLUS = "surplus"

# Metadata for every `NEMUnitSlack` key meta: JuMP variable base name, CVP factor, and violation report (family, direction).
const _NEM_UNIT_SLACKS = Dict(
    "energy_offer|surplus" => (label = "EnergyOfferSurplusSlack", cvp = ENERGY_OFFER_CVP_FACTOR, family = "energy_offer", direction = "up"),
    "energy_offer|deficit" => (label = "EnergyOfferDeficitSlack", cvp = ENERGY_OFFER_CVP_FACTOR, family = "energy_offer", direction = "down"),
    "energy_offer|decremental_surplus" => (label = "EnergyDecrementalOfferSurplusSlack", cvp = ENERGY_OFFER_CVP_FACTOR, family = "energy_offer", direction = "up"),
    "energy_offer|decremental_deficit" => (label = "EnergyDecrementalOfferDeficitSlack", cvp = ENERGY_OFFER_CVP_FACTOR, family = "energy_offer", direction = "down"),
    "energy_limit|max_avail" => (label = "EnergyMaxAvailSlack", cvp = ENERGY_MAX_AVAIL_CVP_FACTOR, family = "energy_max_avail", direction = "up"),
    "energy_limit|uigf" => (label = "EnergyUIGFSlack", cvp = ENERGY_UIGF_CVP_FACTOR, family = "energy_uigf", direction = "up"),
    "energy_limit|max_avail_out" => (label = "EnergyMaxAvailOutSlack", cvp = ENERGY_MAX_AVAIL_CVP_FACTOR, family = "energy_max_avail", direction = "up"),
    "energy_limit|max_avail_in" => (label = "EnergyMaxAvailInSlack", cvp = ENERGY_MAX_AVAIL_CVP_FACTOR, family = "energy_max_avail", direction = "down"),
    "fixed_load|surplus" => (label = "EnergyFixedLoadSurplusSlack", cvp = FIXED_LOADING_CVP_FACTOR, family = "fixed_load", direction = "up"),
    "fixed_load|deficit" => (label = "EnergyFixedLoadDeficitSlack", cvp = FIXED_LOADING_CVP_FACTOR, family = "fixed_load", direction = "down"),
    "unit_ramp|up" => (label = "UnitRampUpSlack", cvp = UNIT_RAMP_CVP_FACTOR, family = "unit_ramp", direction = "up"),
    "unit_ramp|down" => (label = "UnitRampDownSlack", cvp = UNIT_RAMP_CVP_FACTOR, family = "unit_ramp", direction = "down"),
    "fast_start|lower" => (label = "FastStartLowerSlack", cvp = FAST_START_CVP_FACTOR, family = "fast_start_profile", direction = "down"),
    "fast_start|upper" => (label = "FastStartUpperSlack", cvp = FAST_START_CVP_FACTOR, family = "fast_start_profile", direction = "up"),
)

function _nem_unit_slack_spec(meta::AbstractString)
    spec = get(_NEM_UNIT_SLACKS, meta, nothing)
    isnothing(spec) && throw(ArgumentError("a NEMUnitSlack has no variant named \"$meta\""))
    return spec
end
