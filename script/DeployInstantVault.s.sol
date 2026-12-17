// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {UpDownModule} from "../src/modules/UpDownModule.sol";
import {TimedUpDownModule} from "../src/modules/TimedUpDownModule.sol";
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
/// Modules: a new UpDownModule (module 1) and a new TimedUpDownModule (module 2, Up/Down with a timed entry), both
/// deployed here and registered with the vault, each with its own price ceiling, so they are live from the start with
/// no module delay. The launch vault's UpDownModule cannot be reused: v1's module interface gives graded results and
/// witness bytes (VAULT-DESIGN-PROPOSAL.md). Which of the two a market uses is the engine's choice (D6, still open).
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
            keyChangeDelay: 24 hours, // wait before a new operator, oracle, guardian or allocator key, or a new module, takes effect
            moduleGasLimit: 200_000, // gas a rule module call may use
            walletDelaySeconds: 10 minutes // a wallet's own withdraw and revoke wait this long: well above the 120 s an order may wait to land
        });
    }

    /// Module 1's caps: the largest a signed order may say. Dota's lateness limit is 20 s (F1's 3 s) and both take
    /// an entry at most 3 readings after the quoted one, so nothing above that can be signed even by mistake.
    uint32 internal constant UPDOWN_MAX_LATE = 20;
    uint32 internal constant UPDOWN_MAX_ENTRY_LAG = 3;
    /// Each module's price ceiling (x100), fixed with the module: 10.00x covers the engine's 8.50x (Dota) and 7.91x
    /// (F1) with room for settings changes. A market needing more arrives as a new module with its own.
    uint16 internal constant UPDOWN_MAX_PRICE_X100 = 1000;
    uint16 internal constant TIMED_MAX_PRICE_X100 = 1000;
    /// Module 2's caps, the largest a signed order may say: lateness 20 s as module 1, and an entry wait of at most
    /// 30 s (crypto waits 5 to 6 s; a wallet that signs each order itself needs longer). Immutable once deployed.
    uint32 internal constant TIMED_MAX_LATE = 20;
    uint32 internal constant TIMED_MAX_ENTRY_WAIT = 30;

    function run() external returns (InstantVault vault, address token, UpDownModule updown, TimedUpDownModule timed) {
        require(block.chainid == BSC_MAINNET || block.chainid == BSC_TESTNET, "not BSC mainnet (56) or testnet (97)");
        vm.startBroadcast();
        if (block.chainid == BSC_MAINNET) {
            token = BSC_USDT;
        } else {
            token = vm.envOr("TEST_TOKEN", address(0));
            if (token == address(0)) token = address(new TestUSDT());
        }
        InstantVault.Config memory c = config(token);
        _checkBefore(c);
        updown = new UpDownModule(UPDOWN_MAX_LATE, UPDOWN_MAX_ENTRY_LAG);
        timed = new TimedUpDownModule(TIMED_MAX_LATE, TIMED_MAX_ENTRY_WAIT);
        InstantVault.ModuleInit[] memory modules = new InstantVault.ModuleInit[](2);
        modules[0] = InstantVault.ModuleInit({impl: address(updown), maxPriceX100: UPDOWN_MAX_PRICE_X100});
        modules[1] = InstantVault.ModuleInit({impl: address(timed), maxPriceX100: TIMED_MAX_PRICE_X100});
        vault = new InstantVault(c, modules);
        vm.stopBroadcast();

        _checkAfter(vault, c);
        (address impl, bool open, uint16 cap, bytes32 codehash) = vault.modules(1);
        require(impl == address(updown) && codehash == address(updown).codehash && open, "module 1");
        require(cap == UPDOWN_MAX_PRICE_X100, "module 1 price ceiling");
        require(
            updown.maxLateCap() == UPDOWN_MAX_LATE && updown.maxEntryLagCap() == UPDOWN_MAX_ENTRY_LAG, "module 1 caps"
        );
        (impl, open, cap, codehash) = vault.modules(2);
        require(impl == address(timed) && codehash == address(timed).codehash && open, "module 2");
        require(cap == TIMED_MAX_PRICE_X100, "module 2 price ceiling");
        require(timed.maxLateCap() == TIMED_MAX_LATE && timed.maxEntryWaitCap() == TIMED_MAX_ENTRY_WAIT, "module 2 caps");
        (impl,,,) = vault.modules(3);
        require(impl == address(0), "no module 3");
        console.log("token          ", token);
        console.log("UpDownModule (1)", address(updown));
        console.log("TimedUpDownModule (2)", address(timed));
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
        require(v.moduleGasLimit() == c.moduleGasLimit, "module gas limit");
        require(v.keyChangeDelay() == c.keyChangeDelay, "key change delay");
        require(v.walletDelaySeconds() == c.walletDelaySeconds, "wallet delay");
        (uint128 fees,, uint16 feeBps, bool paused) = v.state();
        require(fees == 0 && feeBps == 0 && !paused, "fresh state");
        require(v.treasury() == 0, "empty treasury");
    }
}
