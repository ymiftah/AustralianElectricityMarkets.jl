---
title: 'AustralianElectricityMarkets.jl: Replicating Australian National Electricity Market dispatch in PowerSimulations.jl'
tags:
  - Julia
  - electricity markets
  - power systems
  - Australian National Electricity Market
  - PowerSimulations.jl
  - economic dispatch
authors:
  - name: Youssef Miftah
    orcid: 0000-0000-0000-0000 # AUTHOR TO COMPLETE
    affiliation: 1
affiliations:
  - name: AUTHOR TO COMPLETE
    index: 1
date: 4 December 2026
bibliography: paper.bib
---

# Summary

Electricity in eastern and southern Australia is traded through the National
Electricity Market (NEM). Every five minutes the market operator, the
Australian Energy Market Operator (AEMO), runs an optimisation program, the
National Electricity Market Dispatch Engine (NEMDE), that sets how much each
generator produces and the price in each of five regions. AEMO publishes the
inputs and results of these runs. `AustralianElectricityMarkets.jl` is an
open-source set of Julia packages that downloads this public data, builds a
model of the power system from it, and solves the five-minute dispatch problem
again, so that researchers can reproduce market outcomes and study changes to
them.

Generative AI coding assistants were used heavily throughout this work: in the
software, its tests and documentation, the benchmark analysis, and the text of
this paper. The AI usage disclosure section gives the details.

# Statement of need

AEMO publishes the operational inputs of dispatch (participant offers, ramp
rates, telemetry, loss equations for the links between regions, and network
constraints) alongside the dispatch outcomes in its Market Management System
Data Model (MMSDM) archive [@aemo_mmsdm]. A dispatch model built from these
inputs can therefore be checked against the published outcomes.

Building such a model requires reading many MMSDM tables and implementing
NEMDE's rules. These include ten markets for frequency control ancillary
services (FCAS, reserves held to keep the system frequency stable) that are
cleared jointly with energy [@aemo_fcas_model], piecewise-linear losses between
regions, penalty factors that rank constraints when they cannot all be met
[@aemo_cvp_schedule], tie-breaking between equally priced offers
[@aemo_constraint_faq], and a two-run procedure for fast-start units.

`AustralianElectricityMarkets.jl` provides a tested pipeline from the public
archive to `PowerSystems.jl` [@lara2021powersystems] and `PowerSimulations.jl`
[@lara2024powersimulations] dispatch problems. Its intended users are
researchers and analysts who study NEM dispatch, pricing, storage operation and
market design, and who need a dispatch model they can inspect, modify and
compare against published outcomes.

# State of the field

`Nempy` [@gorman2022nempy] is an open-source Python package that implements
NEMDE's mixed-integer linear formulation and compares historical intervals
against AEMO outcomes [@nempy_benchmark]. `NEMOSIS` [@gorman2018nemosis] and
`NEMSEER` [@prakash2023nemseer] are open-source Python packages that download
and cache AEMO's historical and forecast tables; they provide data access and
do not model dispatch. `PyPSA` [@brown2018pypsa] is an open-source
energy-system modelling framework. `PowerSystems.jl` [@lara2021powersystems]
is an open-source Julia package for power system data, and
`PowerSimulations.jl` [@lara2024powersimulations] is an open-source operations
simulation framework built on it. As distributed, none of these reads the MMSDM
tables or implements NEMDE's rules.

`AustralianElectricityMarkets.jl` was written as a new Julia [@bezanson2017julia]
package, and not as a contribution to `Nempy`, for two reasons. First, its
purpose is to express NEMDE's rules as `PowerSimulations.jl` formulations on
`PowerSystems.jl` systems, so that the same model runs in that package's
multi-step simulations and can be combined with other formulations written for
it; this requires a different language and modelling stack from `Nempy`'s.
Second, `Nempy`'s benchmark reads inputs from AEMO's NEMDE XML case files
[@nempy_benchmark], whereas `AustralianElectricityMarkets.jl` reads all
interval inputs from the MMSDM tables and codes market-rule constants from
AEMO's published schedules.

# Software design

The software is a workspace of four packages: a cache package (configuration
and `DuckDB` [@raasveldt2019duckdb] connections), a data package (download of
the archive into Parquet files partitioned by month), the main package (table
readers, typed domain structures and `PowerSystems.jl` system construction) and
a simulations package (the NEMDE formulations in `PowerSimulations.jl`, solved
through `JuMP` [@dunning2017jump] with `HiGHS` [@huangfu2018highs]). Three
design choices shape it.

*Inputs are written once, separately from the model.* The main package writes
every NEMDE input when it builds the system, as typed attributes and time
series attached to stock `PowerSystems.jl` devices. The simulations package
never modifies the system. A unit is identified as a NEMDE unit by its attached
data and not by a custom device type. This keeps system serialisation working
and gives all technologies one dispatch interface. The cost is that the
formulations must look up attached data instead of dispatching on device type.

*NEMDE's rules are `PowerSimulations.jl` extensions.* Each mechanism (banded
offers, FCAS, losses, tie-breaking, constraint penalties, fast-start
commitment) is a device, service or constraint formulation. A template builder
assembles presets from energy-only dispatch to full NEMDE, and results are read
through the standard results interface. The cost is a dependency on
`PowerSimulations.jl` internals: the simulations package currently depends on a
fork of `PowerSimulations.jl`, and it cannot be registered in the Julia General
registry until the fork changes are released upstream.

*Market data is stored as Parquet files queried through `DuckDB`.* No database
server is needed, and the cache can be local or in object storage. Inside a
simulation, time series are held in memory instead of an HDF5 file. In a
measurement on REPLACE_AB_N intervals, this made a warm interval
REPLACE_AB_WARM times faster, with a largest difference in solved regional
prices of REPLACE_AB_DIFF \$/MWh between the two storage modes.

# Research impact statement

The evidence of impact available at submission is a reproducible benchmark
against published market outcomes. *[Author to add any publication, study,
external user or integration that uses the software. JOSS requires evidence
that the software is used for research.]*

The benchmark solves REPLACE_N_INT five-minute intervals of 2025, one drawn at
random from each of 1000 equal-count strata of the system demand distribution,
each starting from AEMO's observed initial state. Of REPLACE_N_PRICES regional
energy prices, REPLACE_EXACT agree with the published NEMDE price within 0.001
\$/MWh; the mean signed error is REPLACE_MEAN \$/MWh and the median is
REPLACE_MEDIAN \$/MWh. Unit dispatch targets agree within 0.01 MW for
REPLACE_DISP of unit-intervals, and FCAS prices within 0.001 \$/MWh for
REPLACE_FCAS of prices. `Nempy` reports a mean error of 0.138 \$/MWh on 1000
uniformly drawn intervals of the second half of 2024 [@nempy_benchmark]; the
two samples differ in period, sampling design and inputs, so this is not a
like-for-like comparison.

Three limitations apply. The figures are a second solve of the sample, made
after four corrections that were diagnosed on the same sample, so they are not
an out-of-sample validation. The model does not implement AEMO's re-run of
over-constrained intervals [@aemo_dispatch_procedure], which accounts for the
largest FCAS price error in the sample. For REPLACE_DEGEN of REPLACE_N_PROBE
differing energy and FCAS prices, a perturbation test finds the published price
to be an optimal price of the model within 0.0001 MW of its operating point;
the other differences are not diagnosed.

The benchmark report, with its code, is in the repository
(`benchmarking/report/ldc_benchmark_revised.qmd`), and the repository includes
a script that checks a run against accuracy thresholds
(`benchmarking/check_thresholds.jl`). The figures above are from a run at
commit REPLACE_COMMIT on REPLACE_RUN_DATE. *[Author to archive the run outputs
and rendered report and cite the archive DOI here, so that reviewers can
reproduce the figures.]*

# AI usage disclosure

Generative AI was used heavily throughout this work: in the source code of the
packages, the test suites, the documentation, the benchmark scripts and
analysis, and the text of this paper.

*Tools.* The AI coding assistant Claude Code (Anthropic) was used with Claude
models of the Opus, Sonnet and Haiku families. The versions named in the git
history are Opus 5 and 5.5, Sonnet 4.6, 5 and 5.5, and Haiku 4.5 and 5.5. At
commit `18bc340`, 593 of the repository's 796 commits name Claude in the commit
message, the first on 9 March 2026. *[Author to confirm: whether any other AI
tool was used, and whether AI was used in the commits that do not name it.]*

*Scope.* AI assistants wrote or modified most of the source code, tests,
docstrings and user documentation, wrote the benchmark scripts and analysis
code, and drafted and revised the benchmark report and this paper. *[Author to
confirm or correct this scope, and to state whether AI was used to read AEMO's
documentation and to diagnose differences from published outcomes.]*

*Human contribution and verification.* *[Author to complete. JOSS requires the
authors to state that they reviewed, edited and validated all AI-assisted
outputs and made the core design decisions. State which design decisions the
author made, and how AI-generated code and text were reviewed and validated:
for example line-by-line review, review of selected changes, the automated test
suites, comparison of the formulations against AEMO's documentation, and the
benchmark above. State any part that was not reviewed.]* No AI was used in
correspondence with editors or reviewers.

# Acknowledgements

*[Author to complete: funding, or a statement that the work received no
financial support.]* The software builds on AEMO's public NEMWEB data and on
`PowerSystems.jl`, `PowerSimulations.jl`, `JuMP`, `HiGHS`, `DuckDB` and
`Nempy`.

# References
