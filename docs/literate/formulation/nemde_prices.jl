using CairoMakie #hide

# # [Violations, tie-breaking and prices](@id nemde-prices)
#
# Symbols follow the [notation table](@ref nemde-notation).
#
# ## Generic constraints
#
# NEMDE has no model of individual transmission lines. A network limit is supplied as a
# **generic constraint**: a linear combination of unit outputs, FCAS enablement and
# interconnector flows, compared with a number.
#
# ```math
# \sum_uw_{g,u}\,p_u+\sum_{u,j}w_{g,u,j}\,f_{u,j}+\sum_iw_{g,i}\,x_i
# \;\{\le,\,=,\,\ge\}\;b_g.
# ```
#
# The coefficients ``w`` say how much each unit, service or interconnector contributes to
# the limit. AEMO's engineers derive them offline from network studies. The right-hand side
# ``b_g`` is recomputed for every interval from current system conditions, such as line
# ratings and the output of plant that is not dispatched.
#
# Generic constraints serve three purposes.
#
# - **Network limits.** A thermal, voltage or stability limit, written in terms of the
#   units and interconnectors that load the limiting element.
# - **FCAS requirements.** How much of each reserve service must be enabled, and where; see
#   [FCAS capability and co-optimisation](@ref nemde-fcas).
# - **Operational instructions**, such as holding an interconnector at zero flow during an
#   outage.
#
# Several hundred are active in a typical interval. Constraints are grouped into sets, and
# AEMO switches sets on and off as network conditions change. Each constraint also has
# versions over time, so the definition that applies is the one in force for a trading interval.
#
# The sign of a coefficient alone does not say whether a unit is held back or pushed up.
# In a ``\le`` constraint, a unit with a positive coefficient is held back when the
# constraint binds. In a ``\ge`` constraint, the same unit is pushed up. AEMO sets out the
# conventions in its
# [Constraint Formulation Guidelines, §§4-5](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/constraint-formulation-guidelines.pdf).
#
# !!! note "Published right-hand sides in AustralianElectricityMarkets"
#     **AEMO:** computes each right-hand side from live system measurements.
#     **AustralianElectricityMarkets:** uses the right-hand side AEMO published for the
#     interval. It does not recompute it, so it reproduces the limits that applied and cannot
#     answer what the limit would have been under different conditions.
#
# !!! note "Assumption in AustralianElectricityMarkets"
#     **AEMO:** evaluates each constraint using its applicable participant and interconnector
#     terms. The published documents do not say how a term of a unit that is not registered is
#     treated. **AustralianElectricityMarkets:** drops a unit term whose unit is not in the
#     `System` and records it in the build report. It assumes that a dropped term of a unit
#     not registered over the run range (retired or not yet registered) contributes zero. A
#     constraint whose only terms are dropped is skipped when it can never bind at its
#     invoked intervals (reason `:vacuous_unknown_duid`). The run checks reject every other
#     dropped term and skipped constraint, so the model is never built on a partial left-hand
#     side; read the records with `get_dropped_terms` and `get_skipped_constraints`.
#
# ## When constraints cannot all be met
#
# A dispatch must be produced every five minutes, whatever the system conditions. Almost
# every constraint in NEMDE can therefore be violated, at a price. A violated constraint
# gets a slack ``\sigma`` on the side that relaxes it:
#
# ```math
# \mathrm{LHS}_g-\sigma_g^{\mathrm{sur}}\le b_g,\qquad
# \mathrm{LHS}_g+\sigma_g^{\mathrm{def}}\ge b_g,\qquad
# \mathrm{LHS}_g+\sigma_g^{\mathrm{def}}-\sigma_g^{\mathrm{sur}}=b_g.
# ```
#
# Each MW of slack costs the constraint's **constraint violation penalty (CVP) factor**
# ``v`` times the market price cap:
#
# ```math
# C_V=h\;\mathrm{MPC}\sum_nv_n\,\sigma_n.
# ```
#
# Multiplying by the market price cap, the highest price any
# offer can have, guarantees that violating a constraint with a factor above 1 costs more
# than accepting any offer. The factors therefore act as a ranking. When two constraints
# conflict, the one with the lower factor gives way.
#
# The factors that matter for the constraints in these chapters are listed below, from
# AEMO's [Schedule of Constraint Violation Penalty Factors, v8.0, effective 2 December 2025](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf).
#
# | Item | Constraint | Factor | Chapter |
# | --- | --- | --- | --- |
# | 3 | Unit ramp rate | 1155 | [Energy](@ref nemde-energy) |
# | 4 | MNSP ramp rate | 1155 | [Interconnectors](@ref nemde-interconnectors) |
# | 5 | Interconnector flow limit | 1150 | [Interconnectors](@ref nemde-interconnectors) |
# | 8, 9 | Cleared bands equal the target, for units and for an MNSP | 1135 | [Energy](@ref nemde-energy) |
# | 10 | Fast-start inflexibility profile | 1130 | [Fast-start](@ref nemde-fast-start) |
# | 12 | Wind and solar forecast (UIGF) | 385 | [Energy](@ref nemde-energy) |
# | 14 | Unit availability | 370 | [Energy](@ref nemde-energy) |
# | 16, 17 | MNSP availability and losses | 365 | [Interconnectors](@ref nemde-interconnectors) |
# | 19 | FCAS maximum availability | 155 | [FCAS](@ref nemde-fcas) |
# | 20 | Joint energy and regulation ramping | 155 | [FCAS](@ref nemde-fcas) |
# | 21 | Regulation ramping shared by the two sides of a battery | 155 | [FCAS](@ref nemde-fcas) |
# | 22, 23 | Regional energy balance: unserved demand and excess generation | 150 | [Energy](@ref nemde-energy) |
# | 24 | FCAS trapezium and joint capacity limits | 70 | [FCAS](@ref nemde-fcas) |
# | | Generic constraints | Set per constraint | This chapter |
# | 53 | Tie-breaking | 0.000001 | This chapter |
#
# Read from the top, the table says what NEMDE protects most. It leaves demand unserved
# (150) before it exceeds a unit's declared availability (370), and it exceeds availability
# before it asks a unit to ramp faster than it can (1155). Generic constraints carry their
# own factor, and most network limits rank below the regional energy balance. The schedule
# lists further items that are outside these chapters.

let #hide
    labels = [ #hide
        "Tie-breaking (53)", #hide
        "Typical network limit (illustrative)", #hide
        "FCAS trapezium & joint capacity (24)", #hide
        "Regional energy balance (22, 23)", #hide
        "FCAS avail. & joint ramping (19 to 21)", #hide
        "MNSP availability & losses (16, 17)", #hide
        "Unit availability (14)", #hide
        "Wind & solar forecast, UIGF (12)", #hide
        "Fast-start profile (10)", #hide
        "Cleared bands = target (8, 9)", #hide
        "Interconnector flow limit (5)", #hide
        "Unit & MNSP ramp rates (3, 4)", #hide
    ] #hide
    vals = [1.0e-6, 30.0, 70.0, 150.0, 155.0, 365.0, 370.0, 385.0, 1130.0, 1135.0, 1150.0, 1155.0] #hide
    val_labels = ["1e-6", "30", "70", "150", "155", "365", "370", "385", "1130", "1135", "1150", "1155"] #hide
    colors = [ #hide
        :mediumpurple, #hide
        :deepskyblue, :deepskyblue, #hide
        :gold, #hide
        :mediumseagreen, #hide
        :darkorange, :darkorange, :darkorange, #hide
        :tomato, :tomato, :tomato, :tomato, #hide
    ] #hide
    fig = Figure(size = (880, 470)) #hide
    ax = Axis( #hide
        fig[1, 1]; #hide
        xlabel = "CVP factor (multiples of MPC, log scale)", #hide
        title = "NEMDE constraint violation penalty (CVP) hierarchy", #hide
        titlesize = 15, #hide
        xscale = log10, #hide
        yticks = (eachindex(labels), labels), #hide
        xticks = ([1.0e-6, 1.0e-3, 1.0, 10.0, 100.0, 1000.0], ["1e-6", "1e-3", "1", "10", "100", "1000"]), #hide
    ) #hide
    vlines!(ax, [1.0]; color = (:gray, 0.55), linestyle = :dash, linewidth = 1.5) #hide
    text!(ax, 1.35, 1.6; text = "Factor = 1\n(1 x MPC)", align = (:left, :bottom), fontsize = 9.5, color = :lightgray) #hide
    for i in eachindex(vals) #hide
        lines!(ax, [1.0e-7, vals[i]], [i, i]; color = colors[i], linewidth = 5) #hide
        scatter!(ax, [vals[i]], [i]; color = colors[i], markersize = 11) #hide
        text!(ax, vals[i] * 1.45, i; text = val_labels[i], align = (:left, :center), fontsize = 10.5, color = :white) #hide
    end #hide
    xlims!(ax, 1.0e-7, 2.5e4) #hide
    ylims!(ax, 0.3, length(vals) + 0.7) #hide
    tier_colors = [:mediumpurple, :deepskyblue, :gold, :mediumseagreen, :darkorange, :tomato] #hide
    tier_labels = [ #hide
        "Tie-breaking", #hide
        "Network & FCAS trapezium", #hide
        "Regional energy balance", #hide
        "FCAS avail. & joint ramping", #hide
        "Unit & MNSP availability", #hide
        "Physical & structural limits", #hide
    ] #hide
    Legend( #hide
        fig[2, 1], #hide
        [PolyElement(color = c) for c in tier_colors], #hide
        tier_labels; #hide
        orientation = :horizontal, #hide
        nbanks = 2, #hide
        tellwidth = false, #hide
        labelsize = 10.5, #hide
    ) #hide
    rowgap!(fig.layout, 8) #hide
    fig #hide
end #hide

# *CVP factors from AEMO's schedule on a logarithmic scale (multiples of the market price
# cap). When constraints conflict, lower factors yield first; factors above 1 outrank any
# energy offer.*
#
# ## Offers at the same price
#
# When two offer bands in a region have the same price, the cost is the same whichever one
# is used, and a linear programme would pick arbitrarily. NEMDE instead shares the dispatch
# between them in proportion to their size. Two bands ``a`` and ``b`` are **price-tied** if
# their loss-adjusted prices are within 0.000001 dollars per MWh of each other. For each
# tied pair NEMDE adds:
#
# ```math
# \frac{q_a}{Q_a}-\frac{q_b}{Q_b}+\sigma_{ab}^{+}-\sigma_{ab}^{-}=0.
# ```
#
# The constraint asks that both bands be used to the same fraction. Its slacks carry the
# smallest factor in the schedule, item 53, so any other constraint overrides it. A band
# held back by a ramp limit or a network constraint breaks the tie.
#
# !!! note "Assumption in AustralianElectricityMarketsSimulations"
#     **AEMO:** item 53 lists a CVP factor of `0.000001` and does not state the unit of the
#     slack. **AustralianElectricityMarketsSimulations:** assumes the factor is itself a price, and
#     prices tie-breaking slacks at `TIE_BREAK_CVP_FACTOR` (`1e-6` \$/MWh) directly, without
#     multiplying by `MPC`. NEMDE's solver files (`NemSpdOutputs`) agree: they list a
#     `TieBreakPrice` of `1E-6` beside penalty prices already multiplied by `MPC`.
#
# Tie-breaking applies to energy offers and bids only. Equally priced FCAS offers are
# dispatched in whatever proportion the solver arrives at.
#
# For example, two generators each offer a band at \$50/MWh, of 100 MW and 50 MW, and 90 MW
# is needed from them. Tie-breaking gives 60 MW and 30 MW, 60 per cent of each.

let #hide
    a_disp = [90.0, 60.0, 45.0] #hide
    b_disp = [0.0, 30.0, 45.0] #hide
    a_pct = [90, 60, 45] #hide
    b_pct = [0, 60, 90] #hide
    xs = 1:3 #hide
    dx = 0.19 #hide
    w = 0.34 #hide
    fig = Figure(size = (860, 370)) #hide
    ax = Axis( #hide
        fig[1, 1]; #hide
        ylabel = "Dispatched (MW)", #hide
        title = "Dispatch of two \$50/MWh bands (90 MW required)", #hide
        titlesize = 15, #hide
        xticks = (xs, ["Arbitrary LP\ncorner", "NEMDE\ntie-breaking", "Tie broken\n(Band A <= 45 MW)"]), #hide
    ) #hide
    barplot!(ax, xs .- dx, fill(100.0, 3); width = w, color = (:gray, 0.14), strokecolor = (:gray, 0.65), strokewidth = 1.2) #hide
    barplot!(ax, xs .+ dx, fill(50.0, 3); width = w, color = (:gray, 0.14), strokecolor = (:gray, 0.65), strokewidth = 1.2) #hide
    barplot!(ax, xs .- dx, a_disp; width = w, color = :steelblue) #hide
    barplot!(ax, xs .+ dx, b_disp; width = w, color = :mediumseagreen) #hide
    lines!(ax, [3.0 - dx - w / 2 - 0.04, 3.0 - dx + w / 2 + 0.04], [45.0, 45.0]; color = :tomato, linestyle = :dash, linewidth = 2.5) #hide
    text!(ax, 3.0 - dx, 48.0; text = "Cap: 45 MW", align = (:center, :bottom), fontsize = 10, color = :tomato) #hide
    for i in xs #hide
        text!(ax, i - dx, a_disp[i] / 2; text = "$(Int(a_disp[i])) MW\n($(a_pct[i])%)", align = (:center, :center), fontsize = 10.5, font = :bold, color = :white) #hide
        if b_disp[i] >= 25.0 #hide
            text!(ax, i + dx, b_disp[i] / 2; text = "$(Int(b_disp[i])) MW\n($(b_pct[i])%)", align = (:center, :center), fontsize = 10.5, font = :bold, color = :white) #hide
        else #hide
            text!(ax, i + dx, b_disp[i] + 4.0; text = "0 MW\n(0%)", align = (:center, :bottom), fontsize = 10.5, color = :lightgray) #hide
        end #hide
    end #hide
    ylims!(ax, 0.0, 114.0) #hide
    Legend( #hide
        fig[2, 1], #hide
        [ #hide
            PolyElement(color = :steelblue), #hide
            PolyElement(color = :mediumseagreen), #hide
            PolyElement(color = (:gray, 0.18), strokecolor = (:gray, 0.7), strokewidth = 1.2), #hide
            LineElement(color = :tomato, linestyle = :dash, linewidth = 2.5), #hide
        ], #hide
        ["Band A (100 MW offered)", "Band B (50 MW offered)", "Offered band capacity", "Binding cap on Band A"]; #hide
        orientation = :horizontal, #hide
        tellwidth = false, #hide
        labelsize = 11, #hide
    ) #hide
    rowgap!(fig.layout, 8) #hide
    fig #hide
end #hide

# *Three ways to clear 90 MW from two bands offered at \$50/MWh (100 MW and 50 MW). NEMDE
# tie-breaking clears 60 per cent of each band unless a tighter constraint caps one band.*
#
# ## From the solution to prices
#
# ### Energy
#
# The price of energy in a region is the marginal value ``\lambda_r`` of its energy
# balance: the change in the objective if the region's demand rose by 1 MW. The objective
# is in dollars over an interval of ``h`` hours, so the price in dollars per MWh is
#
# ```math
# P_r=\frac{\lambda_r}{h}.
# ```
#
# With no binding network constraint and no interaction with FCAS, this is the loss-adjusted
# price of the most expensive band in use. With a binding constraint it need not be the price of any
# single offer. Serving one more MW may mean raising one unit and lowering another to keep
# within the limit, and the price is the net cost of that combination.
#
# This is also why a unit can be dispatched while its offer is above the regional price, or
# left idle while its offer is below it. A generic constraint is forcing the outcome. Every
# unit in the region is still settled at the regional price times its loss factor.
#
# ### FCAS
#
# The price of an FCAS service in a region is the sum of the marginal values ``\mu_g`` of
# the generic constraints that require that service from that region. More than one usually
# applies: a requirement for the whole market, and one for a region that could be cut off.
# See [FCAS prices](@ref fcas-pricing).
#
# ### What the published price adds
#
# The price from the optimisation is published as the **regional original price (ROP)**. In
# most intervals it is the marginal value of the dispatch solve. In two cases it comes from
# another solve.
#
# - **Over-constrained dispatch.** If a constraint was violated, the marginal values contain
#   penalty prices, which are not market prices. AEMO relaxes the violated constraints and
#   solves again to obtain prices.
# - **Intervention.** If AEMO has directed a participant, prices come from a second solve
#   that removes the effect of the direction.
#
# The **regional reference price (RRP)**, used for settlement, is the same number as the ROP
# in most intervals. It differs when a limit on prices applies.
#
# - **Cap and floor.** The price is limited to the market price cap and the market floor
#   price.
# - **Administered pricing.** After a sustained run of high prices, a lower administered
#   cap applies.
#
# The interval ending 14:05 on 15 January 2025 shows both steps. Six constraints were
# violated. NEMDE's solver file (`NemSpdOutputs`) relaxes each by its violation plus 0.01 MW.
# The marginal value of the Queensland lower 6-second requirement falls from \$140,000 in the
# first solve to \$108,243.70 in the re-run, which is the published ROP. The RRP is \$17,500,
# the market price cap.
#
# AEMO describes these steps in its
# [Dispatch Procedure](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf).
#
# ### How the run implements it
#
# **ROP.** The prices are the marginal values of the dispatch run, from a linear programme with the
# integer decisions fixed. The dispatch run is solved again when it violates a network, FCAS or
# interconnector limit and a price reaches the market price cap or an energy price the market floor
# price (Dispatch Procedure, §5.1). Each violated limit is relaxed by its violation plus 0.01 MW. The
# re-run sets the prices only: targets, flows and violations stay those of the first solve. Pass
# `ocd_rerun = false` to `nem_dispatch_sequence` for the prices of the first solve.
#
# !!! note "Assumption in AustralianElectricityMarketsSimulations"
#     **AEMO:** relaxes the violated constraints until the interval is no longer
#     over-constrained. The procedure does not say by how much after the first re-run, or how an
#     equality constraint is relaxed. **AustralianElectricityMarketsSimulations:** relaxes by the
#     remaining violation plus 0.01 MW, up to five times, and an equality constraint on its violated
#     side only. When no re-run resolves the interval, its prices are those of the first solve and
#     a warning names it.
#
# **RRP.** `read_solved_prices` and `read_solved_fcas_prices` return it beside the ROP. The energy
# price is limited to the market price cap and the market floor price. In an administered price
# period it is limited to the administered price cap, \$600/MWh since 1 December 2022, and the
# negative of it. The price of a region that exports towards a capped region is then limited to the
# capped price divided by the average loss factor of the flow between them, so that it is no higher
# than what the flow earns. AEMO sets this out in its
# [Inter-Regional Price Scaling Guide](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/inter-regional-price-scaling-guide.pdf).
# FCAS prices are limited to the cap and are never negative.
#
# Pass `administered = read_administered_periods(db, date_range)` for a period with administered
# pricing. The function reads the flags of `DISPATCHPRICE`, because the prices of the preceding
# seven days that trigger a period are not part of a run.
#
# !!! note "Assumption in AustralianElectricityMarkets"
#     **AEMO:** scales prices away from a region at the market floor price as well as from a
#     capped one. **AustralianElectricityMarkets:** mirrors the rule for capped regions.
#     The rule for capped regions reproduces the prices published in June 2022; no published
#     interval was used to check the rule for the floor. The average loss factor is limited to
#     between 1/1.5 and 1.5, the extreme ratio of those published prices. Only regulated
#     interconnectors count.
#
# **Intervention.** In an interval with an intervention AEMO publishes two runs. The physical run has
# the targets, and the pricing run removes the effect of the direction. `nem_system` reads the inputs
# of the pricing run by default, so the solved prices correspond to the published ones. Pass
# `intervention = 1` to replicate the physical run.
#
# !!! note "Deviation in AustralianElectricityMarketsSimulations"
#     **AEMO:** sets prices from a published schedule while a market is suspended, and declares
#     administered price periods from the sum of the prices of seven days.
#     **AustralianElectricityMarketsSimulations:** does not apply suspension prices, and takes the
#     administered price periods from the published flags. An administered interval before the
#     first price that the cap changed on that day is not flagged.
#
# ## A worked example
#
# One region has a demand of 250 MW and two generators: G1 offers 200 MW at \$30/MWh and G2
# offers 200 MW at \$80/MWh. A network constraint limits G1's output: ``p_{G1}\le 180``.
#
# G1 is dispatched to 180 MW, its limit, and G2 supplies the remaining 70 MW. One more MW of
# demand must come from G2, so the regional price is \$80/MWh. G1 has 20 MW of offers below
# the price that are not dispatched: it is constrained off.
#
# The constraint's marginal value is the saving from relaxing it by 1 MW: one MW moves from
# G2 to G1, saving \$80 less \$30, or \$50 per MWh. Over a five-minute interval that is
# ``50/12`` = \$4.17.
#
# Now suppose G2 has only 60 MW available. Supply falls 10 MW short. The cheapest violation
# decides the outcome. If the network constraint has a factor of 30, below the energy
# balance's 150, NEMDE exceeds the network limit by 10 MW and serves all demand.

let #hide
    fig = Figure(size = (920, 420)) #hide
    ax1 = Axis( #hide
        fig[1, 1]; #hide
        xlabel = "Dispatched / offered capacity (MW)", #hide
        ylabel = "Offer price / RRP (\$/MWh)", #hide
        title = "Binding constraint, feasible (D = 250 MW)", #hide
        titlesize = 14, #hide
        xticks = [0, 90, 180, 250], #hide
    ) #hide
    poly!(ax1, Rect2f(0.0, 0.0, 180.0, 30.0); color = (:steelblue, 0.85), strokecolor = :steelblue, strokewidth = 1.5) #hide
    poly!(ax1, Rect2f(180.0, 0.0, 70.0, 80.0); color = (:darkorange, 0.8), strokecolor = :darkorange, strokewidth = 1.5) #hide
    poly!(ax1, Rect2f(250.0, 0.0, 20.0, 30.0); color = (:tomato, 0.22), strokecolor = :tomato, strokewidth = 1.5) #hide
    for y0 in (0.0, 10.0, 20.0) #hide
        lines!(ax1, [250.0, 270.0], [y0, min(30.0, y0 + 10.0)]; color = (:tomato, 0.7), linewidth = 1.2) #hide
    end #hide
    vlines!(ax1, [180.0]; color = (:tomato, 0.75), linestyle = :dash, linewidth = 1.5) #hide
    vlines!(ax1, [250.0]; color = (:white, 0.55), linestyle = :dash, linewidth = 1.5) #hide
    hlines!(ax1, [80.0]; color = :gold, linestyle = :dash, linewidth = 2) #hide
    lines!(ax1, [152.0, 152.0], [32.0, 78.0]; color = :mediumseagreen, linewidth = 2.5) #hide
    scatter!(ax1, [152.0, 152.0], [32.0, 78.0]; marker = [:dtriangle, :utriangle], markersize = 10, color = :mediumseagreen) #hide
    text!(ax1, 90.0, 15.0; text = "G1 dispatched\n180 MW @ \$30", align = (:center, :center), fontsize = 10, font = :bold, color = :white) #hide
    text!(ax1, 215.0, 40.0; text = "G2\n70 MW\n@ \$80", align = (:center, :center), fontsize = 10, font = :bold, color = :white) #hide
    text!(ax1, 144.0, 55.0; text = "Marginal value:\n\$80 - \$30 = \$50/MWh", align = (:right, :center), fontsize = 10, color = :mediumseagreen) #hide
    text!(ax1, 12.0, 83.0; text = "RRP = \$80/MWh", align = (:left, :bottom), fontsize = 10, color = :gold) #hide
    text!(ax1, 256.0, 35.0; text = "G1 constrained off\n(20 MW @ \$30)", align = (:left, :bottom), fontsize = 9.5, color = :tomato) #hide
    xlims!(ax1, 0.0, 355.0) #hide
    ylims!(ax1, 0.0, 102.0) #hide
    ax2 = Axis( #hide
        fig[1, 2]; #hide
        ylabel = "Dispatch / demand (MW)", #hide
        title = "G2 limited to 60 MW: 10 MW shortfall", #hide
        titlesize = 14, #hide
        xticks = (1:2, ["Chosen: violate limit\n(CVP = 30)", "Avoided: shed load\n(CVP = 150)"]), #hide
    ) #hide
    w = 0.5 #hide
    for x in (1.0, 2.0) #hide
        poly!(ax2, Rect2f(x - w / 2, 0.0, w, 180.0); color = (:steelblue, 0.85), strokecolor = :steelblue, strokewidth = 1.2) #hide
        poly!(ax2, Rect2f(x - w / 2, 180.0, w, 60.0); color = (:darkorange, 0.8), strokecolor = :darkorange, strokewidth = 1.2) #hide
        text!(ax2, x, 90.0; text = "G1: 180 MW", align = (:center, :center), fontsize = 10, font = :bold, color = :white) #hide
        text!(ax2, x, 210.0; text = "G2: 60 MW", align = (:center, :center), fontsize = 10, font = :bold, color = :white) #hide
    end #hide
    poly!(ax2, Rect2f(1.0 - w / 2, 240.0, w, 10.0); color = :tomato, strokecolor = :white, strokewidth = 1) #hide
    poly!(ax2, Rect2f(2.0 - w / 2, 240.0, w, 10.0); color = :mediumpurple, strokecolor = :white, strokewidth = 1) #hide
    hlines!(ax2, [250.0]; color = (:white, 0.65), linestyle = :dash, linewidth = 1.5) #hide
    text!(ax2, 1.0, 256.0; text = "+10 MW G1 over limit\n(demand fully served)", align = (:center, :bottom), fontsize = 9.5, color = :tomato) #hide
    text!(ax2, 2.0, 256.0; text = "10 MW unserved load\n(5x costlier, avoided)", align = (:center, :bottom), fontsize = 9.5, color = :mediumpurple) #hide
    xlims!(ax2, 0.4, 2.6) #hide
    ylims!(ax2, 0.0, 308.0) #hide
    Label( #hide
        fig[2, 1:2], #hide
        "With the violation active, marginal values reach penalty territory (30 x MPC). AEMO publishes prices from a re-run with the violated constraint relaxed."; #hide
        fontsize = 11.5, #hide
        color = :gold, #hide
        tellwidth = false, #hide
    ) #hide
    rowgap!(fig.layout, 10) #hide
    fig #hide
end #hide

# *Worked example with 250 MW demand, G1 (200 MW at \$30/MWh) capped at 180 MW and G2 (at
# \$80/MWh). Left: G1 has 20 MW constrained off below the \$80/MWh price and the constraint
# shadow price is \$50/MWh. Right: when G2 has only 60 MW available, violating the network
# constraint (CVP 30) is cheaper than leaving 10 MW of demand unserved (CVP 150).*
#
# ## References
#
# - AEMO, [Constraint Formulation Guidelines](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/constraint-formulation-guidelines.pdf), §§4-5: structure and sign conventions of generic constraints.
# - AEMO, [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf): all penalty items.
# - AEMO, [Dispatch Procedure](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf): over-constrained dispatch and pricing.
# - AEMO, [MMS Data Model Report](https://visualisations.aemo.com.au/aemo/nemweb/MMSDataModelReport/): column definitions.
#
# ## [Where the data lives](@id nemde-prices-data)
#
# The **Table** column is the MMSDM table and the cache directory; see
# [the cache layout](@ref nemde-data).
#
# | Symbol | Quantity | Table | Columns | Time key | Role |
# | --- | --- | --- | --- | --- | --- |
# | ``g`` | Constraints active in the interval, and the version in force | `DISPATCHCONSTRAINT` | `CONSTRAINTID`, `GENCONID_EFFECTIVEDATE`, `GENCONID_VERSIONNO` | Interval end | Input |
# | ``b_g`` | Right-hand side | `DISPATCHCONSTRAINT` | `RHS` | Interval end | Result, used as input |
# | | Sense of the constraint | `GENCONDATA` | `CONSTRAINTTYPE` | Effective date (`EFFECTIVEDATE`, `VERSIONNO`) | Input |
# | ``v_g`` | Penalty factor of the constraint | `GENCONDATA` | `GENERICCONSTRAINTWEIGHT` | Effective date | Input |
# | ``w_{g,u}``, ``w_{g,u,j}`` | Unit coefficients, for energy or an FCAS service | `SPDCONNECTIONPOINTCONSTRAINT` | `CONNECTIONPOINTID`, `BIDTYPE`, `FACTOR` | Effective date | Input |
# | | Regional coefficients | `SPDREGIONCONSTRAINT` | `REGIONID`, `BIDTYPE`, `FACTOR` | Effective date | Input |
# | ``w_{g,i}`` | Interconnector coefficients | `SPDINTERCONNECTORCONSTRAINT` | `INTERCONNECTORID`, `FACTOR` | Effective date | Input |
# | | Unit at each connection point | `DUDETAILSUMMARY` | `DUID`, `CONNECTIONPOINTID` | Effective date (`START_DATE`, `END_DATE`) | Input |
# | ``\mathrm{MPC}`` | Market price cap | `MARKET_PRICE_THRESHOLDS` (not cached) | `VOLL` | Effective date | Input |
# | ``\mu_g`` | Marginal value, left-hand side and violation | `DISPATCHCONSTRAINT` | `MARGINALVALUE`, `LHS`, `VIOLATIONDEGREE` | Interval end | Result |
# | ``P_r`` | Energy price from the optimisation | `DISPATCHPRICE` | `ROP` | Interval end | Result |
# | | Energy price after adjustments | `DISPATCHPRICE` | `RRP`, `APCFLAG` | Interval end | Result |
# | | FCAS prices | `DISPATCHPRICE` | `<SERVICE>ROP`, `<SERVICE>RRP` | Interval end | Result |
# | ``p_u`` | Energy target | `DISPATCHLOAD` | `TOTALCLEARED` | Interval end | Result |
#
# The three coefficient tables are matched to the constraint by the triple of identifier,
# effective date and version number published in `DISPATCHCONSTRAINT`. They are written only
# when a constraint changes, so the rows for a current interval can sit in an archive month
# years earlier.
#
# The dispatch tables hold one row per interval in normal operation, with `INTERVENTION = 0`.
# During an intervention they hold two: `INTERVENTION = 1` is the physical dispatch and
# `INTERVENTION = 0` is the pricing solve.
