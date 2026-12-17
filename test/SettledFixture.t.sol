// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {console} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";

/// @notice Prints the settlement fixture the engine's parity test reads (crisp-instant `tests/golden/vault-settled.json`):
///         the vault's own `settled` on 400 inputs drawn from a fixed seed, edges included. Regenerate with
///         `forge test --match-test test_printSettledFixture -vv | grep SETTLED`.
contract SettledFixtureTest is Base {
    function test_printSettledFixture() public view {
        uint32[6] memory shares = [uint32(0), 1, 333_333, 500_000, 999_999, 1_000_000];
        for (uint256 k; k < 400; ++k) {
            uint256 r = uint256(keccak256(abi.encode("settled", k)));
            uint256 stake = k < 40 ? k + 1 : 1 + (r % 1_000_000_000);
            uint16 bps = uint16((r >> 64) % 501);
            uint16 price = uint16(101 + ((r >> 80) % (uint256(type(uint16).max) - 100)));
            uint32 refund = k % 5 == 0 ? shares[(r >> 100) % 6] : uint32((r >> 120) % 1_000_001);
            uint32 share = k % 7 == 0 ? shares[(r >> 140) % 6] : uint32((r >> 160) % 1_000_001);
            (uint256 back, uint256 feeKept, uint256 gain) = vault.settled(stake, bps, price, refund, share);
            console.log(
                string.concat(
                    "SETTLED ",
                    vm.toString(stake), " ", vm.toString(bps), " ", vm.toString(price), " ",
                    vm.toString(refund), " ", vm.toString(share), " ",
                    vm.toString(back), " ", vm.toString(feeKept), " ", vm.toString(gain)
                )
            );
        }
    }
}
