# The fixed set of AEMO BIDTYPE values
IS.@scoped_enum(
    BidType,
    ENERGY = 1,
    RAISE6SEC = 2,
    LOWER6SEC = 3,
    RAISE60SEC = 4,
    LOWER60SEC = 5,
    RAISE5MIN = 6,
    LOWER5MIN = 7,
    RAISEREG = 8,
    LOWERREG = 9,
    RAISE1SEC = 10,
    LOWER1SEC = 11,
)


@doc """
    BidType

AEMO's `BIDTYPE` values: `ENERGY`, and the ten FCAS
markets (`RAISE1SEC`, `LOWER1SEC`, `RAISE6SEC`, `LOWER6SEC`, `RAISE60SEC`, `LOWER60SEC`,
`RAISE5MIN`, `LOWER5MIN`, `RAISEREG`, `LOWERREG`). Construct from a string with
`BidType("RAISE6SEC")`; convert back with `string(x)`.
""" BidType


"The eight contingency FCAS markets: very fast (1 s), fast (6 s), slow (60 s) and delayed (5 min), raise and lower."
const FCAS_CONTINGENCY_MARKETS = (
    BidType.RAISE1SEC, BidType.LOWER1SEC, BidType.RAISE6SEC, BidType.LOWER6SEC, BidType.RAISE60SEC,
    BidType.LOWER60SEC, BidType.RAISE5MIN, BidType.LOWER5MIN,
)


"The two regulation FCAS markets, `RAISEREG` and `LOWERREG`."
const FCAS_REGULATION_MARKETS = (BidType.RAISEREG, BidType.LOWERREG)


"The ten FCAS markets: [`FCAS_CONTINGENCY_MARKETS`](@ref) then [`FCAS_REGULATION_MARKETS`](@ref)."
const FCAS_BID_TYPES = (FCAS_CONTINGENCY_MARKETS..., FCAS_REGULATION_MARKETS...)


"""
    NEM_MARKETS

Every `BidType` a unit can offer: `BidType.ENERGY` followed by the ten FCAS markets of
`FCAS_BID_TYPES`. The default `markets` of [`read_offers`](@ref) and [`set_market_bids!`](@ref).
"""
const NEM_MARKETS = (BidType.ENERGY, FCAS_BID_TYPES...)


IS.@scoped_enum(BidDirection, GEN = 1, LOAD = 2, BIDIRECTIONAL = 3)


@doc """
    BidDirection

AEMO's `DIRECTION` of a bid: `GEN` (generation), `LOAD` (consumption) or `BIDIRECTIONAL`, an FCAS
bid that a storage device offers on both sides. A `BIDIRECTIONAL` FCAS bid is modelled on the
generation side.
""" BidDirection
