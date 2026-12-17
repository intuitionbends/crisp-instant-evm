// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, Outcome, IRuleModule} from "../../src/RuleModule.sol";

/// @notice A decision read back in Up/Down's own words, for the parity tests: nothing refunded and the whole share
///         paid is a win, nothing at all a loss, a whole refund for "tie" a tie, any other whole refund a void. A
///         refusal, or anything partial, is not yet.
function asOutcome(uint32 refund, uint32 share, bytes32 reason, uint16 refusal) pure returns (Outcome) {
    if (refusal != 0) return Outcome.NotYet;
    if (refund == 1_000_000) return reason == "tie" ? Outcome.Tied : Outcome.Void;
    if (refund == 0 && share == 1_000_000) return Outcome.Won;
    if (refund == 0 && share == 0) return Outcome.Lost;
    return Outcome.NotYet;
}

/// @notice A second bet shape for tests: any side from 0 to 3, one entry reading, decided by one evidence reading
///         whose `line` names the result. Its low three bits: 0 won, 1 lost, 2 tied, 3 void, 4 graded: refunded
///         `(line >> 8) % 1,000,001` and paid `(line >> 40) % 1,000,001` of the rest, both 32 bits wide, in parts per
///         million. It answers whatever the reading says, so the invariant handler can drive every decision, partial
///         refunds and shares included, through a module that is not module 1.
contract ToyModule is IRuleModule {
    bytes32 public constant STATE = bytes32(uint256(7));
    bytes32 public constant TOY_VOID = "toy_void";
    bytes32 public constant TIE = "tie";
    bytes32 public constant GRADED = "toy_graded";

    function open(bytes32, uint8 side, bytes calldata, uint16, Reading[] calldata entry, bytes calldata)
        external
        pure
        returns (bytes32, uint16)
    {
        if (side > 3) return (0, 1);
        if (entry.length != 1) return (0, 2);
        return (STATE, 0);
    }

    function decide(bytes32, address, bytes32, uint8, bytes32 state, uint16, Reading[] calldata evidence, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        if (state != STATE || evidence.length != 1) return (0, 0, 0, 3);
        uint256 word = uint256(evidence[0].line);
        uint256 o = word & 7;
        if (o == 0) return (0, 1_000_000, 0, 0);
        if (o == 1) return (0, 0, 0, 0);
        if (o == 2) return (1_000_000, 0, TIE, 0);
        if (o == 3) return (1_000_000, 0, TOY_VOID, 0);
        return (uint32(((word >> 8) & 0xffffffff) % 1_000_001), uint32(((word >> 40) & 0xffffffff) % 1_000_001), GRADED, 0);
    }

    /// @notice The line naming a result (0 to 4) and, for 4, its refund and paid shares.
    function line(uint256 kind, uint32 refundPpm, uint32 sharePpm) external pure returns (bytes32) {
        return bytes32((uint256(sharePpm) << 40) | (uint256(refundPpm) << 8) | (kind & 7));
    }
}

/// @notice Says yes to every open and pays every trade in full.
contract AlwaysWinModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, address, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        return (0, 1_000_000, 0, 0);
    }
}

/// @notice Reverts on every question.
contract RevertingModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata) external pure returns (bytes32, uint16) {
        revert("no");
    }

    function decide(bytes32, address, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        revert("no");
    }
}

/// @notice Burns all the gas it is given.
contract GasBurnModule {
    fallback() external {
        while (true) {}
    }
}

/// @notice Answers with too few bytes, or with values out of range.
contract MalformedModule {
    uint256 public mode; // never changes once deployed: set in the constructor

    constructor(uint256 mode_) {
        mode = mode_;
    }

    fallback() external {
        uint256 m = mode;
        // Mode 3 opens like any module and misbehaves only when deciding.
        if (m == 3 && msg.sig == IRuleModule.open.selector) {
            assembly {
                mstore(0, 1)
                mstore(32, 0)
                return(0, 64)
            }
        }
        assembly {
            switch m
            // One word only, where two or four are expected.
            case 0 {
                mstore(0, 1)
                return(0, 32)
            }
            // A refusal code wider than 16 bits (open's second word, decide's fourth).
            case 1 {
                mstore(0, 1)
                mstore(32, 0x10000)
                mstore(64, 0)
                mstore(96, 0x10000)
                return(0, 128)
            }
            // decide: a refund with no reason.
            case 2 {
                mstore(0, 500000)
                mstore(32, 0)
                mstore(64, 0)
                mstore(96, 0)
                return(0, 128)
            }
            // decide: a paid share above the whole.
            case 3 {
                mstore(0, 0)
                mstore(32, 1000001)
                mstore(64, 0)
                mstore(96, 0)
                return(0, 128)
            }
            // decide: a refund above the whole.
            default {
                mstore(0, 1000001)
                mstore(32, 0)
                mstore(64, "x")
                mstore(96, 0)
                return(0, 128)
            }
        }
    }
}

/// @notice Tries to write state when asked. A `staticcall` makes that revert, so the vault sees a failure.
contract StateWritingModule {
    uint256 public writes;

    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata) external returns (bytes32, uint16) {
        writes += 1;
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, address, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata)
        external
        returns (uint32, uint32, bytes32, uint16)
    {
        writes += 1;
        return (0, 1_000_000, 0, 0);
    }
}

/// @notice Opens anything; reverts when asked to decide. Its trades can only be voided or exited.
contract DecideRevertsModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, address, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        revert("cannot decide");
    }
}

/// @notice Opens anything; never decides (always `NotYet`, with a code).
contract NeverDecidesModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, address, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        return (0, 0, 0, 42);
    }
}

/// @notice A module that reads its witness, for tests of the cash-out door and the witness limit. At open the witness
///         must be empty or the word "ok". At decide, a witness of 85 bytes is a close the trade's own session key
///         signed: 20 bytes nobody checks and a 65-byte signature over `keccak256(abi.encode("close", tradeId,
///         sharePpm))`, with the share in the first 4 bytes. Anything else is decided as a win.
contract WitnessModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, uint16, Reading[] calldata, bytes calldata witness)
        external
        pure
        returns (bytes32, uint16)
    {
        if (witness.length != 0 && keccak256(witness) != keccak256("ok")) return (0, 1);
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32 tradeId, address sessionKey, bytes32, uint8, bytes32, uint16, Reading[] calldata, bytes calldata witness)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        if (witness.length != 85) return (0, 1_000_000, 0, 0);
        uint32 share = uint32(bytes4(witness[0:4]));
        bytes32 r = bytes32(witness[20:52]);
        bytes32 s = bytes32(witness[52:84]);
        uint8 v = uint8(witness[84]);
        bytes32 digest = keccak256(abi.encode("close", tradeId, share));
        if (ecrecover(digest, v, r, s) != sessionKey) return (0, 0, 0, 1);
        return (0, share, 0, 0);
    }
}
