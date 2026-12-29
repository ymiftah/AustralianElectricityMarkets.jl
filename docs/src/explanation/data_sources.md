# [Data sources](@id data-sources)

`AustralianElectricityMarkets.jl` relies primarily on AEMO's public **Market
Management System Data Model (MMSDM)** historical data archive on NEMWEB, supplemented by
bundled operational cost tables extracted from AEMO's **2025 Inputs, Assumptions and
Scenarios Report (IASR)** for [`RegionalNetworkConfiguration`](@ref). This page explains
what the MMSDM archive is, how AEMO maintains it, where its documentation lives, what terms
govern its use, and what data-quality caveats to keep in mind.

## What the MMS Data Archive is

The **Market Management System (MMS)** is AEMO's core operational IT platform for running
the National Electricity Market. Its relational schema, the **MMS Data Model (MMSDM)**,
defines the tables that record wholesale market operations: 5-minute dispatch targets and
telemetry (`DISPATCHLOAD`), regional spot prices (`DISPATCHPRICE`), regional demand
(`DISPATCHREGIONSUM`), participant energy and FCAS bids (`BIDDAYOFFER_D`, `BIDPEROFFER_D`),
interconnector flows and loss models (`DISPATCHINTERCONNECTORRES`, `LOSSMODEL`,
`LOSSFACTORMODEL`), generic network and FCAS constraints (`GENCONDATA`,
`DISPATCHCONSTRAINT`, `DISPATCH_FCAS_REQ_CONSTRAINT`), and unit registration metadata
(`DUDETAILSUMMARY`, `DUDETAIL`, `STATION`, `GENUNITS`).

AEMO publishes the public subset of this database in the **NEMWEB MMSDM Historical Data
Archive** (`https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/`). The archive
was originally packaged for market participants to bulk-load into local relational databases
using AEMO's Data Interchange / SQL Loader tooling (`MMSDM_Historical_Data_SQLLoader/DATA/`),
which is why its files use AEMO's `I`/`D`/`C` CSV record format and retain `PUBLIC_DVD_`
naming from the era when archives were distributed on optical media.

Archive history extends back to **July 2009**:

- **July 2009 to December 2014:** Published as monolithic monthly ZIP archives
  (`MMSDM_YYYY_MM.zip`) containing every table for the month. [`populate_legacy_archive`](@ref) reads these remotely via HTTP byte-range requests to
  backfill pre-2015 generic constraint definitions.
- **January 2015 onward:** Published as per-table monthly ZIP archives under each month's
  `MMSDM_Historical_Data_SQLLoader/DATA/` directory, downloaded on demand by
  [`populate`](@ref).

Alongside MMSDM, static CSV tables are bundled under
`AustralianElectricityMarkets/data/isp2025/` extracted from AEMO's
[2025 IASR and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios)
to supply default operational costs in `RegionalNetworkConfiguration`. High-fidelity NEMDE
runs (`NEMDEConfiguration`) use MMSDM exclusively.

## Update frequency and publication lag

AEMO publishes the MMSDM historical archive **monthly**, compiling each calendar month's
tables after month-end once initial market processing wraps up. It is a historical archive,
not a live feed:

- **Lag for recent dates:** The current month (and often the first part of the following
  month) is not yet available in the MMSDM archive. Near-real-time 5-minute and daily files
  live in separate NEMWEB `Current` and `Archive` folders, which the package does not ingest (yet).
- **Registration snapshots:** Certain registration tables (`DUDETAILSUMMARY`, `DUDETAIL`,
  `GENUNITS`, `DUALLOC`, `STATION`, `STATIONOPERATINGSTATUS`, `INTERCONNECTOR`, and
  `INTERCONNECTORCONSTRAINT`) ship the full table in every monthly archive rather than only
  that month's rows. As described in [Package architecture](@ref package-architecture), AEM
  reads the snapshot from the archive month matching `date_range` so that caching newer
  months does not alter historical builds. The storage data under "Battery registrations"
  below is the exception.

## Where to find official documentation

AEMO maintains the authoritative technical references for NEMWEB and the MMS Data Model:

- [AEMO Market Data (NEMWEB)](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb):
  entry point describing public NEMWEB datasets, folder structure, and data access.
- [NEMWEB MMSDM Archive Directory](https://nemweb.com.au/Data_Archive/Wholesale_Electricity/MMSDM/):
  the HTTP directory tree where monthly ZIP archives are hosted, useful for confirming
  whether a specific table and month exist.
- [MMS Data Model Report (Electricity)](https://visualisations.aemo.com.au/aemo/nemweb/MMSDataModelReport/Electricity/MMS%20Data%20Model%20Report.htm):
  the per-table schema reference documenting every table, column name, data type, primary
  key, and field description.
- **MMS Data Model Package Summary and Upgrade / Release Reports** (published under AEMO's
  Wholesale IT Systems / MMS documentation on `aemo.com.au`): document functional table
  groupings and list added, modified, and deprecated tables across Data Model versions.

For how to download, cache, and inspect these tables in Julia, see
[Gather and manage market data](@ref gather-data).

## Data quality, schema evolution, and practical caveats

Because the MMSDM archive is a long-running operational dump spanning more than 15 years of
market rule changes, users should expect occasional irregularities:

- **Missing months, dates, or intervals:** Some tables only exist from the date a market
  feature or rule change took effect, and historical archives occasionally have missing
  files, empty partitions, or missing 5-minute intervals. If a table returns HTTP `404`
  under all known URL patterns for a month, `populate` raises a `MissingDataError`.
- **Schema changes and table replacements:** AEMO evolves the MMS Data Model over time.
  Columns are added to existing tables (for example, `DUDETAILSUMMARY.DISPATCHSUBTYPE`,
  introduced for wholesale demand response units), and whole tables are occasionally retired
  and replaced. For instance, AEMO retired `DISPATCH_FCAS_REQ` after May 2025 and replaced
  it with `DISPATCH_FCAS_REQ_CONSTRAINT`, renaming key columns (`GENCONID` to
  `CONSTRAINTID`, `SETTLEMENTDATE` to `INTERVAL_DATETIME`) and publishing cumulative
  history in each monthly file (which AEM filters back to the archive month). Because
  [`read_hive`](@ref) reads Parquet partitions with `union_by_name = true`, previously
  cached partitions return `NULL` for newly added columns until re-populated with
  `force_new = true`.
- **Market interconnector offers:** The archive has no `DISPATCH_MNSPBIDTRK` after June 2026, and no
  `MNSP_DAYOFFER` or `MNSP_BIDOFFERPERIOD` after July 2026, because Basslink, the last market
  interconnector, became regulated on 1 July 2026. `NEMDEConfiguration` needs these tables only for
  dates with a market interconnector in service.
- **Battery registrations:** Until the second half of 2024 batteries are registered as separate
  generator and load units, the last ones until 11 December 2024. AEMO publishes no storage
  capacity or efficiency for these units. `RegionalNetworkConfiguration` builds each pair as one
  battery, named after the generator unit, with the storage data of the bidirectional unit that
  replaced it at the same station. For dates with such pairs, the cache therefore also needs
  `DUDETAIL` and `DUDETAILSUMMARY` for December 2024 or a later month. For three to four weeks
  both registrations are in force. The system then holds both batteries, with the bidirectional
  one unavailable until `set_market_bids!` is called; a range across the switch-over counts the
  stored energy twice. `NEMDEConfiguration` builds both units, as NEMDE dispatches them. The
  battery of Kennedy Energy Park (`KEPBG1` and `KEPBL1`) is non-scheduled and has no
  bidirectional unit, so regional systems leave out its generator unit.
- **Changing file layouts:** Across different months and tables, AEMO has used monolithic
  pre-2015 ZIPs, single-file `PUBLIC_DVD_<table>_...zip` archives, and multi-part
  `PUBLIC_ARCHIVE#<table>#FILEnn#...zip` archives. `AustralianElectricityMarketsData` probes
  and handles these naming conventions automatically.
- **NEMWEB rate limiting:** Heavy or concurrent downloads frequently trigger HTTP `403` or
  `5xx` responses from NEMWEB. `populate` treats these as transient errors with exponential
  backoff rather than missing data, so re-running `populate` safely gap-fills interrupted
  downloads.
- **Operational data quirks:** Archive rows reflect AEMO's operational market outputs,
  including interventions (`INTERVENTION = 1` vs. `0`), administered price periods, and
  occasional discrepancies between operational dispatch inputs and published outcomes. See
  [Validate inputs and diagnose discrepancies](@ref diagnostics-validation) for tools to
  audit inputs before running simulations.

## Terms of use and licensing

All MMSDM and IASR/ISP data is sourced from the
[Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/) and is copyright
Australian Energy Market Operator Limited (`© AEMO`). Use of AEMO material is governed by
[AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions)
and [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices).

- **As-is provision:** AEMO data is provided as-is, without warranty of accuracy,
  completeness, or fitness for any particular purpose.
- **Attribution and redistribution:** Users who publish analyses or redistribute derived
  datasets built from MMSDM or IASR tables are responsible for complying with AEMO's
  copyright terms and attribution requirements.
- **Separation from software licenses:** The open-source and commercial software licenses of
  `AustralianElectricityMarkets.jl` apply only to the Julia source code in this repository,
  not to AEMO data downloaded at runtime or bundled under `data/isp2025/`. This project is
  an independent open-source effort and is not affiliated with, sponsored by, or endorsed by
  AEMO.
