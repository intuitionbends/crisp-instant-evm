// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {UpDownVault} from "../src/UpDownVault.sol";
import {Reading} from "../src/RuleModule.sol";
import {LineModule} from "../src/modules/LineModule.sol";
import {MockUSDT} from "./utils/Mocks.sol";

/// @notice Checks the vault's EIP-712 digests against an independent implementation: the signatures below were
///         made by `cast wallet sign --data` (alloy's EIP-712) from the JSON in test/fixtures/, with Foundry's
///         public anvil test key 0. If the vault hashed a field or the domain differently, recovery would fail.
contract Eip712Test is Test {
    address constant ANVIL0 = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
    UpDownVault vault;

    function setUp() public {
        vm.chainId(97);
        MockUSDT usdt = new MockUSDT();
        address[] memory modules = new address[](1);
        modules[0] = address(new LineModule(120, 10));
        vault = new UpDownVault(
            UpDownVault.Config({
                token: address(usdt),
                admin: address(0xA11CE),
                operator: address(0x0BE8A7),
                oracle: ANVIL0,
                guardian: address(0x6A8D),
                feeRecipient: address(0xFEE),
                unit: 1e16,
                feeLimitBps: 500,
                feeRoundsUp: false,
                silenceSeconds: 6 hours,
                dayOffsetSeconds: 8 hours,
                maxPriceX100: 1000,
                keyChangeDelay: 24 hours,
                moduleGasLimit: 200_000
            }),
            modules
        );
    }

    address constant VAULT = 0xF62849F9A0B5Bf2913b396098F7c7019b51A820a;
    bytes32 constant MATCH_ID = 0x5aa1b6b3d1c4a1d1c37e2b0f1a7e4b9c2d5e8f0a1b2c3d4e5f60718293a4b5c6;

    function _recover(bytes32 digest, bytes memory sig) internal pure returns (address) {
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        return ecrecover(digest, v, r, s);
    }

    function test_deployedWhereFixturesExpect() public view {
        assertEq(address(vault), VAULT, "fixtures' verifyingContract moved");
    }

    function test_permissionMatchesCast() public {
        UpDownVault.Permission memory p = UpDownVault.Permission({
            account: ANVIL0,
            deviceKey: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            floatCap: 200e18,
            perCallMax: 25e18,
            dailyLossLimit: 50e18,
            validUntil: 1_798_000_000,
            nonce: 7
        });
        bytes memory sig =
            hex"73483420acc557b86619eebf97cbe06238d072cf28f5666e4b274d2ba71736d65f617e1cbfd2e855efcfb084bb593a9f423e9804d3ef8bdece553ca5fe8052031c";
        assertEq(_recover(vault.hashPermission(p), sig), ANVIL0);
        // And the vault itself accepts it as the account's own (ECDSA) signature.
        vm.warp(1_795_000_000);
        vm.prank(address(0x0BE8A7));
        vault.authorise(p, sig);
    }

    function test_intentMatchesCast() public view {
        UpDownVault.CallIntent memory i = UpDownVault.CallIntent({
            account: 0x1111111111111111111111111111111111111111,
            module: 1,
            matchId: MATCH_ID,
            pick: 1,
            stake: 2.5e18,
            minPriceX100: 182,
            maxFeeBps: 100,
            terms: abi.encode(uint32(15), uint64(48_211), uint32(3), uint32(3)), // F1: 15 s, entry lag 3, 3 s late
            nonce: 90_210,
            deadline: 1_795_000_060
        });
        bytes memory sig =
            hex"a83e22c0bd47cde29f605f076e2767ce2be144884d7cd45c9f31a5019295da26677a78cff489d201e455dec8ccb13a683dc6be43a1c4aefe5a13a4238497a7541b";
        assertEq(_recover(vault.hashIntent(i), sig), ANVIL0);
    }

    function test_readingMatchesCast() public view {
        Reading memory r =
            Reading({matchId: MATCH_ID, seq: 48_212, clock: -17, data: bytes32(uint256(int256(int64(-12_345))))});
        bytes memory sig =
            hex"19797364f4069812bf55c6799ed3203f0dd70e5b7611d17df0d658983781553b33970daaf56f88058d0e7897cc0983e690ff492277dcdfa54562bc8f44be92101c";
        assertEq(_recover(vault.hashReading(r), sig), ANVIL0);
    }
}
