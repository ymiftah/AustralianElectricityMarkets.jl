"""
    AustralianElectricityMarkets

Reads AEMO's NEMWEB (MMSDM) market data from the parquet cache and builds PowerSystems.jl `System`s of the
National Electricity Market: a regional system with [`RegionalNetworkConfiguration`](@ref), or a NEMDE replica
of a range of dispatch intervals with [`NEMDEConfiguration`](@ref). Start with [`aem_connect`](@ref) and
[`nem_system`](@ref).
"""
module AustralianElectricityMarkets

import InfrastructureSystems as IS
import PowerSystems as PSY
import TimeSeries: TimeArray

using AustralianElectricityMarketsCache: AustralianElectricityMarketsCache, HiveConfiguration, AEMDB, aem_connect
using Chain: @chain
using DataFrames
using Dates
using PowerSystems
using Statistics: median

export HiveConfiguration, aem_connect
export NetworkConfiguration, table_requirements, nem_system, nem_network, dispatch_intervals
export RegionalNetworkConfiguration, NEMDEConfiguration, DISPATCH_INTERVAL
export set_demand!, set_market_bids!, set_regional_availability!
export get_skipped_constraints, get_dropped_terms,
    get_missing_constraint_intervals, get_defaulted_constraint_weights, get_unavailable_constraints
export NEMBuildReport, get_build_report
export MNSPDirection, InterconnectorKind, NEMInterconnectorRegistration, NEMInterconnectorLimits, NEMMNSPLink, NEMMNSPBid, NEMMNSPObservedState
export fcas_service_name
export FCAS_BID_TYPES, FCAS_CONTINGENCY_MARKETS, FCAS_REGULATION_MARKETS, NEM_MARKETS, BidType
export InterconnectorLossModel, interconnector_loss_models, loss_factor, interconnector_losses
export FCASTrapezium,
    get_enablement_min, get_enablement_max,
    get_max_avail, get_lower_slope_coeff, get_upper_slope_coeff,
    scale_fcas_trapezium
export ConstraintSense, ConstraintTerm, UnitTerm, InterconnectorTerm, RegionTerm, FCASRequirement,
    GenericConstraint,
    get_duid, get_bid_type, get_factor, get_interconnector, get_region, get_service, get_devices,
    get_sense, get_constraint_weight, get_rhs, get_invoked,
    get_limit_type, get_source, get_gencon_id, get_effective_date, get_version_no,
    get_terms, get_fcas_requirements
export FCASService, add_fcas_services!, Readers
export NEMUnitState, is_fast_start, has_fast_start_profile
export OfferSide, NEMOfferCost, NEMEnergyBid, NEMFCASBid, BidDirection, FastStartProfile, FCASTrapeziumPoints
export get_energy_bids, get_fcas_bids
export NEMRegistration, NEMTelemetry, NEMObservedState, NEMStation, NEMUnitData, ScheduleType, attach_nem_unit_data!, has_nem_unit_data
export get_registration, get_telemetry, get_observed_state, set_registration!, set_telemetry!, set_observed_state!
export EnergyTieBreak
export nem_dispatch_devices, NEM_DISPATCH_DEVICE_TYPES, is_non_scheduled, is_non_scheduled_load, is_wholesale_demand_response, is_commissioned, has_registration,
    is_semi_scheduled

# NEMDE pipeline stages that `nem_system` runs; public for a custom assembly, not part of the user workflow.
public attach_mnsp_offers!, set_unit_conditions!, add_nem_constraints!, attach_interconnector_flow_limits!,
    attach_interconnector_losses!, set_build_report!, set_nemde_inputs!, check_nemde_availability
# The shipped mock cache that the precompile workloads of this package and its siblings run on.
public PRECOMPILE_HIVE
# Market-rule constants: constraint violation penalty factors, the market price cap and the dispatch interval.
public MARKET_PRICE_CAP_BY_FINANCIAL_YEAR, MARKET_PRICE_FLOOR, financial_year_mpc, published_market_price_cap, constraint_cvp_factor,
    UNIT_RAMP_CVP_FACTOR, INTERCONNECTOR_FLOW_CVP_FACTOR, ENERGY_OFFER_CVP_FACTOR, ENERGY_UIGF_CVP_FACTOR,
    ENERGY_MAX_AVAIL_CVP_FACTOR, AREA_BALANCE_CVP_FACTOR, INTERCONNECTOR_ZERO_CVP_FACTOR, FIXED_LOADING_CVP_FACTOR,
    MNSP_RAMP_CVP_FACTOR, MNSP_OFFER_CVP_FACTOR, MNSP_AVAILABILITY_CVP_FACTOR, MNSP_LOSSES_CVP_FACTOR,
    FCAS_CAPACITY_CVP_FACTOR, FCAS_RAMPING_CVP_FACTOR, FCAS_MAXAVAIL_CVP_FACTOR, FCAS_BDU_RAMPING_CVP_FACTOR,
    FAST_START_CVP_FACTOR, TIE_BREAK_CVP_FACTOR, TIE_BREAK_SERVICE_NAME
# Series names and series access of the NEMDE inputs `nem_system` writes.
public NEM_SERIES, NEM_TELEMETRY_SERIES, NEM_OBSERVED_SERIES, NEM_STATE_INPUT_SERIES, NEM_INTERCONNECTOR_SERIES,
    NEM_MNSP_SERIES, NEM_MNSP_FIXED_LOAD_SERIES, NEM_CONSTRAINT_SERIES, NEM_FAST_START_SERIES,
    energy_offer_series_name, fcas_series_name, fcas_effective_series_name, fcas_ramping_series_name,
    tie_break_series_name, bid_series_name, bid_value, single_series, remove_single_series!, replace_single_series!
# Offer and unit views shared with the dispatch formulations.
public device_region, offer_side, side_suffix, energy_offer_sides, nem_offer_cost, nem_unit_data, energy_bid, has_fixed_load_bid,
    mnsp_bid, MNSP_DIRECTIONS, fcas_offer_key, fcas_side_bid, FCASBidDirection, fcas_bid_direction,
    FCAS_BAND_COUNT, FCAS_INACTIVE_LIMIT_MW, fcas_offer_sides, fcas_upper_regulation_service, other_regulation,
    loss_segments, loss_curve_vertex_values, resolve_term_devices, tie_break_scale, tie_groups,
    tie_break_active_bands, cached_window, check_nemde_constraint_report
# Kernels of the regional reference prices.
public ADMINISTERED_PRICE_CAP_BY_DATE, PRICE_SCALING_FACTOR_LIMIT, administered_price_cap, PriceScalingLink,
    regional_reference_prices, fcas_reference_price
# Scalar derivation kernels of the run inputs.
public fcas_preconditions_ok, fcas_effective_offer, fcas_ramping_limits, effective_energy_availability,
    FCASOutcome, fcas_actual_availability,
    in_fast_start_profile, fixed_load_invoked, effective_fixed_load,
    fcas_state_stranded_ok, fcas_both_sides_stranded_ok, fcas_ramping_active, fcas_ramping_limit,
    composite_ramp_rates, effective_ramp_limit, effective_regulation_max_avail, agc_ramp_rate,
    FAST_START_THRESHOLD_MW, fast_start_mode_length, fast_start_time_in_mode, fast_start_reset_state, FastStartEndState,
    fast_start_end_state, fast_start_next_state,
    FastStartEnvelope, fast_start_envelope, fast_start_ramp_up_limit, fast_start_ramp_exempt,
    FastStartUnitInputs, fast_start_unit_inputs
# Closed-loop inputs: the state-dependent NEMDE inputs recomputed each step of a closed-loop run.
public is_state_dependent_input, closed_loop_input, closed_loop_inputs, ClosedLoopInputs, ClosedLoopFamily,
    closed_loop_family, closed_loop_fcas_values, closed_loop_fcas_select, closed_loop_unit_state

include("constants.jl")
include("types/bid_types.jl")
include("network_configurations.jl")
include("types/fcas.jl")
include("types/generic_constraints.jl")
include("types/interconnector_losses.jl")
include("types/tie_break.jl")
include("types/unit_state.jl")
include("derivations/energy.jl")
include("derivations/prices.jl")
include("derivations/state.jl")
include("derivations/ramps.jl")
include("derivations/tie_break.jl")
include("derivations/fcas.jl")

include("readers/Readers.jl")
using .Readers
using .Readers: _table_is_cached, _require_cached, _aggregate_offers, PRICE_BAND_COLUMNS, BAND_AVAIL_COLUMNS

for name in names(Readers)
    (name == :Readers || !Base.isexported(Readers, name)) && continue
    @eval export $name
    @eval @doc (@doc Readers.$name) $name
end

include("accessors/series_names.jl")
include("types/nem_offer_cost.jl")
include("types/unit_data.jl")
include("derivations/fast_start.jl")
include("types/network_data.jl")
include("types/build_report.jl")
include("accessors/device_flags.jl")
include("accessors/constraints.jl")
include("accessors/bids.jl")
include("accessors/field_docs.jl")
include("system/interface.jl")
include("system/demand.jl")
include("system/split_batteries.jl")
include("system/bids.jl")
include("system/unit_conditions.jl")
include("system/regional_availability.jl")
include("system/fcas.jl")
include("system/mnsp.jl")
include("system/constraints.jl")
include("system/interconnectors.jl")
include("system/penalties.jl")
include("system/components.jl")
include("system/network.jl")
include("system/regional.jl")
include("system/nemde.jl")
include("system/nemde_checks.jl")
include("system/nemde_inputs.jl")

@doc (@doc AustralianElectricityMarketsCache.HiveConfiguration) HiveConfiguration
@doc (@doc AustralianElectricityMarketsCache.aem_connect) aem_connect

include("precompile.jl")

end
