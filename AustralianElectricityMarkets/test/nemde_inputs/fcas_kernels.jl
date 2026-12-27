# Scalar MW kernels of the FCAS enablement, offer and ramping rules, and the FCAS state rules.

_fk_span() = FCASTrapezium(;
    enablement_min = 0.0, low_breakpoint = 10.0, high_breakpoint = 90.0, enablement_max = 100.0,
    max_avail = 100.0,
)

_fk_negative() = FCASTrapezium(;
    enablement_min = -100.0, low_breakpoint = -90.0, high_breakpoint = -60.0, enablement_max = -50.0,
    max_avail = 100.0,
)

_fk_floor(min) = FCASTrapezium(;
    enablement_min = min, low_breakpoint = min + 10.0, high_breakpoint = 90.0, enablement_max = 100.0,
    max_avail = 100.0,
)

@testset "FCAS pre-conditions in MW" begin
    span = _fk_span()
    # Inf is no energy availability limit, and passes for a non-storage unit.
    @test fcas_preconditions_ok(span, 1.0, Inf, Inf, -1, false, false, false)
    unavailable = FCASTrapezium(; enablement_min = 0.0, low_breakpoint = 10.0, high_breakpoint = 90.0, enablement_max = 100.0, max_avail = 0.0)
    @test !fcas_preconditions_ok(unavailable, 1.0, Inf, Inf, -1, false, false, false)
    # At least one priced band with positive quantity.
    @test !fcas_preconditions_ok(span, 0.0, Inf, Inf, -1, false, false, false)
    # Sign pre-condition: a non-storage unit needs EnablementMax >= 0.
    @test !fcas_preconditions_ok(_fk_negative(), 1.0, Inf, Inf, -1, false, false, false)
    # Energy pre-condition for a non-storage unit: MaxAvail at or above EnablementMin.
    @test !fcas_preconditions_ok(_fk_floor(20.0), 1.0, 10.0, Inf, -1, false, false, false)
    @test fcas_preconditions_ok(_fk_floor(20.0), 1.0, 30.0, Inf, -1, false, false, false)
    # A NaN energy availability is data, not an absent limit, and fails the pre-condition.
    @test !fcas_preconditions_ok(span, 1.0, NaN, Inf, -1, false, false, false)
    # AGC status 0 disables a regulation service only.
    @test !fcas_preconditions_ok(span, 1.0, Inf, Inf, 0, true, false, false)
    @test fcas_preconditions_ok(span, 1.0, Inf, Inf, 1, true, false, false)
    @test fcas_preconditions_ok(span, 1.0, Inf, Inf, 0, false, false, false)
    # A storage device's regulation sign pre-condition is on its generation side, EnablementMax >= 0,
    # and on its load side, EnablementMin <= 0. Its contingency FCAS carries no sign requirement.
    @test !fcas_preconditions_ok(_fk_negative(), 1.0, 0.0, 60.0, -1, true, false, true)
    @test fcas_preconditions_ok(_fk_negative(), 1.0, 0.0, 60.0, -1, true, true, true)
    @test fcas_preconditions_ok(_fk_negative(), 1.0, 0.0, 60.0, -1, false, false, true)
    @test !fcas_preconditions_ok(_fk_negative(), 1.0, 0.0, 40.0, -1, false, false, true)
    # Storage energy pre-conditions: the generation side needs gen >= EnablementMin and the load side
    # needs -load <= EnablementMax. Regulation checks only its own side, contingency checks both.
    @test !fcas_preconditions_ok(span, 1.0, -5.0, 200.0, -1, true, false, true)
    @test fcas_preconditions_ok(span, 1.0, -5.0, 200.0, -1, true, true, true)
    @test !fcas_preconditions_ok(span, 1.0, -5.0, 200.0, -1, false, true, true)
    @test fcas_preconditions_ok(span, 1.0, 50.0, 200.0, -1, false, false, true)
    # Inf on both storage sides is no limit and passes; a NaN on either side fails its own check.
    @test fcas_preconditions_ok(span, 1.0, Inf, Inf, -1, false, false, true)
    @test !fcas_preconditions_ok(span, 1.0, NaN, Inf, -1, false, false, true)
    @test !fcas_preconditions_ok(span, 1.0, Inf, NaN, -1, false, false, true)
    @test !fcas_preconditions_ok(span, 1.0, Inf, NaN, -1, true, true, true)
    # Generation-side regulation reads only the generation availability, so a NaN load availability passes.
    @test fcas_preconditions_ok(span, 1.0, Inf, NaN, -1, true, false, true)
end

@testset "FCAS state pre-conditions move with the starting output" begin
    span = _fk_span()
    @test fcas_state_stranded_ok(span, NEMUnitState(50.0, 4), false)
    @test !fcas_state_stranded_ok(span, NEMUnitState(150.0, 4), false)
    @test fcas_state_stranded_ok(span, NEMUnitState(-50.0, 4), false)
    @test !fcas_state_stranded_ok(span, NEMUnitState(-50.0, 4), true)
    # An unknown starting output fails the pre-condition rather than passing it.
    @test !fcas_state_stranded_ok(span, NEMUnitState(NaN, 4), false)
    @test !fcas_state_stranded_ok(span, NEMUnitState(NaN, 4), true)
    # A bidirectional unit's two regulation sides are gated together while both pass their
    # other pre-conditions.
    gen = FCASTrapezium(;
        enablement_min = 20.0, low_breakpoint = 30.0, high_breakpoint = 80.0, enablement_max = 100.0,
        max_avail = 100.0,
    )
    load = FCASTrapezium(;
        enablement_min = -100.0, low_breakpoint = -80.0, high_breakpoint = -30.0, enablement_max = -20.0,
        max_avail = 100.0,
    )
    @test fcas_both_sides_stranded_ok(gen, load, true, true, NEMUnitState(0.0, 4)) == (true, true)
    @test fcas_both_sides_stranded_ok(gen, load, true, true, NEMUnitState(110.0, 4)) == (false, false)
    @test fcas_both_sides_stranded_ok(gen, load, true, false, NEMUnitState(50.0, 4)) == (true, false)
    @test fcas_both_sides_stranded_ok(gen, load, true, true, NEMUnitState(NaN, 4)) == (false, false)
end

@testset "FCAS effective offer in MW" begin
    span = _fk_span()
    inactive = FCAS_INACTIVE_LIMIT_MW
    widths = (10.0, 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    @test fcas_effective_offer(span, widths, false, inactive) == (0.0, -inactive, inactive, 0.0, 0.0, ntuple(_ -> 0.0, 10)...)
    @test fcas_effective_offer(span, widths, true, inactive) == (
        100.0, 0.0, 100.0, get_upper_slope_coeff(span), get_lower_slope_coeff(span), widths...,
    )
end

@testset "FCAS ramping limits in MW" begin
    state = NEMUnitState(50.0, 0)
    inactive = FCAS_INACTIVE_LIMIT_MW
    # An inactive regulation market is the inactive limit on each form, and an unknown BDU ramp is inactive.
    @test fcas_ramping_limits(0.0, 0.0, true, true, false, inactive, state) == (inactive, inactive)
    @test fcas_ramping_limits(0.0, 0.0, false, false, false, inactive, state) == (-inactive, inactive)
    # The §6.1 upper form is InitialMW plus the AGC capability, the lower form minus it.
    @test fcas_ramping_limits(10.0, 0.0, true, true, false, inactive, state) == (60.0, inactive)
    @test fcas_ramping_limits(10.0, 0.0, true, false, false, inactive, state) == (40.0, inactive)
    # A unit not enabled for the market is inactive on its form.
    @test fcas_ramping_limits(10.0, 0.0, false, true, false, inactive, state) == (inactive, inactive)
    # A fast-start unit starting in mode 1 is exempt from joint ramping.
    @test fcas_ramping_limits(10.0, 0.0, true, true, true, inactive, NEMUnitState(50.0, 1)) == (inactive, inactive)
    @test fcas_ramping_limits(10.0, 0.0, true, true, true, inactive, NEMUnitState(50.0, 3)) == (60.0, inactive)
    # An unknown starting output deactivates the joint row.
    @test fcas_ramping_limits(10.0, 0.0, true, true, false, inactive, NEMUnitState(NaN, 4)) == (inactive, inactive)
    # The §6.4 BDU limit is the AGC capability of a device bidding both sides.
    @test fcas_ramping_limits(10.0, 0.2, true, true, false, inactive, state) == (60.0, 0.2)
end

# AEMO, FCAS Model in NEMDE v3.0, Appendix A.4: GEN01 at 455 MW with 10 MW of each regulation service and 50 MW of
# each 5 minute service enabled, joint ramping limits of 465 MW and 440 MW.
@testset "FCAS actual availability reproduces AEMO's worked example" begin
    service_offers = (
        # The example prints the slope (670 - 455) / 1.1 of RaiseReg from a rounded trapezium; it does not bind.
        (BidType.RAISEREG, (15.0, 300.0, 670.0, 1.1, 0.0), 10.0),
        (BidType.LOWERREG, (10.0, 300.0, 670.0, 0.0, 1.0), 10.0),
        (BidType.RAISE5MIN, (66.0, 290.0, 690.0, 1.0, 10.0 / 66.0), 50.0),
        (BidType.LOWER5MIN, (76.0, 290.0, 690.0, 0.0, 1.0), 50.0),
    )
    outcomes = [FCASOutcome(; service, offer, energy = 455.0, target) for (service, offer, target) in service_offers]
    available(service, energy = 455.0; joint_ramping = NaN) =
        fcas_actual_availability(service, outcomes, energy, BidType.RAISEREG; joint_ramping)
    @test available(BidType.RAISEREG; joint_ramping = 465.0) ≈ 10.0
    @test available(BidType.LOWERREG; joint_ramping = 440.0) ≈ 10.0
    @test available(BidType.RAISE5MIN) ≈ 66.0
    @test available(BidType.LOWER5MIN) ≈ 76.0
    # Without the ramping limit the regulation offer's MaxAvail binds, and a market without an offer has none.
    @test available(BidType.RAISEREG) ≈ 15.0
    @test available(BidType.RAISE6SEC) == 0.0
end

@testset "FCAS actual availability on a trapezium's slopes and in its joint capacity" begin
    reg = (30.0, 0.0, 100.0, 1.0, 1.0)
    contingency = (40.0, 0.0, 100.0, 1.0, 1.0)
    unit(energy, reg_mw, r5_mw) = [
        FCASOutcome(; service = BidType.RAISEREG, offer = reg, energy, target = reg_mw),
        FCASOutcome(; service = BidType.RAISE5MIN, offer = contingency, energy, target = r5_mw),
    ]
    # 90 MW of energy leaves 10 MW on the upper slope, less the 4 MW of regulation for the contingency service and the
    # 7 MW of contingency for regulation.
    outcomes = unit(90.0, 4.0, 7.0)
    @test fcas_actual_availability(BidType.RAISE5MIN, outcomes, 90.0, BidType.RAISEREG) ≈ 6.0
    @test fcas_actual_availability(BidType.RAISEREG, outcomes, 90.0, BidType.RAISEREG) ≈ 3.0
    # Beyond the enablement limit nothing is available.
    @test fcas_actual_availability(BidType.RAISEREG, unit(120.0, 0.0, 0.0), 120.0, BidType.RAISEREG) == 0.0
    # A scheduled load's upper slope is lower regulation: raise regulation is limited from below.
    @test fcas_actual_availability(BidType.RAISEREG, unit(12.0, 0.0, 2.0), 12.0, BidType.LOWERREG) ≈ 10.0
end

@testset "FCAS actual availability of a bidirectional unit's regulation sums its sides within shared limits" begin
    sides = [
        FCASOutcome(; service = BidType.RAISEREG, offer = (10.0, 0.0, 20.0, 1.0, 0.0), energy = 14.0, target = 6.0),
        FCASOutcome(; service = BidType.RAISEREG, offer = (10.0, -20.0, 0.0, 1.0, 0.0), energy = -8.0, target = 8.0),
    ]
    available(; kwargs...) = fcas_actual_availability(BidType.RAISEREG, sides, 6.0, BidType.RAISEREG; kwargs...)
    @test available() ≈ 6.0 + 8.0
    @test available(; bdu_ramping = 12.0) ≈ 12.0
    @test available(; bdu_ramping = 12.0, joint_ramping = 15.0) ≈ 9.0
    @test fcas_actual_availability(BidType.RAISEREG, sides, 6, BidType.RAISEREG; bdu_ramping = 12, joint_ramping = 15) ≈ 9.0
end
