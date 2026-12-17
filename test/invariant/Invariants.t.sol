// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {InstantVault} from "../../src/InstantVault.sol";
import {MockUSDT} from "../utils/Mocks.sol";
import {UpDownModule} from "../../src/modules/UpDownModule.sol";
import {ToyModule} from "../utils/ModuleMocks.sol";
import {Handler} from "./Handler.sol";

contract InvariantsTest is Test {
    InstantVault internal vault;
    MockUSDT internal usdt;
    Handler internal handler;
    bytes32[3] internal events = [bytes32(uint256(501)), bytes32(uint256(502)), bytes32(uint256(503))];

    function setUp() public {
        vm.warp(1_795_000_000);
        usdt = new MockUSDT();
        address admin = makeAddr("admin");
        address operator = makeAddr("operator");
        address guardian = makeAddr("guardian");
        address allocator = makeAddr("allocator");
        address feeRecipient = makeAddr("feeRecipient");
        (address oracle, uint256 oracleKey) = makeAddrAndKey("oracle");
        vault = new InstantVault(
            InstantVault.Config({
                token: address(usdt),
                admin: admin,
                operator: operator,
                oracle: oracle,
                guardian: guardian,
                allocator: allocator,
                feeRecipient: feeRecipient,
                unit: 1e16,
                feeLimitBps: 500,
                feeRoundsUp: false,
                silenceSeconds: 6 hours,
                dayOffsetSeconds: 8 hours,
                keyChangeDelay: 24 hours,
                moduleGasLimit: 200_000,
                walletDelaySeconds: 10 minutes
            }),
            _inits(_modules())
        );
        handler = new Handler(vault, usdt, [admin, operator, guardian, allocator, feeRecipient], oracleKey, events);

        usdt.mint(admin, 60_000e18);
        vm.startPrank(admin);
        usdt.approve(address(vault), type(uint256).max);
        vault.fundHouse(60_000e18);
        vault.setFeeBps(100);
        vm.stopPrank();
        // Two events open from the start; the third waits for the handler's allocator.
        vm.startPrank(allocator);
        vault.openPool(events[0], 25_000e18);
        vault.openPool(events[1], 20_000e18);
        vm.stopPrank();
        handler.syncStart();

        targetContract(address(handler));
    }

    /// Module 1, the line game, and module 2, a toy that answers whatever its evidence says.
    function _inits(address[] memory m) internal pure returns (InstantVault.ModuleInit[] memory inits) {
        inits = new InstantVault.ModuleInit[](m.length);
        for (uint256 i; i < m.length; ++i) {
            inits[i] = InstantVault.ModuleInit({impl: m[i], maxPriceX100: 500});
        }
    }

    function _modules() internal returns (address[] memory m) {
        m = new address[](2);
        m[0] = address(new UpDownModule(120, 10));
        m[1] = address(new ToyModule());
    }

    function _sums() internal view returns (uint256 balances, uint256 open, uint256 liab) {
        for (uint256 i; i < handler.actorCount(); ++i) {
            address a = handler.actors(i);
            (uint96 f, uint48 s, uint48 l,,,,,) = vault.players(a);
            balances += f;
            open += uint256(s) * vault.unit();
            liab += uint256(l) * vault.unit();
        }
    }

    /// Every pool's books, in wei.
    function _pools() internal view returns (uint256 free, uint256 locked, uint256 fees) {
        for (uint256 e; e < events.length; ++e) {
            (uint64 f, uint64 l, uint64 fe,,) = vault.pools(events[e]);
            free += uint256(f) * vault.unit();
            locked += uint256(l) * vault.unit();
            fees += uint256(fe) * vault.unit();
        }
    }

    /// The books always equal the token balance: treasury + every pool (free, locked, fees) + every player's balance
    /// and open stakes + the fee balance. Exactly, apart from tokens sent to it directly, which belong to nobody.
    function invariant_booksEqualTokenBalance() public view {
        (uint256 balances, uint256 open,) = _sums();
        (uint256 free, uint256 locked, uint256 poolFees) = _pools();
        (uint128 fees,,,) = vault.state();
        uint256 owed = vault.treasury() + free + locked + poolFees + balances + open + fees;
        uint256 bal = usdt.balanceOf(address(vault));
        assertGe(bal, owed, "vault short");
        assertEq(bal, owed + handler.ghostDonated(), "unexplained balance");
    }

    /// A balance only ever leaves to its owner: every token the vault has sent went to a player through their own
    /// withdraw or exit, to the admin's chosen address from the treasury, or to the fee recipient from fees. Pool
    /// money never leaves except as payouts (into balances) or back to the treasury.
    function invariant_balancesOnlyToOwners() public view {
        uint256 accounted;
        for (uint256 i; i < handler.actorCount(); ++i) {
            address a = handler.actors(i);
            assertEq(usdt.sent(address(vault), a), handler.ghostOut(a), "player paid other than by withdraw/exit");
            accounted += handler.ghostOut(a);
        }
        assertEq(usdt.sent(address(vault), handler.houseSink()), handler.ghostHouseOut());
        assertEq(usdt.sent(address(vault), handler.feeRecipient()), handler.ghostFeesOut());
        accounted += handler.ghostHouseOut() + handler.ghostFeesOut();
        assertEq(usdt.totalSent(address(vault)), accounted, "vault paid someone else");
        assertEq(handler.attacksSucceeded(), 0, "an attack succeeded");
    }

    /// Each balance, open stake, pool and the treasury equal the shadow ledger worked out from the engine's rules.
    function invariant_matchesShadowLedger() public view {
        for (uint256 i; i < handler.actorCount(); ++i) {
            address a = handler.actors(i);
            (uint96 f, uint48 s, uint48 l,,,,,) = vault.players(a);
            assertEq(f, handler.shadowBalance(a), "balance");
            assertEq(uint256(s) * vault.unit(), handler.shadowOpen(a), "open stake");
            assertEq(uint256(l) * vault.unit(), handler.shadowLiability(a), "liability");
        }
        (uint128 fees,,,) = vault.state();
        assertEq(fees, handler.shadowFees(), "fee balance");
        assertEq(vault.treasury(), handler.shadowTreasury(), "treasury");
        for (uint256 e; e < events.length; ++e) {
            (uint64 f, uint64 l, uint64 fe, uint32 n, bool o) = vault.pools(events[e]);
            Handler.ShadowPool memory p = handler.shadowPool(events[e]);
            assertEq(uint256(f) * vault.unit(), p.free, "pool free");
            assertEq(uint256(l) * vault.unit(), p.locked, "pool locked");
            assertEq(uint256(fe) * vault.unit(), p.fees, "pool fees");
            assertEq(n, p.openTrades, "pool open trades");
            assertEq(o, p.open, "pool open");
        }
    }

    /// Each pool's locked money is exactly the worst case of its own open trades, the ones exits handed back
    /// included until they are released, and it counts exactly those trades. Live trades' liability also matches
    /// what the players carry.
    function invariant_lockedMatchesEachEventsTrades() public view {
        for (uint256 e; e < events.length; ++e) {
            (, uint64 l,, uint32 n,) = vault.pools(events[e]);
            (uint256 liab, uint256 count) = handler.liabilityIn(events[e]);
            assertEq(uint256(l) * vault.unit(), liab, "locked = its trades' liability");
            assertEq(n, count, "open trades = its trades");
        }
        (,, uint256 playersLiab) = _sums();
        assertEq(playersLiab, handler.openLiabilityTotal(), "players carry the live trades' liability");
    }

    /// A pool that is not open holds nothing.
    function invariant_closedPoolsHoldNothing() public view {
        for (uint256 e; e < events.length; ++e) {
            (uint64 f, uint64 l, uint64 fe, uint32 n, bool o) = vault.pools(events[e]);
            if (!o) assertEq(uint256(f) + l + fe + n, 0, "a closed pool holds something");
        }
    }

    /// No wallet can ever be exposed past its daily loss limit: today's net loss plus every open stake.
    function invariant_dailyLossNeverExceeded() public view {
        uint256 today = vault.today();
        int256 limit = int256(handler.DAILY_LIMIT() / vault.unit());
        for (uint256 i; i < handler.actorCount(); ++i) {
            (, uint48 open,,,, uint32 day, int64 loss,) = vault.players(handler.actors(i));
            int256 lossToday = day == today ? int256(loss) : int256(0);
            assertLe(lossToday + int256(uint256(open)), limit);
        }
    }

    /// Checks the handler itself: driven straight at the limit, it must see rejections, or the daily loss
    /// invariant would pass without ever being tested.
    function test_handlerHitsTheDailyLimit() public {
        for (uint256 k; k < 4; ++k) {
            handler.open(0, 0, 99_999, 190, 0, 0, 0); // about 1,000 USDT each against a 1,500 limit, in event 0
        }
        assertEq(handler.trades("open"), 1);
        assertEq(handler.trades("openRejected"), 3);
    }

    /// The same for pools: an order on the event with no pool yet is refused, and an exit leaves locks that a
    /// release returns.
    function test_handlerHitsClosedPoolsAndStaleLocks() public {
        handler.open(0, 8, 100, 190, 0, 0, 0); // event (8 / 4 + 0) % 3 = 2: no pool yet
        assertEq(handler.trades("openPoolClosed"), 1);
        handler.open(0, 0, 100, 190, 0, 0, 0); // event 0
        assertEq(handler.openCount(), 1);
        handler.exit(0);
        assertEq(handler.staleCount(), 1);
        (, uint64 l,, uint32 n,) = vault.pools(events[0]);
        assertGt(l, 0);
        assertEq(n, 1);
        handler.allocClose(0);
        assertEq(handler.trades("poolCloseRefused"), 1);
        handler.releaseStale(0, address(0xBEEF));
        (, l,, n,) = vault.pools(events[0]);
        assertEq(l, 0);
        assertEq(n, 0);
        handler.allocClose(0);
        assertEq(handler.trades("poolClose"), 1);
        assertEq(handler.attacksSucceeded(), 0);
    }

    function afterInvariant() external view {
        string[37] memory names = [
            "deposit",
            "open",
            "openToy",
            "openRejected",
            "openPoolClosed",
            "openPoolShort",
            "settle",
            "settleVoid",
            "settlePartial",
            "void",
            "withdraw",
            "withdrawByWallet",
            "requestWithdrawal",
            "exit",
            "releaseStale",
            "settleStale",
            "fundHouse",
            "withdrawHouse",
            "withdrawFees",
            "setFeeBps",
            "pause",
            "warp",
            "donate",
            "poolOpen",
            "poolFund",
            "poolSweep",
            "poolClose",
            "poolCloseRefused",
            "attackWithdraw",
            "attackEarlyWithdraw",
            "attackWithdrawHouse",
            "attackAllocator",
            "attackCrossEvent",
            "attackForgedSettle",
            "replayOpen",
            "replaySettle",
            "griefBatch"
        ];
        for (uint256 i; i < names.length; ++i) {
            console.log(names[i], handler.trades(names[i]));
        }
    }
}
