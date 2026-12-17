// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Outcome} from "../src/RuleModule.sol";

/// @notice One pool per event: the allocator's moves between the treasury and the pools, and the isolation they buy.
///         Each event's trades draw on its own pool only, so an event can lose at most what its pool holds, and
///         nothing the allocator does moves a token or touches locked money.
abstract contract PoolBase is Base {
    bytes32 internal constant A = EVENT; // opened by Base.setUp with 100,000 USDT
    bytes32 internal constant B = OTHER_EVENT;
    bytes32 internal constant C = bytes32(uint256(1003));

    function setUp() public virtual override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 500 * USDT);
        _deposit(bob, bobSession, 500 * USDT);
    }

    function _tokens() internal view returns (uint256) {
        return usdt.balanceOf(address(vault));
    }

    /// Everything the vault owes, by its books.
    function _books() internal view returns (uint256) {
        return _treasury() + _poolFree(A) + _poolLocked(A) + _poolFees(A) + _poolFree(B) + _poolLocked(B)
            + _poolFees(B) + _poolFree(C) + _poolLocked(C) + _poolFees(C) + _balance(alice) + _openStake(alice)
            + _balance(bob) + _openStake(bob) + _feeBalance();
    }

    function _assertBooks() internal view {
        assertEq(_tokens(), _books(), "the books equal the token balance");
    }

    function _settleBoth(Opened memory a, Opened memory b, int64 lineA, int64 lineB) internal {
        _settleOne(a, lineA);
        _settleOne(b, lineB);
    }
}

contract PoolLifecycleTest is PoolBase {
    function test_openFundSweepCloseMoveOnlyBooks() public {
        uint256 tokens = _tokens();
        uint256 t = _treasury();
        vm.startPrank(allocator);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolOpened(B, allocator, 300 * USDT);
        vault.openPool(B, 300 * USDT);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolFunded(B, allocator, 200 * USDT);
        vault.fundPool(B, 200 * USDT);
        assertEq(_poolFree(B), 500 * USDT);
        assertEq(_treasury(), t - 500 * USDT);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolSwept(B, allocator, 150 * USDT, 0);
        vault.sweepPool(B, 150 * USDT);
        assertEq(_poolFree(B), 350 * USDT);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolClosed(B, allocator, 350 * USDT, 0);
        vault.closePool(B);
        vm.stopPrank();
        assertEq(_treasury(), t);
        assertFalse(_poolOpen(B));
        assertEq(_poolWord(B), keccak256(abi.encode(uint64(0), uint64(0), uint64(0), uint32(0), false)));
        assertEq(_tokens(), tokens, "pool moves never move a token");
        _assertBooks();
    }

    function test_openEmptyThenFund() public {
        _openPool(B, 0);
        assertTrue(_poolOpen(B));
        assertEq(_poolFree(B), 0);
        vm.prank(allocator);
        vault.fundPool(B, 1 * USDT);
        assertEq(_poolFree(B), 1 * USDT);
    }

    function test_sweepAllAndSweepNone() public {
        _openPool(B, 40 * USDT);
        vm.startPrank(allocator);
        vault.sweepPool(B, 0);
        assertEq(_poolFree(B), 40 * USDT, "a sweep of none moves no free money");
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolSwept(B, allocator, 40 * USDT, 0);
        vault.sweepPool(B, type(uint256).max);
        vm.stopPrank();
        assertEq(_poolFree(B), 0);
        assertTrue(_poolOpen(B), "a sweep leaves the pool open");
    }

    function test_reopenAfterCloseStartsFresh() public {
        Opened memory c = _openOneIn(A, alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        _settleOne(c, -1); // a loss and a fee in A
        assertGt(_poolFees(A), 0);
        uint256 t = _treasury();
        uint256 aFree = _poolFree(A);
        uint256 aFees = _poolFees(A);
        vm.startPrank(allocator);
        vault.closePool(A);
        assertEq(_treasury(), t + aFree);
        assertEq(_feeBalance(), aFees, "fees went to the fee balance");
        vault.openPool(A, 5 * USDT);
        vm.stopPrank();
        assertEq(_poolFree(A), 5 * USDT);
        assertEq(_poolFees(A), 0);
        assertEq(_poolTrades(A), 0);
        // A trade filled before the close is final: its id cannot fill again in the reopened pool.
        Opened memory d = _openOneIn(A, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        assertEq(_poolLocked(A), 90 * CENT);
        assertTrue(vault.trades(d.id) != bytes32(0));
    }

    function test_poolMovesWorkWhilePaused() public {
        vm.prank(guardian);
        vault.pause();
        vm.startPrank(allocator);
        vault.openPool(B, 10 * USDT);
        vault.fundPool(B, 10 * USDT);
        vault.sweepPool(B, 5 * USDT);
        vault.closePool(B);
        vm.stopPrank();
    }

    function test_revert_badEventIdOrAlreadyOpen() public {
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.BadEventId.selector);
        vault.openPool(bytes32(0), 1 * USDT);
        vm.expectRevert(InstantVault.PoolAlreadyOpen.selector);
        vault.openPool(A, 0); // would wipe A's books
        vm.stopPrank();
    }

    function test_revert_movesOnAPoolThatIsNotOpen() public {
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.PoolNotOpen.selector);
        vault.fundPool(B, 1 * USDT);
        vm.expectRevert(InstantVault.PoolNotOpen.selector);
        vault.sweepPool(B, 0);
        vm.expectRevert(InstantVault.PoolNotOpen.selector);
        vault.closePool(B);
        vm.stopPrank();
    }

    function test_revert_wholeUnitsOnly() public {
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.NotWholeUnits.selector);
        vault.openPool(B, CENT + 1);
        vault.openPool(B, CENT);
        vm.expectRevert(InstantVault.NotWholeUnits.selector);
        vault.fundPool(B, 1);
        vm.expectRevert(InstantVault.NotWholeUnits.selector);
        vault.sweepPool(B, CENT - 1);
        vm.stopPrank();
    }

    function test_revert_moreThanTheTreasuryOrThePool() public {
        uint256 t = _treasury();
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.InsufficientHouse.selector);
        vault.openPool(B, t + CENT);
        vault.openPool(B, t);
        assertEq(_treasury(), 0);
        vm.expectRevert(InstantVault.InsufficientHouse.selector);
        vault.fundPool(A, CENT);
        vm.expectRevert(InstantVault.InsufficientPool.selector);
        vault.sweepPool(B, t + CENT);
        vm.stopPrank();
    }

    /// Only the allocator moves money between the treasury and pools: not the admin, operator, oracle, guardian or
    /// anyone else.
    function test_revert_onlyTheAllocator() public {
        address[5] memory who = [admin, operator, oracle, guardian, makeAddr("anyone")];
        for (uint256 k; k < who.length; ++k) {
            vm.startPrank(who[k]);
            vm.expectRevert(InstantVault.NotAllocator.selector);
            vault.openPool(B, 0);
            vm.expectRevert(InstantVault.NotAllocator.selector);
            vault.fundPool(A, 0);
            vm.expectRevert(InstantVault.NotAllocator.selector);
            vault.sweepPool(A, 0);
            vm.expectRevert(InstantVault.NotAllocator.selector);
            vault.closePool(A);
            vm.stopPrank();
        }
    }
}

contract PoolIsolationTest is PoolBase {
    function setUp() public override {
        super.setUp();
        _openPool(B, 1_000 * USDT);
    }

    /// A trade locks its liability in its own event's pool and nowhere else.
    function test_aTradeDrawsOnlyOnItsOwnPool() public {
        bytes32 bBefore = _poolWord(B);
        uint256 t = _treasury();
        _openOneIn(A, alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        assertEq(_poolLocked(A), 891 * CENT);
        assertEq(_poolTrades(A), 1);
        assertEq(_poolWord(B), bBefore, "B untouched");
        assertEq(_treasury(), t, "the treasury backs no trade");
        _assertBooks();
    }

    /// An order of an event whose pool cannot cover it is refused, however rich another pool or the treasury is.
    function test_aShortPoolRefusesWhileOthersAreRich() public {
        vm.prank(allocator);
        vault.sweepPool(B, 1_000 * USDT - 50 * CENT); // B keeps 50 cents
        assertGt(_poolFree(A), 99_000 * USDT);
        assertGt(_treasury(), 99_000 * USDT);
        _openExpectRejected(
            _one(_fill(_orderFor(B, alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0)), // locks 90 > 50
            _one(_readingFor(B, MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.HouseShort
        );
        // The same order on A opens.
        _openOneIn(A, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
    }

    /// Wins are paid, losses kept and fees accrued in each trade's own pool.
    function test_winsLossesAndFeesStayInTheirPool() public {
        uint256 aFree = _poolFree(A);
        uint256 bFree = _poolFree(B);
        Opened memory a = _openOneIn(A, alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        Opened memory b = _openOneIn(B, bob, bobSessionKey, 0, 10 * USDT, 190, 100, 0);
        _settleBoth(a, b, 1, -1); // A's trade wins, B's loses
        assertEq(_poolFree(A), aFree - 891 * CENT, "A paid its winner");
        assertEq(_poolFees(A), 10 * CENT);
        assertEq(_poolFree(B), bFree + 990 * CENT, "B kept its loser's net stake");
        assertEq(_poolFees(B), 10 * CENT);
        assertEq(_poolLocked(A) + _poolLocked(B), 0);
        _assertBooks();
    }

    /// One batch fills trades of two events, each on its own event's reading; one batch settles them.
    function test_oneBatchAcrossTwoEvents() public {
        InstantVault.Fill[] memory fills = new InstantVault.Fill[](2);
        fills[0] = _fill(_orderFor(A, alice, 0, 2 * USDT, 30), aliceSessionKey, 190, 0, 0);
        fills[1] = _fill(_orderFor(B, bob, 1, 3 * USDT, 30), bobSessionKey, 210, 0, 1);
        InstantVault.SignedReading[] memory rs =
            _two(_readingFor(A, MARKET, seq, 600, 100), _readingFor(B, MARKET, seq, 600, 100));
        vm.prank(operator);
        vault.openTrades(fills, rs);
        assertEq(_poolLocked(A), 180 * CENT);
        assertEq(_poolLocked(B), 330 * CENT);
        Opened memory a = _opened(vault.hashOrder(fills[0].order), _record(fills[0], rs[0].reading, 0));
        Opened memory b = _opened(vault.hashOrder(fills[1].order), _record(fills[1], rs[1].reading, 0));
        seq += 1;

        InstantVault.SignedReading[] memory ev = new InstantVault.SignedReading[](4);
        ev[0] = _readingFor(A, MARKET, seq, 629, 100);
        ev[1] = _readingFor(A, MARKET, seq + 1, 630, 90);
        ev[2] = _readingFor(B, MARKET, seq, 629, 100);
        ev[3] = _readingFor(B, MARKET, seq + 1, 630, 90);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](2);
        items[0] = InstantVault.SettleItem({id: a.id, trade: a.rec, evidence: _idx(0, 1), witness: ""});
        items[1] = InstantVault.SettleItem({id: b.id, trade: b.rec, evidence: _idx(2, 3), witness: ""});
        vm.prank(operator);
        vault.settleTrades(items, ev);
        // Alice Up lost in A; Bob Down won in B (net 3 x 2.10 = 6.30).
        assertEq(_poolLocked(A) + _poolLocked(B), 0);
        assertEq(_balance(bob), 497 * USDT + 630 * CENT);
        _assertBooks();
    }

    /// Settling a trade of A on B's evidence (or the reverse) is a bad proof: the whole batch reverts.
    function test_revert_settleOnAnotherEventsEvidence() public {
        Opened memory a = _openOneIn(A, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SettleItem[] memory items = _settleItem(a);
        InstantVault.SignedReading[] memory rs =
            _two(_readingFor(B, MARKET, seq, 629, 0), _readingFor(B, MARKET, seq + 1, 630, 9));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.WrongMarket, 0));
        vault.settleTrades(items, rs);
    }

    /// The point of pools: an event that goes as badly as it can loses its pool and nothing else. Fill A until its
    /// pool refuses, then let every trade win.
    function test_anEventLosesAtMostItsOwnPool() public {
        vm.prank(allocator);
        vault.sweepPool(A, 100_000 * USDT - 20 * USDT); // A holds 20 USDT
        uint256 t = _treasury();
        bytes32 bBefore = _poolWord(B);
        uint256 opened;
        Opened[] memory trades = new Opened[](8);
        for (uint256 k; k < 8; ++k) {
            // 5 USDT at 4.00 locks 15 USDT: the first fits, the second does not.
            address w = k % 2 == 0 ? alice : bob;
            uint256 key = k % 2 == 0 ? aliceSessionKey : bobSessionKey;
            InstantVault.Fill memory f = _fill(_orderFor(A, w, 0, 5 * USDT, 30), key, 400, 0, 0);
            InstantVault.SignedReading memory r = _readingFor(A, MARKET, seq, 600, 0);
            vm.prank(operator);
            vault.openTrades(_one(f), _one(r));
            seq += 1;
            if (vault.trades(vault.hashOrder(f.order)) != bytes32(0)) {
                trades[opened++] = _opened(vault.hashOrder(f.order), _record(f, r.reading, 0));
            }
        }
        assertEq(opened, 1, "A's pool backs only what it can pay");
        _settleOne(trades[0], 1); // won
        assertEq(_poolFree(A), 5 * USDT, "A lost 15 of its 20");
        assertEq(_poolLocked(A), 0);
        assertEq(_treasury(), t, "the treasury lost nothing");
        assertEq(_poolWord(B), bBefore, "B lost nothing");
        _assertBooks();
    }

    function test_eventsCarryTheEventId() public {
        InstantVault.Fill memory f = _fill(_orderFor(B, alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _readingFor(B, MARKET, seq, 600, 0);
        vm.recordLogs();
        vm.prank(operator);
        vault.openTrades(_one(f), _one(r));
        seq += 1;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics[0] == InstantVault.TradeOpened.selector) {
                assertEq(logs[k].topics[3], B, "TradeOpened carries the event");
                seen = true;
            }
        }
        assertTrue(seen);
        Opened memory c = _opened(vault.hashOrder(f.order), _record(f, r.reading, 0));
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(c.id, alice, B, 0, 1_000_000, bytes32(0), 190 * CENT, 0);
        _settleOne(c, 5);
    }
}

contract PoolCloseTest is PoolBase {
    function setUp() public override {
        super.setUp();
        _openPool(B, 100 * USDT);
    }

    function test_revert_closeWithLockedMoney() public {
        Opened memory c = _openOneIn(B, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.prank(allocator);
        vm.expectRevert(InstantVault.PoolBusy.selector);
        vault.closePool(B);
        _settleOne(c, -1);
        vm.prank(allocator);
        vault.closePool(B);
    }

    /// A trade too small to lock anything (99 cents at 1.01 pays back 99) still keeps its pool open: its settle needs
    /// the pool.
    function test_revert_closeWithAZeroLiabilityTrade() public {
        Opened memory c = _openOneIn(B, alice, aliceSessionKey, 0, 99 * CENT, 101, 0, 0);
        assertEq(_poolLocked(B), 0);
        assertEq(_poolTrades(B), 1);
        vm.prank(allocator);
        vm.expectRevert(InstantVault.PoolBusy.selector);
        vault.closePool(B);
        _settleOne(c, -1); // lost: B keeps the 99 cents
        assertEq(_poolFree(B), 100 * USDT + 99 * CENT);
        vm.prank(allocator);
        vault.closePool(B);
    }

    /// A trade handed back by an exit keeps its pool from closing until its lock is released.
    function test_revert_closeWithAStaleTrade() public {
        Opened memory c = _openOneIn(B, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        vm.prank(allocator);
        vm.expectRevert(InstantVault.PoolBusy.selector);
        vault.closePool(B);
        vault.releaseStale(_ref(c));
        vm.prank(allocator);
        vault.closePool(B);
        assertEq(_poolWord(B), keccak256(abi.encode(uint64(0), uint64(0), uint64(0), uint32(0), false)));
    }

    /// Fees move to the fee balance only at a sweep or a close, so `withdrawFees` pays only those.
    function test_feesMoveAtSweepAndClose() public {
        Opened memory a = _openOneIn(A, alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        Opened memory b = _openOneIn(B, bob, bobSessionKey, 0, 20 * USDT, 190, 100, 0);
        _settleBoth(a, b, -1, -1);
        assertEq(_feeBalance(), 0);
        vm.prank(allocator);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolSwept(A, allocator, 0, 10 * CENT);
        vault.sweepPool(A, 0);
        assertEq(_feeBalance(), 10 * CENT);
        uint256 bFree = _poolFree(B);
        vm.prank(allocator);
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.PoolClosed(B, allocator, bFree, 20 * CENT);
        vault.closePool(B);
        assertEq(_feeBalance(), 30 * CENT);
        vault.withdrawFees();
        assertEq(usdt.balanceOf(feeRecipient), 30 * CENT);
        _assertBooks();
    }
}

contract StalePoolsTest is PoolBase {
    function setUp() public override {
        super.setUp();
        _openPool(B, 100 * USDT);
    }

    /// A player with trades in two events exits: each lock waits in its own pool, and each release returns it there.
    function test_staleLocksReturnToTheirOwnPools() public {
        Opened memory a = _openOneIn(A, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        Opened memory b = _openOneIn(B, alice, aliceSessionKey, 1, 2 * USDT, 190, 0, 0);
        uint256 aFree = _poolFree(A);
        uint256 bFree = _poolFree(B);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        assertEq(_poolLocked(A), 90 * CENT);
        assertEq(_poolLocked(B), 180 * CENT);
        _assertBooks();

        vault.releaseStale(_ref(a));
        assertEq(_poolFree(A), aFree + 90 * CENT);
        assertEq(_poolLocked(A), 0);
        assertEq(_poolLocked(B), 180 * CENT, "B untouched by A's release");

        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: b.id, trade: b.rec, reason: "cleanup"});
        vm.prank(operator);
        vault.voidTrades(v);
        assertEq(_poolFree(B), bFree + 180 * CENT);
        assertEq(_poolLocked(B), 0);
        assertEq(_poolTrades(A) + _poolTrades(B), 0);
        _assertBooks();
    }

    /// One `releaseStale` call may name trades of several events, and already-final ones are skipped.
    function test_releaseStaleAcrossEvents() public {
        Opened memory a = _openOneIn(A, alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        Opened memory b = _openOneIn(B, alice, aliceSessionKey, 1, 2 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        vault.releaseStale(_ref(a));
        InstantVault.TradeRef[] memory refs = new InstantVault.TradeRef[](2);
        refs[0] = InstantVault.TradeRef({id: a.id, trade: a.rec}); // already final
        refs[1] = InstantVault.TradeRef({id: b.id, trade: b.rec});
        vm.prank(guardian);
        vault.pause();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(a.id, 0, InstantVault.Refusal.AlreadyFinal);
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.StaleReleased(b.id, alice, B, 180 * CENT);
        vault.releaseStale(refs);
        assertEq(_poolLocked(A) + _poolLocked(B), 0);
    }
}

/// @notice What the allocator can and cannot do, fuzzed.
contract AllocatorLimitsTest is PoolBase {
    function setUp() public override {
        super.setUp();
        _openPool(B, 500 * USDT);
        _openOneIn(A, alice, aliceSessionKey, 0, 50 * USDT, 190, 100, 0); // A locks 44.55
        _openOneIn(B, bob, bobSessionKey, 1, 20 * USDT, 300, 100, 0); // B locks 39.60
    }

    /// Whatever the allocator does, no token leaves or enters the vault and no pool's locked money moves.
    function testFuzz_allocatorMovesNoTokenAndNoLockedMoney(uint256[8] memory seeds) public {
        uint256 tokens = _tokens();
        uint256 aLocked = _poolLocked(A);
        uint256 bLocked = _poolLocked(B);
        bytes32[3] memory ids = [A, B, C];
        for (uint256 k; k < seeds.length; ++k) {
            bytes32 e = ids[seeds[k] % 3];
            uint256 amount = (seeds[k] >> 8) % (2_000 * USDT);
            uint256 op = (seeds[k] >> 128) % 5;
            bytes memory call;
            if (op == 0) call = abi.encodeCall(vault.openPool, (e, amount));
            else if (op == 1) call = abi.encodeCall(vault.fundPool, (e, amount));
            else if (op == 2) call = abi.encodeCall(vault.sweepPool, (e, amount));
            else if (op == 3) call = abi.encodeCall(vault.sweepPool, (e, type(uint256).max));
            else call = abi.encodeCall(vault.closePool, (e));
            vm.prank(allocator);
            (bool ok,) = address(vault).call(call);
            ok; // refused or done, the same must hold
            assertEq(_tokens(), tokens, "a token moved");
            assertEq(_poolLocked(A), aLocked, "A's locked money moved");
            assertEq(_poolLocked(B), bLocked, "B's locked money moved");
            _assertBooks();
        }
    }

    function test_revert_cannotSweepLockedMoney() public {
        uint256 aFree = _poolFree(A);
        vm.prank(allocator);
        vm.expectRevert(InstantVault.InsufficientPool.selector);
        vault.sweepPool(A, aFree + CENT);
        vm.prank(allocator);
        vault.sweepPool(A, type(uint256).max);
        assertEq(_poolFree(A), 0);
        assertEq(_poolLocked(A), 4_455 * CENT, "the lock stays");
    }

    /// No path out of the vault: the allocator cannot withdraw the treasury, a player's balance or the fees to
    /// itself, nor act as the operator.
    function test_revert_noPathOut() public {
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.withdrawHouse(allocator, 1);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.withdraw(alice, 1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeRecipient(allocator);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.voidTrades(new InstantVault.VoidItem[](0));
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.proposeKey(InstantVault.Role.Operator, allocator);
        vm.stopPrank();
        assertEq(usdt.balanceOf(allocator), 0);
    }
}
