# AustralianElectricityMarketsSimulations.jl

NEMDE dispatch formulations, problem templates, and comparison utilities in `PowerSimulations.jl`
for `AustralianElectricityMarkets.jl` systems.

## Installation

The package requires Julia 1.13 and is installed from this repository together with the sibling
packages it depends on:

```julia
using Pkg
url = "https://github.com/ymiftah/AustralianElectricityMarkets.jl"
Pkg.add([
    PackageSpec(; url, subdir = "AustralianElectricityMarketsCache"),
    PackageSpec(; url, subdir = "AustralianElectricityMarkets"),
    PackageSpec(; url, subdir = "AustralianElectricityMarketsSimulations"),
])
```

Add `AustralianElectricityMarketsData` the same way to download NEMWEB data. See the
[repository README](../README.md#installation) for pinning a version.

## Use of AI

This package was written with extensive use of AI coding assistants (Anthropic's Claude, OpenAI's
ChatGPT and Google's Antigravity, each to a different extent). See the
[repository README](../README.md#use-of-ai) and the [disclaimer](../docs/src/disclaimer.md).

## License

`AustralianElectricityMarketsSimulations.jl` is dual-licensed:

- **Open-source license:** GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`).
  See `LICENSE` in this directory for the full license text.
- **Commercial license:** Available for proprietary or commercial use without AGPL-3.0 copyleft
  obligations. Contact [Youssef Miftah](https://github.com/ymiftah) for commercial licensing inquiries.

The sibling packages in this workspace (`AustralianElectricityMarkets`,
`AustralianElectricityMarketsCache`, and `AustralianElectricityMarketsData`) remain permissively
licensed under the BSD-3-Clause License.
