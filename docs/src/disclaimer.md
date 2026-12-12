# [Disclaimer](@id disclaimer)

## About the project and author

The `AustralianElectricityMarkets.jl` project grew out of a strong appreciation for the Julia scientific computing ecosystem
and the promise of the [Sienna](https://www.nrel.gov/analysis/sienna.html) platform
(`PowerSystems.jl` and `PowerSimulations.jl`) as a modern, composable foundation for power
system modelling.

This is a hobby project progressed whenever a busy life schedule allows, mostly on weekends
and late evenings. Reaching the current scope was only possible through extensive
use of AI coding assistants, with as much human-in-the-loop design, domain review, and
validation against AEMO documentation and historical dispatch outcomes as time permits.

## Inspiration and acknowledgements

`AustralianElectricityMarkets.jl` builds directly on the
[Sienna](https://www.nrel.gov/analysis/sienna.html) power system modelling platform
developed at NREL, in particular
[`PowerSystems.jl`](https://github.com/NREL-Sienna/PowerSystems.jl) and
[`PowerSimulations.jl`](https://github.com/NREL-Sienna/PowerSimulations.jl):

> Lara, J. D., Barrows, C., Thom, D., Krishnamurthy, D., & Callaway, D. (2021).
> *PowerSystems.jl - A power system data management package for large scale modeling*.
> SoftwareX, 15, 100747.
> [https://doi.org/10.1016/j.softx.2021.100747](https://doi.org/10.1016/j.softx.2021.100747)
>
> Lara, J. D., Barrows, C., Thom, D., Dalvi, S., Callaway, D. S., & Krishnamurthy, D.
> (2024). *PowerSimulations.jl - A Power Systems operations simulation Library*.
> arXiv:2404.03074.
> [https://doi.org/10.48550/arXiv.2404.03074](https://doi.org/10.48550/arXiv.2404.03074)

This work has also been deeply inspired by
[`nempy`](https://github.com/UNSW-CEEM/nempy)
([documentation](https://nempy.readthedocs.io/)), the open-source Python package for
modelling the National Electricity Market dispatch procedure developed by the Collaboration
on Energy and Environmental Markets (CEEM) at UNSW. Many of the NEMDE formulation ideas and
validation benchmarks in this repository owe a great deal to the trail `nempy` blazed:

> Gorman, N., Bruce, A., & MacGill, I. (2022). *Nempy: A Python package for modelling the
> Australian National Electricity Market dispatch procedure*. Journal of Open Source
> Software, 7(70), 3596. [https://doi.org/10.21105/joss.03596](https://doi.org/10.21105/joss.03596)

## Expect rough edges

Because this is an independent, part-time project built rapidly with AI assistance, you
should expect rough edges: edge cases in historical NEMWEB data, incomplete NEMDE features
(see the [Roadmap](@ref)), API churn before v1.0, and occasional bugs or discrepancies
against AEMO's published dispatch results. Do not rely on outputs for commercial or
operational decisions without independent verification.

If you run into a bug, spot a modelling inaccuracy, or have a question or suggestion, please
[open an issue on GitHub](https://github.com/ymiftah/AustralianElectricityMarkets.jl/issues).
Bug reports, validation cases, and pull requests are always welcome.
