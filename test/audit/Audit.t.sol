// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Vm} from "forge-std/Test.sol";
import {Base} from "../utils/Base.sol";
import {InstantVault} from "../../src/InstantVault.sol";
import {Reading, Outcome} from "../../src/RuleModule.sol";
import {MockUSDT} from "../utils/Mocks.sol";
import {
    ReturnBombAccount,
    GasBurnAccount,
    YesAccount,
    NoReturnToken,
    FeeOnTransferToken,
    HookToken,
    ReentrantPlayer
} from "../utils/AuditMocks.sol";

/// @notice What a stolen operator key can and cannot do. Each test is one attempt; the vault must refuse it or
///         limit it to what the plan accepts (opening only what a session key signed, paying balances only to owners).
contract OperatorCompromiseTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        _deposit(bob, bobSession, 100 * USDT);
    }

    function test_withdrawAlwaysPaysTheOwnerNotTheOperator() public {
        uint256 opBefore = usdt.balanceOf(operator);
        uint256 aliceBefore = usdt.balanceOf(alice);
        vm.prank(operator);
        vault.withdraw(alice, type(uint256).max);
        assertEq(usdt.balanceOf(operator), opBefore);
        assertEq(usdt.balanceOf(alice), aliceBefore + 100 * USDT);
    }

    function test_cannotDepositUsingAnotherWalletsPermission() public {
        vm.prank(operator);
        vm.expectRevert(InstantVault.PermissionExpired.selector);
        vault.deposit(alice, bobSession, 1);
    }

    function test_depositOnlyMovesTheWalletsOwnMoneyIntoItsOwnBalance() public {
        uint256 bobWallet = usdt.balanceOf(bob);
        _deposit(alice, aliceSession, 5 * USDT);
        assertEq(usdt.balanceOf(bob), bobWallet, "another wallet touched");
        assertEq(_balance(alice), 105 * USDT);
    }

    function test_cannotOpenATradeNobodySigned() public {
        // The operator signs the order itself.
        (, uint256 opKey) = makeAddrAndKey("operator");
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), opKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.NoPermission
        );
    }

    function test_cannotMoveAnOrderToAnotherWallet() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        o.order.wallet = bob; // Alice's session signed for Alice
        _openExpectRejected(_one(o), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.NoPermission);
    }

    function test_cannotChargeMoreThanTheUserSigned() public {
        vm.prank(admin);
        vault.setFeeBps(500);
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.maxFeeBps = 100;
        _openExpectRejected(
            _one(_fill(it, aliceSessionKey, 190, 101, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.FeeTooHigh
        );
    }

    function test_cannotPayLessThanTheUserSigned() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.minPriceX100 = 190;
        _openExpectRejected(
            _one(_fill(it, aliceSessionKey, 189, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.PriceBelowMin
        );
    }

    function test_cannotPickAnEntryReadingOutsideTheWindow() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        InstantVault.Fill memory o = _fill(it, aliceSessionKey, 190, 0, 0);
        // Backdated to before what the player saw.
        _openExpectRejected(
            _one(o),
            _one(_reading(MARKET, _quotedSeq(it) - 1, 600, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            updown.ENTRY_OUT_OF_RANGE()
        );
        // Later than the allowed lag (chosen after seeing the line move).
        _openExpectRejected(
            _one(o),
            _one(_reading(MARKET, _quotedSeq(it) + 4, 600, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            updown.ENTRY_OUT_OF_RANGE()
        );
        // Another market's reading.
        _openExpectRejected(
            _one(o), _one(_reading(OTHER_MARKET, _quotedSeq(it), 600, 0)), 0, InstantVault.Refusal.WrongMarket
        );
    }

    function test_cannotOpenTheSameOrderTwice() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        _openExpectRejected(_one(o), _one(r), 0, InstantVault.Refusal.Duplicate);
        assertEq(_openStake(alice), 1 * USDT);
    }

    function test_cannotSettleOnAnythingButTheFirstReadingAtOrAfter() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        // Skipping a reading to land on one that suits the house.
        _expectSettleRevert(
            items,
            _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 2, 640, -9)),
            InstantVault.Refusal.NotDecided,
            updown.NOT_CONSECUTIVE()
        );
        // Settling early.
        _expectSettleRevert(
            items,
            _two(_reading(MARKET, seq, 620, 0), _reading(MARKET, seq + 1, 625, -9)),
            InstantVault.Refusal.NotDecided,
            updown.NOT_FIRST_AT_OR_AFTER()
        );
        // A later pair, once the first at-or-after has passed.
        _expectSettleRevert(
            items,
            _two(_reading(MARKET, seq, 631, 0), _reading(MARKET, seq + 1, 632, -9)),
            InstantVault.Refusal.NotDecided,
            updown.NOT_FIRST_AT_OR_AFTER()
        );
        // Readings from before the trade opened.
        _expectSettleRevert(
            items,
            _two(_reading(MARKET, c.entrySeq - 2, 629, 0), _reading(MARKET, c.entrySeq - 1, 630, -9)),
            InstantVault.Refusal.NotDecided,
            updown.NOT_CONSECUTIVE()
        );
    }

    function test_cannotSettleWithReadingsTheOracleDidNotSign() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        (, uint256 opKey) = makeAddrAndKey("operator");
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 630, -9);
        q.signature = _sign(opKey, vault.hashReading(q.eventId, q.reading));
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), q);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 1));
        vault.settleTrades(items, rs);
    }

    function test_cannotSettleAForgedRecord() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        for (uint256 f; f < 9; ++f) {
            InstantVault.TradeRecord memory r = c.rec;
            if (f == 0) r.wallet = bob;
            if (f == 1) r.marketId = OTHER_MARKET;
            if (f == 2) r.side = 1;
            if (f == 3) r.stakeUnits = 1;
            if (f == 4) r.priceX100 = 101;
            if (f == 5) r.feeBps = 0;
            if (f == 6) r.state = bytes32(uint256(r.state) ^ 1); // another entry line
            if (f == 7) r.module = 2;
            if (f == 8) r.epoch = 1;
            InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
            items[0] = InstantVault.SettleItem({id: c.id, trade: r, evidence: _idx(0, 1), witness: ""});
            _expectSettleRevert(
                items,
                _two(
                    _reading(r.marketId, seq, int32(c.settleAt) - 1, 0),
                    _reading(r.marketId, seq + 1, int32(c.settleAt), -1)
                ),
                InstantVault.Refusal.UnknownTrade
            );
            c.rec.epoch = 0;
        }
    }

    function test_cannotVoidForMoreThanTheStake() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        InstantVault.TradeRecord memory r = c.rec;
        r.stakeUnits = 100_000;
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: c.id, trade: r, reason: "match_gone"});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.VoidRefused.selector, 0, InstantVault.Refusal.UnknownTrade));
        vault.voidTrades(items);
    }

    function test_cannotTouchTheHouseOrFees() public {
        vm.startPrank(operator);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.withdrawHouse(operator, 1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeRecipient(operator);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeBps(500);
        vm.stopPrank();
    }

    function test_cannotDepositPastTheSignedCapEvenAcrossTrades() public {
        _deposit(alice, aliceSession, 900 * USDT); // to the 1,000 cap
        vm.prank(operator);
        vm.expectRevert(InstantVault.OverBalanceCap.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function _expectSettleRevert(
        InstantVault.SettleItem[] memory items,
        InstantVault.SignedReading[] memory rs,
        InstantVault.Refusal why
    ) internal {
        _expectSettleRevert(items, rs, why, 0);
    }

    function _expectSettleRevert(
        InstantVault.SettleItem[] memory items,
        InstantVault.SignedReading[] memory rs,
        InstantVault.Refusal why,
        uint16 code
    ) internal {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, why, code));
        vault.settleTrades(items, rs);
    }
}

/// @notice What one player can do to another player, or to everyone.
contract UserAttackTest is Base {
    uint256 eveKey;
    address eve;
    uint256 eveSessionKey;
    address eveSession;

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        (eve, eveKey) = makeAddrAndKey("eve");
        (eveSession, eveSessionKey) = makeAddrAndKey("eveSession");
        usdt.mint(eve, 1_000 * USDT);
        vm.prank(eve);
        usdt.approve(address(vault), type(uint256).max);
        _authorise(_permission(eve, eveSession, 1), eveKey);
        _deposit(alice, aliceSession, 100 * USDT);
        _deposit(eve, eveSession, 100 * USDT);
    }

    function test_cannotOpenOnSomeoneElsesWallet() public {
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), eveSessionKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.NoPermission
        );
    }

    function test_cannotWithdrawSomeoneElsesBalance() public {
        vm.prank(eve);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.withdraw(alice, 1);
    }

    function test_cannotRevokeSomeoneElsesKey() public {
        vm.prank(eve);
        vault.revoke(aliceSession); // only clears eve's own (empty) entry
        (, uint32 until,,) = vault.permissions(alice, aliceSession);
        assertGt(until, 0);
    }

    function test_exitOnlyAffectsTheCaller() public {
        _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(eve);
        vault.exit();
        assertEq(_balance(alice), 90 * USDT);
        assertEq(_openStake(alice), 10 * USDT);
    }

    function test_cannotEscapeALosingTradeWhileTheOperatorIsActive() public {
        _openOne(eve, eveSessionKey, 0, 10 * USDT, 190, 0, 0);
        vm.prank(eve);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
        // Withdraw reaches only the free balance, never the stake in the trade.
        _walletWithdraw(eve, type(uint256).max);
        assertEq(_openStake(eve), 10 * USDT);
    }

    /// The fix for batch griefing: an order that fails its own checks only loses itself; everyone else's opens.
    /// (A wallet can no longer make its own accepted order fail by withdrawing or revoking: see the tests below.)
    function test_cannotStopOtherPlayersTrades() public {
        vm.prank(operator);
        vault.withdraw(eve, 95 * USDT);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        InstantVault.Fill[] memory items = new InstantVault.Fill[](3);
        items[0] = _fill(_order(eve, 0, 10 * USDT, 30), eveSessionKey, 190, 0, 0); // over her balance
        items[1] = _fill(_order(alice, 0, 10 * USDT, 30), aliceSessionKey, 190, 0, 0);
        items[2] = _fill(_order(eve, 1, 10 * USDT, 30), aliceSessionKey, 190, 0, 0); // signed by a key not hers
        vm.recordLogs();
        vm.prank(operator);
        vault.openTrades(items, _one(r));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bool f0,, InstantVault.Refusal w0) =
            _eventFor(logs, InstantVault.OrderRejected.selector, vault.hashOrder(items[0].order));
        assertTrue(f0);
        assertEq(uint8(w0), uint8(InstantVault.Refusal.BalanceShort));
        (bool f2,, InstantVault.Refusal w2) =
            _eventFor(logs, InstantVault.OrderRejected.selector, vault.hashOrder(items[2].order));
        assertTrue(f2);
        assertEq(uint8(w2), uint8(InstantVault.Refusal.NoPermission));
        assertEq(_openStake(alice), 10 * USDT, "Alice's trade opened");
        assertEq(_openStake(eve), 0);
    }

    /// The free cancel, closed: once an order is accepted, nothing its wallet does can make it fail on chain within
    /// the wallet delay. Eve asks to withdraw (her withdraw is not open yet) and revokes the key; the order still opens.
    function test_walletCannotUndoAnAcceptedOrder() public {
        InstantVault.Fill memory accepted = _fill(_order(eve, 0, 100 * USDT, 30), eveSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        vm.startPrank(eve);
        vault.requestWithdrawal();
        vm.expectRevert(
            abi.encodeWithSelector(InstantVault.WithdrawalNotReady.selector, block.timestamp + vault.walletDelaySeconds())
        );
        vault.withdraw(eve, type(uint256).max);
        vault.revoke(eveSession);
        vm.stopPrank();
        // The operator lands the order at the last second of its deadline, well inside the wallet delay.
        vm.warp(accepted.order.deadline);
        vm.prank(operator);
        vault.openTrades(_one(accepted), _one(r));
        assertTrue(vault.trades(vault.hashOrder(accepted.order)) != bytes32(0), "the accepted order opened");
        assertEq(_openStake(eve), 100 * USDT);
        assertEq(_balance(eve), 0);
    }

    /// What the vault leaves to the operator, pinned so it stays written down. A request that has waited out the delay
    /// is an instant withdrawal again, so the operator must accept no order from a wallet while it has a request
    /// (from the request until it is used or taken back), or the wallet can still cancel that order for free.
    function test_residual_aMaturedRequestCanUndoAnOrder() public {
        vm.prank(eve);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        InstantVault.Fill memory accepted = _fill(_order(eve, 0, 10 * USDT, 30), eveSessionKey, 190, 0, 0);
        vm.prank(eve);
        vault.withdraw(eve, type(uint256).max);
        _openExpectRejected(_one(accepted), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.BalanceShort);
    }

    /// Exit opens after `silenceSeconds` without an operator call, and empties the balance at once. The operator must
    /// call well inside that even when idle: an empty `voidTrades` is a call that changes nothing else.
    function test_residual_operatorSilenceOpensExitAndAHeartbeatClosesIt() public {
        vm.warp(block.timestamp + vault.silenceSeconds() - 1);
        vm.prank(operator);
        vault.voidTrades(new InstantVault.VoidItem[](0));
        (, uint40 lastOperatorAt,,) = vault.state();
        assertEq(lastOperatorAt, block.timestamp);
        vm.warp(block.timestamp + vault.silenceSeconds() - 1);
        vm.prank(eve);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
        assertEq(_balance(eve), 100 * USDT);

        // Without it, an exit lands ahead of an accepted order and the order fails.
        vm.warp(block.timestamp + 1);
        InstantVault.Fill memory accepted = _fill(_order(eve, 0, 10 * USDT, 30), eveSessionKey, 190, 0, 0);
        vm.prank(eve);
        vault.exit();
        _openExpectRejected(_one(accepted), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.BalanceShort);
    }

    /// A newer permission for the same key replaces the old one at once, so one with smaller limits makes an accepted
    /// order fail. The wallet signs it, but only the operator lands it: the operator must hold a new permission back
    /// until every order the wallet has waiting has landed.
    function test_residual_aNewerPermissionCanUndoAnOrder() public {
        InstantVault.Fill memory accepted = _fill(_order(eve, 0, 10 * USDT, 30), eveSessionKey, 190, 0, 0);
        InstantVault.Permission memory smaller = _permission(eve, eveSession, 2);
        smaller.perTradeMax = 1 * USDT;
        _authorise(smaller, eveKey);
        _openExpectRejected(
            _one(accepted), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.OverPerTradeMax
        );
    }

    /// Exiting at the last moment cannot stop a settle batch for others either.
    function test_exitCannotStopOtherPlayersSettles() public {
        Opened memory a = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        seq -= 1;
        Opened memory e = _openOne(eve, eveSessionKey, 0, 10 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(eve);
        vault.exit();
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](2);
        items[0] = InstantVault.SettleItem({id: e.id, trade: e.rec, evidence: _idx(0, 1), witness: ""});
        items[1] = InstantVault.SettleItem({id: a.id, trade: a.rec, evidence: _idx(0, 1), witness: ""});
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 5));
        vm.prank(operator);
        vault.settleTrades(items, rs);
        assertEq(_balance(alice), 90 * USDT + 19 * USDT);
    }

    function test_cannotReplayAnotherPlayersOrderOntoTheirOwnWallet() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        o.order.wallet = eve;
        _openExpectRejected(_one(o), _one(r), 0, InstantVault.Refusal.NoPermission);
    }

    function test_aStolenLowLimitKeyIsBoundByItsOwnLimit() public {
        // Alice has a second session with a small daily loss limit; its key is stolen.
        (address laptop, uint256 laptopKey) = makeAddrAndKey("aliceLaptop");
        InstantVault.Permission memory p = _permission(alice, laptop, 1);
        p.dailyLossLimit = 5 * USDT;
        _authorise(p, aliceKey);
        Opened memory c = _openOne(alice, laptopKey, 0, 5 * USDT, 190, 0, 0);
        _settleOne(c, -1); // lost 5
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * CENT, 30), laptopKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.DailyLossLimit
        );
    }
}

/// @notice What the admin and the guardian can and cannot reach.
contract AdminGuardianLimitsTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    /// The admin reaches the treasury only: no pool's money (free or locked), no player's balance, no pool move.
    function test_adminCannotReachBalancesPoolsOrWithdraw() public {
        _openOne(alice, aliceSessionKey, 0, 50 * USDT, 190, 0, 0);
        uint256 t = _treasury();
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.InsufficientHouse.selector);
        vault.withdrawHouse(admin, t + 1);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.withdraw(alice, 1);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.sweepPool(EVENT, 1 * USDT);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.closePool(EVENT);
        vm.stopPrank();
        assertEq(_balance(alice), 50 * USDT);
        assertEq(_poolLocked(), 45 * USDT);
    }

    /// Informational finding: the admin can redirect fees already accrued, not only future ones.
    function test_adminCanRedirectAccruedFees() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 50 * USDT, 190, 100, 0);
        _settleOne(c, -1);
        _sweepFees(EVENT);
        address elsewhere = makeAddr("elsewhere");
        vm.prank(admin);
        vault.setFeeRecipient(elsewhere);
        vault.withdrawFees();
        assertEq(usdt.balanceOf(elsewhere), 50 * CENT);
        assertEq(usdt.balanceOf(feeRecipient), 0);
    }

    function test_guardianPauseNeverTrapsMoney() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        Opened memory d = _openOne(alice, aliceSessionKey, 1, 10 * USDT, 190, 100, 0);
        vm.prank(guardian);
        vault.pause();
        _settleOne(c, -1); // settles while paused
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: d.id, trade: d.rec, reason: "match_gone"});
        vm.prank(operator);
        vault.voidTrades(v); // voids while paused
        vault.withdrawFees(); // fee sweep while paused
        _walletWithdraw(alice, type(uint256).max); // the wallet's own request and withdrawal, while paused
        assertEq(_balance(alice), 0);
        vm.prank(guardian);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.unpause();
    }

    function test_oldAdminLosesEveryPowerAfterHandover() public {
        address safe = makeAddr("safe");
        vm.prank(admin);
        vault.transferAdmin(safe);
        vm.prank(safe);
        vault.acceptAdmin();
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.withdrawHouse(admin, 1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.fundHouse(1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.unpause();
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.transferAdmin(admin);
        vm.stopPrank();
    }
}

/// @notice Signatures moved between messages, vaults and chains.
contract SignatureAttackTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function test_permissionForOneVaultIsRefusedByAnother() public {
        InstantVault other = _newVault(_config());
        InstantVault.Permission memory p = _permission(alice, makeAddr("phone2"), 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        other.authorise(p, sig);
    }

    function test_orderForOneVaultIsRefusedByAnother() public {
        InstantVault other = _newVault(_config());
        // Alice authorises the same session key on the other vault, and funds it.
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        bytes memory psig = _sign(aliceKey, other.hashPermission(p));
        vm.prank(operator);
        other.authorise(p, psig);
        vm.prank(alice);
        usdt.approve(address(other), type(uint256).max);
        vm.prank(operator);
        other.deposit(alice, aliceSession, 10 * USDT);
        vm.startPrank(admin);
        usdt.approve(address(other), type(uint256).max);
        other.fundHouse(100 * USDT);
        vm.stopPrank();
        // An order signed for the first vault, and a reading signed for it.
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        other.openTrades(_one(o), _one(r));
        // With a reading signed for the other vault, the order itself still does not verify there.
        Reading memory rr = r.reading;
        r.signature = _sign(oracleKey, other.hashReading(r.eventId, rr));
        vm.recordLogs();
        vm.prank(operator);
        other.openTrades(_one(o), _one(r));
        bytes32 otherId = other.hashOrder(o.order);
        (bool found,, InstantVault.Refusal why) =
            _eventFor(vm.getRecordedLogs(), InstantVault.OrderRejected.selector, otherId);
        assertTrue(found);
        assertEq(uint8(why), uint8(InstantVault.Refusal.NoPermission));
    }

    function test_signaturesDoNotSurviveAChainChange() public {
        InstantVault.Permission memory p = _permission(alice, makeAddr("phone2"), 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.chainId(97);
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, sig);
    }

    function test_noMessageCanStandInForAnother() public {
        // The session key signs a reading-shaped digest; used as an order it recovers someone else.
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        Reading memory fake = Reading({marketId: MARKET, seq: 1, clock: 1, line: _line(1)});
        InstantVault.Fill memory o = _fill(it, aliceSessionKey, 190, 0, 0);
        o.signature = _sign(aliceSessionKey, vault.hashReading(EVENT, fake));
        _openExpectRejected(_one(o), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.NoPermission);
        // A session key's signature is not an oracle reading.
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        r.signature = _sign(aliceSessionKey, vault.hashReading(r.eventId, r.reading));
        InstantVault.Fill memory good = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        vault.openTrades(_one(good), _one(r));
        // The oracle is not a session key.
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), oracleKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.NoPermission
        );
    }

    function test_malformedSignaturesRecoverNobody() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        bytes memory good = o.signature;
        bytes[4] memory bad;
        bad[0] = new bytes(65); // all zero
        bad[1] = abi.encodePacked(bytes32(uint256(1)), bytes32(uint256(1))); // 64-byte compact form
        bytes memory v0 = good;
        bad[2] = abi.encodePacked(_slice(v0, 0, 64), uint8(0)); // v = 0
        bad[3] = abi.encodePacked(good, uint8(0)); // 66 bytes
        for (uint256 k; k < 4; ++k) {
            o.signature = bad[k];
            _openExpectRejected(_one(o), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.NoPermission);
        }
    }

    function _slice(bytes memory b, uint256 from, uint256 len) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out[i] = b[from + i];
        }
    }
}

/// @notice Hostile smart players at `authorise`.
contract Erc1271HardeningTest is Base {
    /// A megabyte answer costs the wallet about 2M gas to produce inside its own frame (memory expansion),
    /// paid from the operator's transaction. The vault reads back only 32 bytes, so it does not pay a second
    /// time to copy it (that copy would add about as much again). The operator simulates `authorise` first.
    function test_returnBombIsNotCopiedAndFails() public {
        address wallet = address(new ReturnBombAccount());
        InstantVault.Permission memory p = _permission(wallet, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        uint256 g = gasleft();
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, sig);
        assertLt(g - gasleft(), 2_300_000, "the answer was copied into the vault's memory too");
    }

    function test_gasBurnerFailsInsteadOfStealingTheTrade() public {
        address wallet = address(new GasBurnAccount());
        InstantVault.Permission memory p = _permission(wallet, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise{gas: 2_000_000}(p, sig);
    }

    function test_aWalletThatApprovesEverythingOnlyAuthorisesItself() public {
        address yes = address(new YesAccount());
        // It can give itself a permission (its own business)...
        InstantVault.Permission memory p = _permission(yes, aliceSession, 1);
        vm.prank(operator);
        vault.authorise(p, hex"00");
        // ...but its answer means nothing for anyone else's permission.
        InstantVault.Permission memory q = _permission(alice, aliceSession, 1);
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(q, hex"00");
    }
}

/// @notice The vault on tokens shaped differently from BSC USDT.
contract TokenBehaviourTest is Base {
    function _vaultOn(address token) internal returns (InstantVault v) {
        InstantVault.Config memory c = _config();
        c.token = token;
        v = _newVault(c);
    }

    function test_worksWithATokenThatReturnsNothing() public {
        NoReturnToken t = new NoReturnToken();
        InstantVault v = _vaultOn(address(t));
        t.mint(alice, 10 * USDT);
        vm.prank(alice);
        t.approve(address(v), type(uint256).max);
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, v.hashPermission(p));
        vm.startPrank(operator);
        v.authorise(p, sig);
        v.deposit(alice, aliceSession, 10 * USDT);
        v.withdraw(alice, 4 * USDT);
        vm.stopPrank();
        assertEq(t.balanceOf(alice), 4 * USDT);
        assertEq(t.balanceOf(address(v)), 6 * USDT);
    }

    /// Known limitation, documented: a token that keeps part of each transfer leaves the vault short, because
    /// `deposit` credits what was asked for, not what arrived. BSC USDT takes no fee; the vault must not be
    /// deployed on a token that does.
    function test_knownLimitation_feeOnTransferLeavesTheVaultShort() public {
        FeeOnTransferToken t = new FeeOnTransferToken();
        InstantVault v = _vaultOn(address(t));
        t.mint(alice, 100 * USDT);
        vm.prank(alice);
        t.approve(address(v), type(uint256).max);
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, v.hashPermission(p));
        vm.startPrank(operator);
        v.authorise(p, sig);
        v.deposit(alice, aliceSession, 100 * USDT);
        vm.stopPrank();
        assertLt(t.balanceOf(address(v)), v.balanceOf(alice));
    }
}

/// @notice A token that calls the recipient back cannot be used to take a balance twice.
contract ReentrancyTest is Base {
    HookToken hook;
    InstantVault v;
    ReentrantPlayer player;
    uint256 ownerKey;

    function setUp() public override {
        super.setUp();
        hook = new HookToken();
        InstantVault.Config memory c = _config();
        c.token = address(hook);
        v = _newVault(c);
        address owner;
        (owner, ownerKey) = makeAddrAndKey("reentrantOwner");
        player = new ReentrantPlayer(owner);
        player.setVault(v);
        player.approve(address(hook), address(v));
        hook.mint(address(player), 100 * USDT);
        InstantVault.Permission memory p = _permission(address(player), aliceSession, 1);
        bytes memory sig = _sign(ownerKey, v.hashPermission(p));
        vm.startPrank(operator);
        v.authorise(p, sig);
        v.deposit(address(player), aliceSession, 100 * USDT);
        vm.stopPrank();
    }

    /// The operator pays the player, whose token hook withdraws again on its own matured request: it gets what is
    /// left and never more than the balance.
    function test_reenteringWithdrawTakesOnlyWhatIsLeft() public {
        player.requestWithdrawal();
        vm.warp(block.timestamp + v.walletDelaySeconds());
        player.setMode(1);
        vm.prank(operator);
        v.withdraw(address(player), 30 * USDT);
        assertEq(player.reentrySucceeded(), 1);
        assertEq(hook.balanceOf(address(player)), 100 * USDT, "never more than the balance");
        assertEq(v.balanceOf(address(player)), 0);
        assertEq(hook.balanceOf(address(v)), 0);
    }

    /// The player's own withdrawal uses up its request before the token is sent, so withdrawing again from inside
    /// the transfer finds no request.
    function test_reenteringItsOwnWithdrawGetsNothingMore() public {
        player.requestWithdrawal();
        vm.warp(block.timestamp + v.walletDelaySeconds());
        player.setMode(1);
        player.withdraw(30 * USDT);
        assertEq(player.reentrySucceeded(), 0);
        assertEq(hook.balanceOf(address(player)), 30 * USDT);
        assertEq(v.balanceOf(address(player)), 70 * USDT);
    }

    function test_reenteringExitGetsNothingMore() public {
        player.setMode(2);
        vm.warp(block.timestamp + 6 hours);
        player.exit();
        assertEq(player.reentrySucceeded(), 0);
        assertEq(hook.balanceOf(address(player)), 100 * USDT);
        assertEq(hook.balanceOf(address(v)), 0);
    }
}

/// @notice Every function against the pause: only `deposit` and `openTrades` stop.
contract PauseMatrixTest is Base {
    function test_matrix() public {
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        Opened memory a = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        Opened memory b = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        vm.prank(guardian);
        vault.pause();

        // Stopped.
        vm.prank(operator);
        vm.expectRevert(InstantVault.IsPaused.selector);
        vault.deposit(alice, aliceSession, 1);
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        vm.prank(operator);
        vm.expectRevert(InstantVault.IsPaused.selector);
        vault.openTrades(_one(o), _one(r));

        // Still working.
        _authorise(_permission(alice, makeAddr("tablet"), 1), aliceKey);
        _settleOne(a, -1);
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: b.id, trade: b.rec, reason: "match_gone"});
        vm.prank(operator);
        vault.voidTrades(v);
        vm.prank(alice);
        vault.revoke(makeAddr("tablet"));
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        vm.prank(alice);
        vault.withdraw(alice, 1);
        vm.prank(operator);
        vault.withdraw(alice, 1);
        vault.withdrawFees();
        vm.startPrank(admin);
        vault.fundHouse(1);
        vault.withdrawHouse(admin, 1);
        vault.setFeeBps(50);
        vault.setFeeRecipient(feeRecipient);
        vault.transferAdmin(address(0));
        vm.stopPrank();
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        assertEq(_balance(alice), 0);
    }
}

/// @notice Fuzzed callers against every role-gated function.
contract AccessControlFuzzTest is Base {
    function testFuzz_onlyTheRoleMayCall(address who) public {
        vm.assume(who != operator && who != admin && who != guardian && who != allocator);
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        vm.startPrank(who);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.authorise(p, "");
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.deposit(alice, aliceSession, 1);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.openTrades(new InstantVault.Fill[](0), new InstantVault.SignedReading[](0));
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.settleTrades(new InstantVault.SettleItem[](0), new InstantVault.SignedReading[](0));
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.voidTrades(new InstantVault.VoidItem[](0));
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.fundHouse(1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.withdrawHouse(who, 1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeBps(1);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeRecipient(who);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.transferAdmin(who);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.unpause();
        vm.expectRevert(InstantVault.NotGuardian.selector);
        vault.pause();
        vm.expectRevert(InstantVault.NotPendingAdmin.selector);
        vault.acceptAdmin();
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.openPool(OTHER_EVENT, 0);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.fundPool(EVENT, 0);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.sweepPool(EVENT, 0);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.closePool(EVENT);
        vm.stopPrank();
        if (who != alice) {
            vm.prank(who);
            vm.expectRevert(InstantVault.NotAllowed.selector);
            vault.withdraw(alice, 0);
        }
    }
}

/// @notice Every limit at exactly its edge: accepted on the line, refused one past it.
contract BoundaryTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 1_000 * USDT);
    }

    function _opens(InstantVault.Fill memory o, InstantVault.SignedReading memory r) internal returns (bool) {
        bytes32 id = vault.hashOrder(o.order);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        return vault.trades(id) != bytes32(0);
    }

    function test_deadlineIsInclusive() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.deadline = uint64(vm.getBlockTimestamp());
        assertTrue(_opens(_fill(it, aliceSessionKey, 190, 0, 0), _reading(MARKET, seq, 600, 0)));
    }

    function test_permissionValidUntilIsInclusive() public {
        (address d, uint256 k) = makeAddrAndKey("edge");
        uint256 t = vm.getBlockTimestamp();
        InstantVault.Permission memory p = _permission(alice, d, 1);
        p.validUntil = uint64(t + 100);
        _authorise(p, aliceKey);
        vm.warp(t + 100);
        assertTrue(_opens(_fill(_order(alice, 0, 1 * USDT, 30), k, 190, 0, 0), _reading(MARKET, seq, 600, 0)));
        vm.warp(t + 101);
        seq += 1;
        assertFalse(_opens(_fill(_order(alice, 0, 1 * USDT, 30), k, 190, 0, 0), _reading(MARKET, seq, 600, 0)));
    }

    function test_priceFloorAndCeiling() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        assertTrue(_opens(_fill(it, aliceSessionKey, 101, 0, 0), _reading(MARKET, seq, 600, 0)));
        seq += 1;
        assertTrue(
            _opens(_fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 500, 0, 0), _reading(MARKET, seq, 600, 0))
        );
    }

    function test_feeAtExactlyBothLimits() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.maxFeeBps = 100; // ceiling is also 100
        assertTrue(_opens(_fill(it, aliceSessionKey, 190, 100, 0), _reading(MARKET, seq, 600, 0)));
    }

    function test_stakeAtExactlyPerTradeMaxAndOneUnit() public {
        assertTrue(
            _opens(_fill(_order(alice, 0, 100 * USDT, 30), aliceSessionKey, 190, 0, 0), _reading(MARKET, seq, 600, 0))
        );
        seq += 1;
        assertTrue(_opens(_fill(_order(alice, 0, CENT, 30), aliceSessionKey, 190, 0, 0), _reading(MARKET, seq, 600, 0)));
    }

    function test_dailyLossExactlyAtLimit() public {
        // Limit 500: five open trades of 100 reach it exactly; one more cent does not fit.
        for (uint256 k; k < 5; ++k) {
            assertTrue(
                _opens(
                    _fill(_order(alice, 0, 100 * USDT, 30), aliceSessionKey, 190, 0, 0), _reading(MARKET, seq, 600, 0)
                )
            );
            seq += 1;
        }
        assertFalse(
            _opens(_fill(_order(alice, 0, CENT, 30), aliceSessionKey, 190, 0, 0), _reading(MARKET, seq, 600, 0))
        );
    }

    function test_silenceBoundary() public {
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 6 hours - 1);
        vm.prank(alice);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
        vm.warp(t + 6 hours);
        vm.prank(alice);
        vault.exit();
    }
}

/// @notice One trade at a time, every parameter fuzzed: value is conserved to the wei, the user gets exactly
///         the engine's payout, and the house never pays more than it locked.
contract ConservationFuzzTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        vm.prank(admin);
        vault.setFeeBps(500);
        _deposit(alice, aliceSession, 1_000 * USDT);
    }

    function testFuzz_openSettleConserves(
        uint256 stakeCents,
        uint16 price,
        uint16 feeBps,
        bool up,
        int64 entryLine,
        int64 settleLine
    ) public {
        stakeCents = bound(stakeCents, 1, 10_000);
        price = uint16(bound(price, 101, 500));
        feeBps = uint16(bound(feeBps, 0, 500));
        uint256 total0 = _balance(alice) + _openStake(alice) + _poolFree() + _poolLocked() + _fees() + _treasury();

        Opened memory c = _openOne(alice, aliceSessionKey, up ? 0 : 1, stakeCents * CENT, price, feeBps, entryLine);
        uint256 fee = stakeCents * feeBps / 10_000;
        uint256 net = stakeCents - fee;
        uint256 pay = net * price / 100;
        assertEq(_poolLocked(), (pay - net) * CENT, "locked = liability");

        uint256 balanceBefore = _balance(alice);
        _settleOne(c, settleLine);
        Outcome o = updown.outcome(up ? 0 : 1, entryLine, settleLine);
        uint256 want = o == Outcome.Won ? pay : (o == Outcome.Tied ? stakeCents : 0);
        assertEq(_balance(alice) - balanceBefore, want * CENT, "user got the rule's amount");
        assertEq(_fees(), o == Outcome.Tied ? 0 : fee * CENT, "fee only on decided trades");
        assertEq(_poolLocked(), 0);
        assertEq(
            _balance(alice) + _openStake(alice) + _poolFree() + _poolLocked() + _fees() + _treasury(), total0, "conserved"
        );
        assertEq(usdt.balanceOf(address(vault)), total0, "backed");
    }
}

/// @notice A whole round, then the operator vanishing: every balance ends where it should and nothing is stuck.
contract LifecycleTest is Base {
    function test_fullRoundThenOperatorVanishes() public {
        _authoriseDefaults();
        uint256 aliceStart = usdt.balanceOf(alice);
        uint256 bobStart = usdt.balanceOf(bob);
        uint256 adminStart = usdt.balanceOf(admin);
        uint256 houseStart = _treasury() + _poolFree();

        _deposit(alice, aliceSession, 100 * USDT);
        _deposit(bob, bobSession, 100 * USDT);
        Opened memory a1 = _openOne(alice, aliceSessionKey, 0, 20 * USDT, 190, 100, 0); // wins
        Opened memory b1 = _openOne(bob, bobSessionKey, 0, 30 * USDT, 210, 100, 0); // loses
        Opened memory a2 = _openOne(alice, aliceSessionKey, 1, 10 * USDT, 190, 100, 7); // ties
        Opened memory b2 = _openOne(bob, bobSessionKey, 1, 15 * USDT, 190, 100, 0); // voided
        Opened memory a3 = _openOne(alice, aliceSessionKey, 1, 5 * USDT, 300, 100, 0); // left open
        _settleOne(a1, 1);
        _settleOne(b1, -1);
        _settleOne(a2, 7);
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: b2.id, trade: b2.rec, reason: "cancelled"});
        vm.prank(operator);
        vault.voidTrades(v);
        _sweepFees(EVENT);
        vault.withdrawFees();

        // a1: net 1,980 x 1.90 = 3,762 back. b1: lost 30. Fees: 20 + 30 cents.
        assertEq(usdt.balanceOf(feeRecipient), 50 * CENT);

        // The operator goes silent with a3 open. Everyone leaves.
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        vm.prank(alice);
        vault.exit();
        vm.prank(bob);
        vault.exit();
        // a3 keeps its lock in the event's pool until anyone releases it; then the pool closes empty.
        assertEq(_poolLocked(), 990 * CENT, "a3: net 4.95 at 3.00 locks 14.85 - 4.95");
        vm.prank(makeAddr("anyone"));
        vault.releaseStale(_ref(a3));
        assertEq(_poolLocked(), 0, "nothing left locked");
        vm.prank(allocator);
        vault.closePool(EVENT);
        uint256 t = _treasury();
        vm.prank(admin);
        vault.withdrawHouse(admin, t);
        assertEq(usdt.balanceOf(address(vault)), 0, "nothing stuck in the vault");

        // Alice: +17.62 net on a1 (37.62 back on 20), a2 tied, a3 refunded.
        assertEq(usdt.balanceOf(alice), aliceStart + 1_762 * CENT);
        // Bob: lost 30 on b1, b2 refunded.
        assertEq(usdt.balanceOf(bob), bobStart - 30 * USDT);
        // The house: kept Bob's net 29.70, paid Alice's winnings 17.82 (her 17.62 net plus the 20 cent fee).
        assertEq(usdt.balanceOf(admin), adminStart + houseStart + 2_970 * CENT - 1_782 * CENT);
        assertTrue(a3.id != bytes32(0));
    }
}

/// @notice The rounding fix: with fees rounded up, the fee actually charged must stay within the limits.
contract FeeRoundsUpLimitTest is Base {
    function _config() internal view override returns (InstantVault.Config memory c) {
        c = super._config();
        c.feeRoundsUp = true;
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function test_oneCentStakeCannotPayAWholeCentFee() public {
        // 1% of 1 cent rounds up to 1 cent: 100% of the stake. Refused.
        InstantVault.Order memory it = _order(alice, 0, CENT, 30);
        it.maxFeeBps = 100;
        _openExpectRejected(
            _one(_fill(it, aliceSessionKey, 190, 100, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.FeeTooHigh
        );
    }

    function test_roundedUpFeeWithinTheLimitsIsTaken() public {
        // 1 USDT at 1%: exactly 1 cent.
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 100, 0);
        _settleOne(c, -1);
        assertEq(_fees(), 1 * CENT);
    }
}
