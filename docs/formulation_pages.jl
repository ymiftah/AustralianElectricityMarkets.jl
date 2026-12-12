const FORMULATION_PAGES = [
    "nemde_model", "nemde_energy", "nemde_fcas", "nemde_interconnectors",
    "nemde_fast_start", "nemde_prices",
]

const FORMULATION_FIGURE_DESCRIPTIONS = Dict(
    "nemde_energy" => ["Battery availability in each direction and the range reachable by ramping"],
    "nemde_fcas" => [
        "FCAS enablement with a market-wide requirement and with an added local requirement",
        "FCAS trapezium with its five parameters and three energy targets",
        "Offered and adjusted FCAS trapeziums under AGC limits, AGC ramp rate and UIGF",
        "Contingency trapezium after enabling raise or lower regulation",
        "Offered, scaled, actually available and enabled FCAS quantities",
    ],
    "nemde_interconnectors" => [
        "Quadratic loss curve with its chords, as placed and shifted to zero at zero flow",
        "Three-segment piecewise loss curve showing natural ordering under positive prices and artificial losses without binary ordering variables under negative prices",
        "Piecewise marginal losses and implied inter-regional receiving price across flow segments, with a binding limit congestion zone",
        "Regulated interconnector versus MNSP regional loss allocation and stepped MNSP offer bands clearing against the inter-regional price spread",
    ],
    "nemde_fast_start" => [
        "Fast-start inflexibility profile with fixed output in modes 1 and 2 and a floor in modes 3 and 4",
        "Fast-start mode transition diagram showing modes 0 to 4 and pre-solve starting-mode resets",
        "Worked example of five-minute interval sampling and two-solve fast-start commitment along an inflexibility profile",
        "Post-mode-2 ramp-up ceiling restarted from minimum load compared with standard ramping from metered output",
    ],
    "nemde_prices" => [
        "Constraint violation penalty factors on a logarithmic scale grouped by priority tier",
        "Comparison of arbitrary LP dispatch, NEMDE proportional tie-breaking and a constrained tie break for two equally priced bands",
        "Worked example showing constrained-off generation, constraint shadow price and CVP-ordered network violation versus load shedding",
    ],
)

function formulation_figure_descriptions(content, name)
    descriptions = get(FORMULATION_FIGURE_DESCRIPTIONS, name, String[])
    for (i, matched) in enumerate(eachmatch(r"!\[\]\(([^)]+\.(?:png|svg))\)", content))
        content = replace(content, matched.match => "![$(descriptions[i])]($(matched.captures[1]))")
    end
    return content
end
