const ISP_DATA_DIR = joinpath(@__DIR__, "..", "..", "data", "isp2025")


"""
    read_affine_heatrates()

Read affine heat-input parameters (`HeatInput = no_load_heat_input + marginal_heat_rate * Output`,
in GJ/h vs MW) from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `unit`, `station`, `technology`, `no_load_heat_input_GJ_per_h`, and
`marginal_heat_rate_GJ_per_MWH`.
"""
function read_affine_heatrates()
    file_source = joinpath(ISP_DATA_DIR, "affine_heat_rates.csv")
    return CSV.read(file_source, DataFrame)
end


# An ISP price table in long format: `id_cols`, `year` (first year of the financial year) and
# `price_aud`.
function _read_isp_prices(file_name::String, id_cols)
    return @chain joinpath(ISP_DATA_DIR, file_name) begin
        CSV.read(DataFrame)
        stack(Not(id_cols); variable_name = :year, value_name = :price_aud)
        transform!(
            :year => ByRow(x -> parse(Int, split(x, "-")[1])) => :year,
            :price_aud => ByRow(x -> parse(Float64, strip(x, ['$', ' ']))) => :price_aud,
        )
    end
end


"""
    read_coal_prices()

Reads coal prices from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `station`, `scenario`, `year` and `price_aud`.
"""
read_coal_prices() = _read_isp_prices("coal_prices.csv", [:station, :scenario])


"""
    read_gas_prices()

Reads gas prices from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `station`, `scenario`, `year` and `price_aud`.
"""
read_gas_prices() = _read_isp_prices("gas_prices.csv", [:station, :scenario])


"""
    read_biomass_prices()

Reads biomass prices from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `scenario`, `year` and `price_aud`.
"""
read_biomass_prices() = _read_isp_prices("biomass_prices.csv", [:scenario])


"""
    read_isp_thermal_costs_parameters(year::Int, scenario::String) -> DataFrame

Reads thermal heat-rate and fuel-price parameters from AEMO's 2025 IASR / ISP data for `year` and `scenario`.

# Arguments
- `year::Int`: financial start year to read.
- `scenario::String`: ISP scenario name.

# Returns
A `DataFrame` joining [`read_affine_heatrates`](@ref) with coal, gas, and biomass fuel prices
(`price_aud`). Throws an `ArgumentError` for an unknown `year` or `scenario`.
"""
function read_isp_thermal_costs_parameters(year::Int, scenario::String)
    prices = vcat(read_coal_prices(), read_gas_prices())
    available_scenarios = unique(prices.scenario)
    available_years = unique(prices.year)
    scenario in available_scenarios || throw(ArgumentError("scenario value must be one of $available_scenarios"))
    year in available_years || throw(ArgumentError("year value must be one of $available_years"))
    biomass_price = @chain read_biomass_prices() begin
        subset(:year => ByRow(==(year)), :scenario => ByRow(==(scenario)))
        only(_.price_aud)
    end
    return @chain prices begin
        subset(:year => ByRow(==(year)), :scenario => ByRow(==(scenario)))
        select(Not(:year, :scenario))
        leftjoin(read_affine_heatrates(), _, on = :station)
        # biomass units take the biomass price
        transform([:technology, :price_aud] => ByRow((tech, price) -> tech == "Biomass" ? biomass_price : price) => :price_aud)
    end
end


"""
    read_isp_fixed_opex() -> DataFrame

Reads fixed OPEX (AUD/kW/year) per generator from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `unit` (IASR ID), `isp_technology`, and `fixed_opex_aud_kw_year`.
"""
function read_isp_fixed_opex()
    return @chain joinpath(ISP_DATA_DIR, "fixed_opex.csv") begin
        CSV.read(DataFrame)
        select(:iasr_id => :unit, :technology => :isp_technology, :fixed_opex_aud_kw_year)
    end
end


"""
    read_isp_variable_opex() -> DataFrame

Reads variable OPEX (AUD/MWh sent out) per generator from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `unit` (IASR ID), `isp_technology`, and `variable_opex_aud_mwh`.
"""
function read_isp_variable_opex()
    return @chain joinpath(ISP_DATA_DIR, "variable_opex.csv") begin
        CSV.read(DataFrame)
        select(
            :iasr_id => :unit, :technology => :isp_technology,
            :variable_opex_aud_mwh_sent_out => :variable_opex_aud_mwh,
        )
    end
end


"""
    read_isp_renewable_costs_parameters() -> DataFrame

Reads renewable (Wind and Large scale Solar PV) variable OPEX parameters from AEMO's 2025 IASR / ISP data.

# Returns
A `DataFrame` with `unit` (IASR ID) and `variable_opex_aud_mwh` (AUD/MWh sent out).
"""
function read_isp_renewable_costs_parameters()
    renewable_techs = ["Wind", "Large scale Solar PV"]
    df = read_isp_variable_opex()
    subset!(df, :isp_technology => ByRow(in(renewable_techs)))
    select!(df, Not(:isp_technology))
    return df
end
