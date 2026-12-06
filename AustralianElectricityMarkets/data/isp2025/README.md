# ISP 2025 Operational Cost Tables

The CSV files in this directory are extracted from the Australian Energy Market Operator (AEMO)
[2025 Inputs, Assumptions and Scenarios Report (IASR) and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios)
(prepared for the 2026 Integrated System Plan):

- `affine_heat_rates.csv`: thermal generator no-load heat input and marginal heat rate parameters.
- `biomass_prices.csv`: scenario biomass fuel price projections (AUD/GJ).
- `coal_prices.csv`: station-level scenario coal price projections (AUD/GJ).
- `fixed_opex.csv`: generator fixed operating and maintenance cost assumptions (AUD/kW/year).
- `gas_prices.csv`: station-level scenario gas price projections (AUD/GJ).
- `heatrates.csv`: generator average heat rates (GJ/MWh).
- `variable_opex.csv`: generator variable operating and maintenance cost assumptions (AUD/MWh sent out).

## Attribution and Terms

- **Source:** Australian Energy Market Operator Limited (`© AEMO 2025`), *2025 Inputs, Assumptions and Scenarios Report (IASR) / Inputs and Assumptions Workbook*.
- **License scope:** These datasets are **not** licensed under the repository's BSD-3-Clause software license. AEMO Material is included under [AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions), which permits use for any purpose with accurate and appropriate attribution to AEMO as the author, subject to [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices).
- **Third-party inputs:** AEMO's IASR Workbook incorporates projections and technical parameters prepared with external consultants (such as ACIL Allen for fuel price projections and Aurecon for technology cost and technical parameter reviews). AEMO's general copyright permission excludes third-party copyright material; consult the sources and copyright notices in AEMO's 2025 IASR Workbook before relying on or redistributing third-party inputs.
- **Disclaimer:** Data is provided as-is for informational and modelling purposes without any representation or warranty from AEMO or the package authors regarding accuracy, reliability, or completeness. This project is not affiliated with or endorsed by AEMO.
