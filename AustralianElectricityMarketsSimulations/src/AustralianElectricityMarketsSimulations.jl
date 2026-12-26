"""
    AustralianElectricityMarketsSimulations

NEMDE in PowerSimulations.jl: the NEM dispatch problems, device, FCAS, generic-constraint and interconnector
formulations, the [`template_nemde`](@ref) builder and the readers of solved results, for systems built by
`nem_system(db, NEMDEConfiguration(); date_range)`.
"""
module AustralianElectricityMarketsSimulations

import AustralianElectricityMarkets
import PowerSimulations as PSI
import PowerSystems as PSY

using AustralianElectricityMarkets: device_region, mnsp_bid, MNSP_DIRECTIONS, BidType, ConstraintSense, FCASService,
    FCAS_REGULATION_MARKETS, GenericConstraint, InterconnectorLossModel, InterconnectorTerm, EnergyTieBreak,
    NEM_SERIES, NEM_TELEMETRY_SERIES, NEM_STATE_INPUT_SERIES, NEM_INTERCONNECTOR_SERIES, NEM_MNSP_SERIES,
    NEM_MNSP_FIXED_LOAD_SERIES, NEM_CONSTRAINT_SERIES, NEMInterconnectorLimits, NEMInterconnectorRegistration,
    InterconnectorKind, NEMMNSPLink, NEMMNSPObservedState, MNSPDirection, OfferSide, RegionTerm, UnitTerm,
    TIE_BREAK_CVP_FACTOR, TIE_BREAK_SERVICE_NAME, DISPATCH_INTERVAL, UNIT_RAMP_CVP_FACTOR,
    INTERCONNECTOR_FLOW_CVP_FACTOR, ENERGY_OFFER_CVP_FACTOR, ENERGY_UIGF_CVP_FACTOR, ENERGY_MAX_AVAIL_CVP_FACTOR,
    AREA_BALANCE_CVP_FACTOR, FIXED_LOADING_CVP_FACTOR, MNSP_RAMP_CVP_FACTOR, MNSP_OFFER_CVP_FACTOR,
    MNSP_AVAILABILITY_CVP_FACTOR, MNSP_LOSSES_CVP_FACTOR, constraint_cvp_factor, energy_offer_series_name, offer_side, side_suffix,
    tie_break_series_name, tie_groups, tie_break_active_bands, has_registration,
    is_semi_scheduled, FCASBidDirection, fcas_bid_direction, fcas_series_name, fcas_service_name, get_bid_type,
    check_nemde_constraint_report, get_devices, get_duid, get_factor, get_interconnector,
    get_region, get_sense, get_terms,
    get_unavailable_constraints, dispatch_intervals, loss_curve_vertex_values, is_non_scheduled, loss_segments,
    nem_dispatch_devices, NEM_DISPATCH_DEVICE_TYPES, nem_offer_cost, energy_bid, has_fixed_load_bid,
    FCAS_CAPACITY_CVP_FACTOR, FCAS_RAMPING_CVP_FACTOR, FCAS_MAXAVAIL_CVP_FACTOR,
    FCAS_BDU_RAMPING_CVP_FACTOR, financial_year_mpc, published_market_price_cap, MARKET_PRICE_FLOOR,
    PriceScalingLink, regional_reference_prices, fcas_reference_price, administered_price_cap, get_fcas_requirements, get_service,
    FCAS_BAND_COUNT, FCAS_INACTIVE_LIMIT_MW, fcas_effective_series_name, fcas_ramping_series_name,
    fcas_upper_regulation_service, fcas_offer_sides, other_regulation, FCASOutcome, fcas_actual_availability, FAST_START_CVP_FACTOR, NEM_FAST_START_SERIES,
    NEMUnitState, has_fast_start_profile, fast_start_unit_inputs, fast_start_end_state, fast_start_next_state, fast_start_envelope,
    fast_start_ramp_up_limit, fast_start_ramp_exempt
using Chain
using DataFrames: DataFrame, ByRow, combine, disallowmissing!, eachrow, groupby, innerjoin, leftjoin, nrow, order, rename, select, sort!, transform
using Dates
using HiGHS
using JuMP

# Reached through PSI/PSY rather than declared as direct dependencies, so they cannot version-skew
# from PowerSimulations.
const IS = PSY.IS
const PM = PSI.PM

include("time_basis.jl")

include("types/parameter_targets.jl")
include("types/unit_slacks.jl")
include("types/constraint_formulations.jl")
include("types/dispatch.jl")
include("types/tie_break.jl")
include("types/interconnector_losses.jl")
include("types/mnsp.jl")
include("types/mnsp_limits.jl")
include("psi_compat.jl")

include("formulations/slacks.jl")
include("formulations/parameter_targets.jl")
include("formulations/generic_constraints.jl")
include("formulations/penalty_costs.jl")
include("checks/nem_constraints.jl")
include("formulations/dispatch.jl")
include("formulations/energy_limits.jl")
include("formulations/fixed_loads.jl")
include("formulations/energy_offers.jl")
include("checks/dispatch_envelope.jl")
include("formulations/storage.jl")
include("formulations/tie_break.jl")
include("formulations/interconnector_losses.jl")
include("formulations/mnsp.jl")
include("formulations/mnsp_limits.jl")
include("formulations/fcas.jl")
include("checks/fcas.jl")
include("checks/nemde_inputs.jl")
include("checks/template.jl")
include("templates/template_nemde.jl")
include("problems/optimizer.jl")
include("problems/nem_dispatch.jl")
include("problems/solve.jl")
include("problems/ocd_rerun.jl")
include("formulations/closed_loop.jl")
include("formulations/fast_start.jl")
include("build_scratch.jl")
include("problems/dispatch_sequence.jl")
include("results/read_results.jl")
include("results/solved.jl")
include("results/fcas_availability.jl")
include("results/violations.jl")
include("results/comparison.jl")
include("results/interconnector_losses.jl")


# User workflow exports.
export interval_hours, interval_cost_coefficient, trading_day_steps, dispatch_chunks
export template_nemde, template_energy_only, template_interconnected, template_losses, template_fcas,
    template_constraints, template_skipped_constraints
export check_template_against_sys, check_fcas_services, check_fcas_requirement_factors, check_dispatch_envelope
export AbstractNEMDispatchProblem, NEMDispatchProblem, NEMClosedLoopDispatchProblem, nemde_optimizer, NEMDE_HIGHS_OPTIONS
export nem_dispatch_sequence, FAST_START_COMMITMENT_NAME
export AbstractNEMDispatch, NEMDispatch, nem_dispatch_participants, set_nem_dispatch_models!
export LinearFactorLimit, FCASMarket, TieBreakMarket, NEMInterconnectorLoss, NEMInterconnectorLossless
export read_solved_interval, read_solved_prices, read_solved_fcas_prices, read_solved_fcas_dispatch,
    read_constraint_violations
export compare_intervals, comparison_summary, read_interconnector_loss_gaps

# PSI container, variable, parameter, constraint, slack, initial-condition, and feedforward types.
public purge_container_state!, NEMDispatchError
public FastStartCommitmentFeedforward, FastStartCommitmentTargetParameter
public EnergyOfferBandVariable, EnergyBandWidthParameter, EnergyLimitTimeSeriesParameter
public FixedLoadTimeSeriesParameter, FixedLoadInvokedTimeSeriesParameter
public NEMUnitSlack, NEMUnitConstraint, AreaBalanceSlack
public NEMConstraintLHS, NEMConstraintLimit, NEMConstraintRHSParameter
public GenericConstraintSlackUp, GenericConstraintSlackDown, GenericConstraintInvocationParameter
public FCASCapacityVariable, FCASSideCapacityVariable, FCASUnitRegulationTarget,
    FCASJointCapacityLHS, FCASJointCapacityConstraint, FCASUnitConstraint, FCASSlack,
    FCASOfferBandVariable, FCASOfferLimitParameter, FCASBandWidthParameter, FCASUpperSlopeParameter,
    FCASLowerSlopeParameter, FCASRampingLimitParameter, InterconnectorFlowSlack
public RampRateTimeSeriesParameter, InitialPowerTimeSeriesParameter, NEMInitialPower, NEMInitialFlow,
    FastStartEndMode, FastStartEndTime
public TieBreakScaleParameter, TieBreakSlackUp, TieBreakSlackDown, TieBreakConstraint
public InterconnectorLossVariable, InterconnectorLossSegmentVariable, InterconnectorLossConstraint,
    InterconnectorLossSegmentFullVariable, LossDemandCoefficientParameter
public MNSPLinkFlowVariable, MNSPLinkConstraint, MNSPLinkDirectionVariable, MNSPLinkLossVariable,
    MNSPLinkBandVariable, MNSPBandWidthParameter, MNSPMaxAvailParameter, MNSPOperatingParameter, MNSPSlack,
    MNSPToAreaLossVariable, MNSPLossAreaParameter


include("precompile.jl")

end
