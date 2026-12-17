// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

/// @notice One reading of a market, signed by the oracle. `clock` is the market's own rising counter (seconds of
///         the match clock for Dota and F1). `line` is 32 bytes whose layout belongs to the market's rule module:
///         module 1 reads one ABI-encoded `int64` from it. Richer data is a line the oracle derives and signs (a running
///         high and low, a score, a gap between two cars), or a commitment opened in the operator's `witness`.
struct Reading {
    bytes32 marketId;
    uint64 seq;
    int64 clock;
    bytes32 line;
}

/// @notice Module 1's and module 2's own words for an Up/Down result, kept for their parity with the engine. Not part
///         of the interface.
enum Outcome {
    NotYet,
    Won,
    Lost,
    Tied,
    Void
}

/// @notice A rule module: one market type. It holds no money and no storage. The vault calls it with `staticcall`
///         and a gas cap, after checking every reading's oracle signature and that every reading is of the trade's
///         event and market. The vault keeps the money and the price: a module never sees an amount, it says whether
///         an order may open a trade, and what part of it is refunded and what share of the rest is paid.
interface IRuleModule {
    /// @notice May this order open a trade? `side` and `terms` are what the player signed; `priceX100` is the price
    ///         the operator fills at (the payout multiple, x100); `witness` is extra data the operator hands over, as
    ///         the module's own terms say (empty unless they say so). Returns what the vault stores to decide the trade
    ///         later (it may be a commitment to more, opened in `decide`'s witness), or a refusal code (0 = none).
    function open(
        bytes32 marketId,
        uint8 side,
        bytes calldata terms,
        uint16 priceX100,
        Reading[] calldata entry,
        bytes calldata witness
    ) external view returns (bytes32 state, uint16 refusal);

    /// @notice How did it come out? `tradeId` is the order's digest and `sessionKey` the key that signed it, so a
    ///         module can check a message the player signed with that key, carried in `witness` (a close at a price,
    ///         for example). `state` is what `open` returned.
    ///
    ///         A decision is two shares, each in parts per million (0 to 1,000,000):
    ///         - `refundPpm`: the part of the stake refunded, with the same part of its fee;
    ///         - `sharePpm`: the part of the rest's maximum payout that is paid (the rest's fee is kept).
    ///         A win is (0, 1,000,000), a loss (0, 0), a tie or a void (1,000,000, 0), a half-loss (500,000, 0), a
    ///         half-win (500,000, 1,000,000). `reason` labels it, and must not be zero when anything is refunded.
    ///         A non-zero `refusal` means this evidence does not decide the trade. The vault does the arithmetic
    ///         (`InstantVault.settled`): whole units, rounded down at each step, the rounding staying in the pool.
    function decide(
        bytes32 tradeId,
        address sessionKey,
        bytes32 marketId,
        uint8 side,
        bytes32 state,
        uint16 priceX100,
        Reading[] calldata evidence,
        bytes calldata witness
    ) external view returns (uint32 refundPpm, uint32 sharePpm, bytes32 reason, uint16 refusal);
}
