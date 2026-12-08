// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {UpDownModule} from "../src/modules/UpDownModule.sol";
import {TestUSDT} from "./TestUSDT.sol";

interface IERC20Meta {
    function decimals() external view returns (uint8);
    function symbol() external view returns (string memory);
}

/// @notice Deploys InstantVault v1 (one pool per event) to BSC mainnet (on BSC USDT) or BSC testnet (on a test USDT
///         this script deploys, unless TEST_TOKEN names one already deployed).
///
/// Role addresses come from the environment; every other setting is written here so it is reviewed in the code:
///   VAULT_ADMIN, VAULT_OPERATOR, VAULT_ORACLE, VAULT_GUARDIAN, VAULT_ALLOCATOR, VAULT_FEE_RECIPIENT
/// Module 1: UPDOWN_MODULE names the UpDownModule already deployed for the launch vault, which v1 reuses (it holds no
/// reference to any vault). Its code must hash to UPDOWN_MODULE_CODEHASH below and its caps must match. Unset, a new
/// UpDownModule is deployed (a local or forked chain).
///
/// Dry run (no signer, nothing sent):
///   forge script script/DeployInstantVault.s.sol --rpc-url https://bsc-testnet-dataseed.bnbchain.org
/// Broadcast (asks for the keystore password):
///   forge script script/DeployInstantVault.s.sol --rpc-url https://bsc-testnet-dataseed.bnbchain.org \
///     --keystore <path> --broadcast --slow
contract DeployInstantVault is Script {
    uint256 internal constant BSC_MAINNET = 56;
    uint256 internal constant BSC_TESTNET = 97;
    address internal constant BSC_USDT = 0x55d398326f99059fF775485246999027B3197955;

    function config(address token) public view returns (InstantVault.Config memory c) {
        c = InstantVault.Config({
            token: token,
            admin: vm.envAddress("VAULT_ADMIN"),
            operator: vm.envAddress("VAULT_OPERATOR"),
            oracle: vm.envAddress("VAULT_ORACLE"),
            guardian: vm.envAddress("VAULT_GUARDIAN"),
            allocator: vm.envAddress("VAULT_ALLOCATOR"),
            feeRecipient: vm.envAddress("VAULT_FEE_RECIPIENT"),
            unit: 1e16, // one cent: stakes are whole cents; fee and payout round down to the cent
            feeLimitBps: 500, // fixed fee limit, 5%; the ceiling starts at 0 until the admin sets it
            feeRoundsUp: false, // fee rounds down to the cent
            silenceSeconds: 6 hours, // operator silence (or a trade this old) before exit opens
            dayOffsetSeconds: 8 hours, // daily loss limit day starts at midnight UTC+8
            maxPriceX100: 1000, // price ceiling, 10.00x: covers the engine's 8.50x (Dota) and 7.91x (F1) with room for settings changes; cannot be raised later
            keyChangeDelay: 24 hours, // wait before a new operator, oracle, guardian or allocator key, or a new module, takes effect
            moduleGasLimit: 200_000 // gas a rule module call may use
        });
    }

    /// Module 1's caps: the largest a signed order may say. Dota's lateness limit is 20 s (F1's 3 s) and both take
    /// an entry at most 3 readings after the quoted one, so nothing above that can be signed even by mistake.
    uint32 internal constant UPDOWN_MAX_LATE = 20;
    uint32 internal constant UPDOWN_MAX_ENTRY_LAG = 3;
    /// The code hash of the UpDownModule deployed for the launch vault on both BSC mainnet (0x7c13…5920) and testnet
    /// (0xDEE7…981c): source 84c7441, built at 10,000 optimizer runs, caps 20 and 3 (immutables, so part of the code).
    bytes32 internal constant UPDOWN_MODULE_CODEHASH =
        0xf1c80d2a347f22fc4f64e058d0e754e17fec9e59b540432f39828f41f639cba9;

    function run() external returns (InstantVault vault, address token, UpDownModule updown) {
        require(block.chainid == BSC_MAINNET || block.chainid == BSC_TESTNET, "not BSC mainnet (56) or testnet (97)");
        updown = UpDownModule(vm.envOr("UPDOWN_MODULE", address(0)));
        if (address(updown) != address(0)) {
            require(address(updown).codehash == UPDOWN_MODULE_CODEHASH, "UPDOWN_MODULE is not the launch UpDownModule");
        }

        vm.startBroadcast();
        if (block.chainid == BSC_MAINNET) {
            token = BSC_USDT;
        } else {
            token = vm.envOr("TEST_TOKEN", address(0));
            if (token == address(0)) token = address(new TestUSDT());
        }
        InstantVault.Config memory c = config(token);
        _checkBefore(c);
        if (address(updown) == address(0)) updown = new UpDownModule(UPDOWN_MAX_LATE, UPDOWN_MAX_ENTRY_LAG);
        address[] memory modules = new address[](1);
        modules[0] = address(updown);
        vault = new InstantVault(c, modules);
        vm.stopBroadcast();

        _checkAfter(vault, c);
        (address impl, bytes32 codehash, bool open) = vault.modules(1);
        require(impl == address(updown) && codehash == address(updown).codehash && open, "module 1");
        require(
            updown.maxLateCap() == UPDOWN_MAX_LATE && updown.maxEntryLagCap() == UPDOWN_MAX_ENTRY_LAG, "module 1 caps"
        );
        console.log("token          ", token);
        console.log("UpDownModule (1)", address(updown), address(updown).codehash == UPDOWN_MODULE_CODEHASH ? "(reused)" : "(new)");
        console.log("InstantVault deployed at", address(vault));
    }

    function _checkBefore(InstantVault.Config memory c) internal view {
        require(c.token.code.length != 0, "no token at the USDT address");
        require(IERC20Meta(c.token).decimals() == 18, "USDT is not 18 decimals");
        bytes32 sym = keccak256(bytes(IERC20Meta(c.token).symbol()));
        if (block.chainid == BSC_MAINNET) require(sym == keccak256("USDT"), "token symbol is not USDT");
        else require(sym == keccak256("tUSDT") || sym == keccak256("USDT"), "unexpected test token symbol");

        address[6] memory roles = [c.admin, c.operator, c.oracle, c.guardian, c.allocator, c.feeRecipient];
        for (uint256 i; i < roles.length; ++i) {
            require(roles[i] != address(0), "a role address is zero");
            require(roles[i] != c.token, "a role address is the token");
        }
        require(c.operator != c.oracle, "operator and oracle must differ");
        require(c.allocator != c.operator && c.allocator != c.oracle, "allocator must not be the operator or oracle key");
        require(c.admin != c.operator && c.admin != c.oracle, "admin must not be the operator or oracle key");

        console.log("chain          ", block.chainid);
        console.log("token          ", c.token, IERC20Meta(c.token).symbol());
        console.log("admin          ", c.admin, c.admin.code.length == 0 ? "(EOA)" : "(contract)");
        console.log("operator       ", c.operator);
        console.log("oracle         ", c.oracle);
        console.log("guardian       ", c.guardian);
        console.log("allocator      ", c.allocator);
        console.log("fee recipient  ", c.feeRecipient);
        if (c.admin.code.length == 0 && block.chainid == BSC_MAINNET) {
            console.log("NOTE: admin is a plain wallet, not a multisig. The plan wants a Safe for mainnet.");
        }
    }

    function _checkAfter(InstantVault v, InstantVault.Config memory c) internal view {
        require(address(v.token()) == c.token, "token");
        require(v.admin() == c.admin, "admin");
        require(v.operator() == c.operator, "operator");
        require(v.oracle() == c.oracle, "oracle");
        require(v.guardian() == c.guardian, "guardian");
        require(v.allocator() == c.allocator, "allocator");
        require(v.feeRecipient() == c.feeRecipient, "fee recipient");
        require(v.unit() == c.unit, "unit");
        require(v.feeLimitBps() == c.feeLimitBps, "fee limit");
        require(v.feeRoundsUp() == c.feeRoundsUp, "fee rounding");
        require(v.silenceSeconds() == c.silenceSeconds, "silence");
        require(v.dayOffsetSeconds() == c.dayOffsetSeconds, "day offset");
        require(v.maxPriceX100() == c.maxPriceX100, "max price");
        require(v.moduleGasLimit() == c.moduleGasLimit, "module gas limit");
        require(v.keyChangeDelay() == c.keyChangeDelay, "key change delay");
        (uint128 fees,, uint16 feeBps, bool paused) = v.state();
        require(fees == 0 && feeBps == 0 && !paused, "fresh state");
        require(v.treasury() == 0, "empty treasury");
    }
}
