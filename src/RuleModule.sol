// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

/// @notice One reading of a market, signed by the oracle. `clock` is the market's own rising counter (seconds of
///         the match clock for Dota and F1). `data` is 32 bytes whose layout belongs to the market's rule module:
///         module 1 reads one ABI-encoded `int64` lead from it.
struct Reading {
    bytes32 matchId;
    uint64 seq;
    int64 clock;
    bytes32 data;
}

/// @notice How a call came out. `NotYet` means the evidence given does not decide it.
enum Outcome {
    NotYet,
    Won,
    Lost,
    Level,
    Void
}

/// @notice A rule module: one bet shape. It holds no money and no storage. The vault calls it with `staticcall`
///         and a gas cap, after checking every reading's oracle signature and that every reading is of the call's
///         market. The vault does all the arithmetic: a module only says whether a call may open, and how it came
///         out.
interface IRuleModule {
    /// @notice May this call open? `pick` and `terms` are what the player signed. Returns what the vault stores to
    ///         decide the call later, or a refusal code (0 = none).
    function open(bytes32 matchId, uint8 pick, bytes calldata terms, Reading[] calldata entry)
        external
        view
        returns (bytes32 state, uint16 refusal);

    /// @notice How did it come out? `state` is what `open` returned. `NotYet`, or a refusal code, means this
    ///         evidence does not decide the call. `Void` carries a non-zero label saying why.
    function decide(bytes32 matchId, uint8 pick, bytes32 state, Reading[] calldata evidence)
        external
        view
        returns (Outcome outcome, bytes32 voidLabel, uint16 refusal);
}
