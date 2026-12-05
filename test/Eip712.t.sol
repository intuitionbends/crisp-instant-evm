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
        address[] memory modules = new address[](1);
        modules[0] = address(new UpDownModule(120, 10));
        vault = new InstantVault(
            InstantVault.Config({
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
    bytes32 constant MARKET_ID = 0x5aa1b6b3d1c4a1d1c37e2b0f1a7e4b9c2d5e8f0a1b2c3d4e5f60718293a4b5c6;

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
            hex"05f9138ae8788b3fedccf2b2012af342ae87e2a98578b0926707551e741a0d7a22032c5a977953ec50035a5a50326362b3651ca4af561eb434b893b8908032a11c";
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
            hex"d19fa08e40db048f3c1cf808e92df01724204ac319da4de634e00163df4eb92f59c16e86f4b2c1b77eb7044649bc1c63b0d1ff3f2d2129fa8f2cc19eae1e0b9c1b";
        assertEq(_recover(vault.hashOrder(o), sig), ANVIL0);
    }

    function test_readingMatchesCast() public view {
        Reading memory r =
            Reading({marketId: MARKET_ID, seq: 48_212, clock: -17, line: bytes32(uint256(int256(int64(-12_345))))});
        bytes memory sig =
            hex"dd81b8e86f47fbcc30d5cf2a50218c160a72bc1f1a371be8b2f72a842a6ebbbd4da09b4b993729aa2dbc69cae490b3e0e04a551e13f4541c9b028acb77b9b3791c";
        assertEq(_recover(vault.hashReading(r), sig), ANVIL0);
    }
}
