"""
    Readers

Read cached NEMWEB market data and bundled ISP inputs. Public reader functions are
also re-exported from `AustralianElectricityMarkets`.
"""
module Readers

import AustralianElectricityMarketsCache: islocal, parse_hive_root, sql_quote
import CSV
import DuckDB
import ..AustralianElectricityMarkets: BidType, FCAS_BID_TYPES, NEM_MARKETS

using AustralianElectricityMarketsCache: AEMDB
using Chain: @chain
using DataFrames
using Dates
using Statistics: mean

export read_hive, read_units, read_demand, read_fixed_loads, read_bids, read_offers, read_loss_factors
export read_fcas_bids, read_fcas_requirements, read_fcas_prices, read_fcas_dispatch
export read_invoked_constraints, read_constraint_definitions, read_constraint_terms,
    read_constraint_fcas_requirements
export read_interconnectors, read_interconnector_limits,
    read_interconnector_loss_breakpoints, read_interconnector_demand_coefficients,
    read_interconnector_loss_parameters
export read_mnsp_offers, read_mnsp_links
export read_dispatch_limits, read_unit_conditions, read_uigf, read_prices, read_administered_periods
export read_published_interval
export read_affine_heatrates, read_coal_prices, read_gas_prices, read_biomass_prices,
    read_isp_thermal_costs_parameters, read_isp_renewable_costs_parameters,
    read_isp_fixed_opex, read_isp_variable_opex

public registered_duids, read_demand_with_conditions

include("hive.jl")
include("query_helpers.jl")
include("units.jl")
include("demand.jl")
include("bids.jl")
include("constraints.jl")
include("fcas.jl")
include("interconnectors.jl")
include("mnsp.jl")
include("dispatch.jl")
include("prices.jl")
include("intervals.jl")
include("isp.jl")

end
