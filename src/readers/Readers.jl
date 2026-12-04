"""
    Readers

Read cached NEMWEB market data and bundled ISP inputs. Public reader functions are
also re-exported from `AustralianElectricityMarkets`.
"""
module Readers

using CSV
using Chain
using DataFrames
using Dates
using DuckDB
using Statistics: mean
using AustralianElectricityMarketsCache
import AustralianElectricityMarketsCache: parse_hive_root
import ..AustralianElectricityMarkets: BidType, FCAS_BID_TYPES, NEM_MARKETS

export read_hive, read_units, read_demand, read_fixed_loads, read_bids, read_offers, read_loss_factors
export read_fcas_bids, read_fcas_requirements, read_fcas_prices, read_fcas_dispatch
export read_invoked_constraints, read_constraint_definitions, read_constraint_terms,
    read_constraint_fcas_requirements
export read_interconnectors, read_interconnector_limits,
    read_interconnector_loss_breakpoints, read_interconnector_demand_coefficients,
    read_interconnector_loss_parameters
export read_mnsp_offers, read_mnsp_links
export read_dispatch_limits, read_unit_conditions, read_uigf, read_prices
export read_published_interval
export read_grid_buses, read_grid_substations, read_grid_lines, read_grid_transformers, read_grid_dclinks,
    read_load_participation, read_grid_facilities, read_grid_postcode_buses, read_grid_facility_buses
export read_isp_nodes, read_isp_lines, read_isp_unit_nodes, read_iasr_line_limits, read_iasr_line_losses
export read_affine_heatrates, read_coal_prices, read_gas_prices, read_biomass_prices,
    read_isp_thermal_costs_parameters, read_isp_renewable_costs_parameters,
    read_isp_fixed_opex, read_isp_variable_opex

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
include("grid.jl")
include("isp_topology.jl")

end
