<!-- frozen source=fe1605088eb86299bbce0e7471d97fecb0442b81570710f4788512b8d66f6b04 -->
```@meta
EditURL = "../../literate/tutorials/intro_jump.jl"
```

````julia
begin
    using JuMP
    using HiGHS
    using DataFrames
end;
````

# [Economic dispatch in JuMP](@id intro-jump)

Economic dispatch finds the least-cost way to meet electricity demand subject to generator
operating limits and transmission transfer limits. This tutorial builds and solves a small
two-region dispatch problem directly in [JuMP](https://jump.dev) using the open-source
[HiGHS](https://highs.dev) solver.

In the next two tutorials, we represent this same problem in `PowerSystems.jl` and solve it
with `PowerSimulations.jl`, verifying that all three agree.

## The two-region market

Consider a single 1-hour period across two regions, `NSW1` and `VIC1`, connected by a
lossless interconnector (`NSW1-VIC1`) with a transfer limit of 100 MW in either direction:

- `NSW1` has 450 MW of demand, a coal generator (`COAL1`) and a wind farm (`WIND1`).
- `VIC1` has 380 MW of demand and a gas generator (`GAS1`).

Each generator has a minimum and maximum output (MW) and a piecewise-linear marginal cost
curve given as `(quantity_MW, price_$/MWh)` bands:

````julia
regions = ["NSW1", "VIC1"]
demand = Dict("NSW1" => 450.0, "VIC1" => 380.0)
max_flow = 100.0 # MW, NSW1 -> VIC1 (symmetric)

generators = [
    (name = "COAL1", region = "NSW1", min_mw = 100.0, max_mw = 500.0, bands = [(200.0, 25.0), (150.0, 35.0), (150.0, 55.0)]),
    (name = "WIND1", region = "NSW1", min_mw = 0.0, max_mw = 150.0, bands = [(150.0, 0.0)]),
    (name = "GAS1", region = "VIC1", min_mw = 50.0, max_mw = 400.0, bands = [(100.0, 70.0), (200.0, 110.0), (100.0, 250.0)]),
]
gen_by_name = Dict(g.name => g for g in generators)
gen_names = [g.name for g in generators]

DataFrame(
    generator = [g.name for g in generators],
    region = [g.region for g in generators],
    min_MW = [g.min_mw for g in generators],
    max_MW = [g.max_mw for g in generators],
    cost_bands = [join(["$(q) MW @ \$$(p)/MWh" for (q, p) in g.bands], ", ") for g in generators],
)
````

```@raw html
<div><div style = "float: left;"><span>3×5 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">generator</th><th style = "text-align: left;">region</th><th style = "text-align: left;">min_MW</th><th style = "text-align: left;">max_MW</th><th style = "text-align: left;">cost_bands</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "String" style = "text-align: left;">String</th><th title = "String" style = "text-align: left;">String</th><th title = "Float64" style = "text-align: left;">Float64</th><th title = "Float64" style = "text-align: left;">Float64</th><th title = "String" style = "text-align: left;">String</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">COAL1</td><td style = "text-align: left;">NSW1</td><td style = "text-align: right;">100.0</td><td style = "text-align: right;">500.0</td><td style = "text-align: left;">200.0 MW @ &#36;25.0/MWh, 150.0 MW @ &#36;35.0/MWh, 150.0 MW @ &#36;55.0/MWh</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">WIND1</td><td style = "text-align: left;">NSW1</td><td style = "text-align: right;">0.0</td><td style = "text-align: right;">150.0</td><td style = "text-align: left;">150.0 MW @ &#36;0.0/MWh</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">GAS1</td><td style = "text-align: left;">VIC1</td><td style = "text-align: right;">50.0</td><td style = "text-align: right;">400.0</td><td style = "text-align: left;">100.0 MW @ &#36;70.0/MWh, 200.0 MW @ &#36;110.0/MWh, 100.0 MW @ &#36;250.0/MWh</td></tr></tbody></table></div>
```

Sorting each region's cost bands from cheapest to most expensive gives its **merit order**:

![](intro_jump-6.png)

## Building the JuMP model

A JuMP model has three ingredients: **variables**, **constraints**, and an **objective**.

### Decision variables

For each generator and each of its cost bands, we create a variable `cleared[g, b]` bounded
between 0 and the band's width. A generator's total output `dispatch[g]` is the sum of its
cleared bands. A single signed variable `flow` represents power exported from `NSW1` to
`VIC1` (negative values mean flow from `VIC1` to `NSW1`).

````julia
model = Model(HiGHS.Optimizer)
set_silent(model)

@variable(model, 0 <= cleared[g in gen_names, b in eachindex(gen_by_name[g].bands)] <= gen_by_name[g].bands[b][1])
@expression(model, dispatch[g in gen_names], sum(cleared[g, b] for b in eachindex(gen_by_name[g].bands)))
@variable(model, -max_flow <= flow <= max_flow);
````

### Constraints

Each generator must stay within its operating limits, and each region's generation minus its
net exports must equal its demand:

````julia
@constraint(model, gen_min[g in gen_names], dispatch[g] >= gen_by_name[g].min_mw)
@constraint(model, gen_max[g in gen_names], dispatch[g] <= gen_by_name[g].max_mw)

exported(r) = r == "NSW1" ? flow : -flow
@constraint(
    model,
    balance[r in regions],
    sum(dispatch[g.name] for g in generators if g.region == r) - exported(r) == demand[r]
);
````

### Objective

Minimize total generation cost over the 1-hour interval:

````julia
@objective(
    model,
    Min,
    sum(gen_by_name[g].bands[b][2] * cleared[g, b] for g in gen_names for b in eachindex(gen_by_name[g].bands))
);
````

## Solving and reading results

Calling `optimize!` solves the linear program. `value` reads the optimal dispatch and flow,
and `dual` on the power-balance constraint gives each region's marginal price: the cost of
serving one additional MWh of demand in that region.

````julia
optimize!(model)
@assert termination_status(model) == OPTIMAL

results = DataFrame(
    quantity = [
        "COAL1 (MW)",
        "WIND1 (MW)",
        "GAS1 (MW)",
        "Flow NSW1 -> VIC1 (MW)",
        "NSW1 price (\$/MWh)",
        "VIC1 price (\$/MWh)",
        "Total cost (\$)",
    ],
    value = [
        value(dispatch["COAL1"]),
        value(dispatch["WIND1"]),
        value(dispatch["GAS1"]),
        value(flow),
        dual(balance["NSW1"]),
        dual(balance["VIC1"]),
        objective_value(model),
    ],
)
````

```@raw html
<div><div style = "float: left;"><span>7×2 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">quantity</th><th style = "text-align: left;">value</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "String" style = "text-align: left;">String</th><th title = "Float64" style = "text-align: left;">Float64</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">COAL1 (MW)</td><td style = "text-align: right;">400.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">WIND1 (MW)</td><td style = "text-align: right;">150.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">GAS1 (MW)</td><td style = "text-align: right;">280.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">4</td><td style = "text-align: left;">Flow NSW1 -&gt; VIC1 (MW)</td><td style = "text-align: right;">100.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">5</td><td style = "text-align: left;">NSW1 price (&#36;/MWh)</td><td style = "text-align: right;">55.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">6</td><td style = "text-align: left;">VIC1 price (&#36;/MWh)</td><td style = "text-align: right;">110.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">7</td><td style = "text-align: left;">Total cost (&#36;)</td><td style = "text-align: right;">39800.0</td></tr></tbody></table></div>
```

`NSW1` dispatches all 150 MW of zero-cost wind and 400 MW of coal, serving its own 450 MW
demand and exporting 100 MW to `VIC1`. Because the interconnector hits its 100 MW limit,
`VIC1` must serve its remaining 280 MW with `GAS1`. That transmission congestion splits the
regional prices: \$55/MWh in `NSW1` (the marginal coal band) and \$110/MWh in `VIC1` (the
marginal gas band).

![](intro_jump-16.png)

## What is next

Writing every variable and constraint directly in JuMP is clear for three generators and a
single hour, but quickly becomes hard to maintain as you add more technologies, multi-period
time series, and alternative formulations. In [Building a PowerSystems.jl System](@ref intro-psy),
we represent this same two-region market as a structured `PowerSystems.jl` `System`.
