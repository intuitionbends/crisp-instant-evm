// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

/// @notice One reading of a market, signed by the oracle. `clock` is the market's own rising counter (seconds of
///         the match clock for Dota and F1). `line` is 32 bytes whose layout belongs to the market's rule module:
///         module 1 reads one ABI-encoded `int64` from it.
struct Reading {
    bytes32 marketId;
    uint64 seq;
    int64 clock;
    bytes32 line;
}

/// @notice How a trade came out. `NotYet` means the evidence given does not decide it.
enum Outcome {
    NotYet,
    Won,
    Lost,
    Tied,
    Void
}

/// @notice A rule module: one market type. It holds no money and no storage. The vault calls it with `staticcall`
///         and a gas cap, after checking every reading's oracle signature and that every reading is of the trade's
///         market. The vault does all the arithmetic: a module only says whether an order may open a trade, and how
///         the trade came out.
interface IRuleModule {
    /// @notice May this order open a trade? `side` and `terms` are what the player signed. Returns what the vault
    ///         stores to decide the trade later, or a refusal code (0 = none).
    function open(bytes32 marketId, uint8 side, bytes calldata terms, Reading[] calldata entry)
        external
        view
        returns (bytes32 state, uint16 refusal);

    /// @notice How did it come out? `state` is what `open` returned. `NotYet`, or a refusal code, means this
    ///         evidence does not decide the trade. `Void` carries a non-zero reason saying why.
    function decide(bytes32 marketId, uint8 side, bytes32 state, Reading[] calldata evidence)
        external
        view
        returns (Outcome outcome, bytes32 voidReason, uint16 refusal);
}
