// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, Outcome, IRuleModule} from "../../src/RuleModule.sol";

/// @notice A second bet shape for tests: any side from 0 to 3, one entry reading, decided by one evidence reading
///         whose `line` names the outcome (low two bits: 0 won, 1 lost, 2 tied, 3 void). It answers whatever the
///         reading says, so the invariant handler can drive every outcome through a module that is not module 1.
contract ToyModule is IRuleModule {
    bytes32 public constant STATE = bytes32(uint256(7));
    bytes32 public constant TOY_VOID = "toy_void";

    function open(bytes32, uint8 side, bytes calldata, Reading[] calldata entry)
        external
        pure
        returns (bytes32, uint16)
    {
        if (side > 3) return (0, 1);
        if (entry.length != 1) return (0, 2);
        return (STATE, 0);
    }

    function decide(bytes32, uint8, bytes32 state, Reading[] calldata evidence)
        external
        pure
        returns (Outcome, bytes32, uint16)
    {
        if (state != STATE || evidence.length != 1) return (Outcome.NotYet, 0, 3);
        uint256 o = uint256(evidence[0].line) & 3;
        if (o == 0) return (Outcome.Won, 0, 0);
        if (o == 1) return (Outcome.Lost, 0, 0);
        if (o == 2) return (Outcome.Tied, 0, 0);
        return (Outcome.Void, TOY_VOID, 0);
    }
}

/// @notice Says yes to every open and "won" to every decision.
contract AlwaysWinModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, Reading[] calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, uint8, bytes32, Reading[] calldata) external pure returns (Outcome, bytes32, uint16) {
        return (Outcome.Won, 0, 0);
    }
}

/// @notice Reverts on every question.
contract RevertingModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, Reading[] calldata) external pure returns (bytes32, uint16) {
        revert("no");
    }

    function decide(bytes32, uint8, bytes32, Reading[] calldata) external pure returns (Outcome, bytes32, uint16) {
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
        assembly {
            switch m
            // One word only, where two or three are expected.
            case 0 {
                mstore(0, 1)
                return(0, 32)
            }
            // A refusal code wider than 16 bits (open's second word, decide's third).
            case 1 {
                mstore(0, 1)
                mstore(32, 0x10000)
                mstore(64, 0x10000)
                return(0, 96)
            }
            // decide: Void with no reason.
            case 2 {
                mstore(0, 4)
                mstore(32, 0)
                mstore(64, 0)
                return(0, 96)
            }
            // decide: an outcome past Void.
            default {
                mstore(0, 9)
                mstore(32, 0)
                mstore(64, 0)
                return(0, 96)
            }
        }
    }
}

/// @notice Tries to write state when asked. A `staticcall` makes that revert, so the vault sees a failure.
contract StateWritingModule {
    uint256 public writes;

    function open(bytes32, uint8, bytes calldata, Reading[] calldata) external returns (bytes32, uint16) {
        writes += 1;
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, uint8, bytes32, Reading[] calldata) external returns (Outcome, bytes32, uint16) {
        writes += 1;
        return (Outcome.Won, 0, 0);
    }
}

/// @notice Opens anything; reverts when asked to decide. Its trades can only be voided or exited.
contract DecideRevertsModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, Reading[] calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, uint8, bytes32, Reading[] calldata) external pure returns (Outcome, bytes32, uint16) {
        revert("cannot decide");
    }
}

/// @notice Opens anything; never decides (always `NotYet`, with a code).
contract NeverDecidesModule is IRuleModule {
    function open(bytes32, uint8, bytes calldata, Reading[] calldata) external pure returns (bytes32, uint16) {
        return (bytes32(uint256(1)), 0);
    }

    function decide(bytes32, uint8, bytes32, Reading[] calldata) external pure returns (Outcome, bytes32, uint16) {
        return (Outcome.NotYet, 0, 42);
    }
}
