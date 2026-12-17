// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Reading} from "../src/RuleModule.sol";
import {UpDownModule} from "../src/modules/UpDownModule.sol";
import {MockUSDT} from "./utils/Mocks.sol";

/// @notice Checks the vault's EIP-712 digests against an independent implementation: the signatures below were
///         made by `cast wallet sign --data` (alloy's EIP-712) from the JSON in test/fixtures/, with Foundry's
///         public anvil test key 0. If the vault hashed a field or the domain differently, recovery would fail.
contract Eip712Test is Test {
    address constant ANVIL0 = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
    InstantVault vault;

    function setUp() public {
        vm.chainId(97);
        MockUSDT usdt = new MockUSDT();
        InstantVault.ModuleInit[] memory modules = new InstantVault.ModuleInit[](1);
        modules[0] = InstantVault.ModuleInit({impl: address(new UpDownModule(120, 10)), maxPriceX100: 1000});
        vault = new InstantVault(
            InstantVault.Config({
                token: address(usdt),
                admin: address(0xA11CE),
                operator: address(0x0BE8A7),
                oracle: ANVIL0,
                guardian: address(0x6A8D),
                allocator: address(0xA110C),
                feeRecipient: address(0xFEE),
                unit: 1e16,
                feeLimitBps: 500,
                feeRoundsUp: false,
                silenceSeconds: 6 hours,
                dayOffsetSeconds: 8 hours,
                keyChangeDelay: 24 hours,
                moduleGasLimit: 200_000,
                walletDelaySeconds: 10 minutes
            }),
            modules
        );
    }

    address constant VAULT = 0xF62849F9A0B5Bf2913b396098F7c7019b51A820a;
    bytes32 constant MARKET_ID = 0x5aa1b6b3d1c4a1d1c37e2b0f1a7e4b9c2d5e8f0a1b2c3d4e5f60718293a4b5c6;
    bytes32 constant EVENT_ID = bytes32(uint256(12_058));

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
        InstantVault.Permission memory p = InstantVault.Permission({
            wallet: ANVIL0,
            sessionKey: 0x70997970C51812dc3A010C7d01b50e0d17dc79C8,
            balanceCap: 200e18,
            perTradeMax: 25e18,
            dailyLossLimit: 50e18,
            validUntil: 1_798_000_000,
            nonce: 7
        });
        bytes memory sig =
            hex"32e339bf8c58c5b263b4becad3e92f16aac1aa28daf9676c16833625c241d26d3b41d1f82d458a03be3aae7cbbd5d9e32e5bcf0c8a53eccffd26a988408fd3601c";
        assertEq(_recover(vault.hashPermission(p), sig), ANVIL0);
        // And the vault itself accepts it as the wallet's own (ECDSA) signature.
        vm.warp(1_795_000_000);
        vm.prank(address(0x0BE8A7));
        vault.authorise(p, sig);
    }

    function test_orderMatchesCast() public view {
        InstantVault.Order memory o = InstantVault.Order({
            wallet: 0x1111111111111111111111111111111111111111,
            module: 1,
            eventId: EVENT_ID,
            marketId: MARKET_ID,
            side: 1,
            stake: 2.5e18,
            minPriceX100: 182,
            maxFeeBps: 100,
            terms: abi.encode(uint32(15), uint64(48_211), uint32(3), uint32(3)), // F1: 15 s, entry lag 3, 3 s late
            nonce: 90_210,
            deadline: 1_795_000_060
        });
        bytes memory sig =
            hex"2aa6994c99edaba5b8fc6b4cadd1cc669a7af74bb0434377cc6d5783452870974051613b86bb9467c829ed79adb8a4989aa2e6ad659fd7748abfdf9c83b2672b1b";
        assertEq(_recover(vault.hashOrder(o), sig), ANVIL0);
    }

    /// The oracle signs an `EventReading`: the event id and the module-facing `Reading` as a nested struct.
    function test_readingMatchesCast() public view {
        Reading memory r =
            Reading({marketId: MARKET_ID, seq: 48_212, clock: -17, line: bytes32(uint256(int256(int64(-12_345))))});
        bytes memory sig =
            hex"7b17ab0fcb00ff680945337c00c9cbfa3719bee90eefc2413867beffef7e8eea25376a241bcbc895dbd41ba80894c64cf1522a72f8cb3d4a7ca0df6cf0c86ccb1c";
        assertEq(_recover(vault.hashReading(EVENT_ID, r), sig), ANVIL0);
        // The same reading of another event is another digest.
        assertTrue(_recover(vault.hashReading(bytes32(uint256(12_059)), r), sig) != ANVIL0);
    }

    /// v1's domain is InstantVault version "1": a launch-vault ("3") signature can never verify here, and the
    /// verifying contract makes every deployment's domain its own anyway.
    function test_domainIsVersionOne() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("InstantVault"),
                keccak256("1"),
                uint256(97),
                address(vault)
            )
        );
        assertEq(vault.domainSeparator(), expected);
    }
}
