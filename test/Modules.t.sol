// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Reading, Outcome} from "../src/RuleModule.sol";
import {asOutcome} from "./utils/ModuleMocks.sol";
import {UpDownModule} from "../src/modules/UpDownModule.sol";
import {
    ToyModule,
    AlwaysWinModule,
    RevertingModule,
    GasBurnModule,
    MalformedModule,
    StateWritingModule,
    DecideRevertsModule,
    NeverDecidesModule
} from "./utils/ModuleMocks.sol";

/// @notice Helpers for opening and settling trades under any module.
abstract contract ModuleBase is Base {
    bytes32 internal constant TOY_MATCH = keccak256("toy:1");

    function _toyOrder(address wallet, uint32 module, uint8 side, uint256 stake)
        internal
        returns (InstantVault.Order memory o)
    {
        o.wallet = wallet;
        o.module = module;
        o.eventId = EVENT;
        o.marketId = TOY_MATCH;
        o.side = side;
        o.stake = stake;
        o.minPriceX100 = 101;
        o.maxFeeBps = 500;
        o.nonce = ++orderNonce;
        o.deadline = uint64(block.timestamp + 60);
    }

    /// Opens a trade under `module` on one entry reading of the toy market. `state` is what that module returns.
    function _openUnder(uint32 module, uint8 side, uint256 stake, bytes32 state) internal returns (Opened memory c) {
        InstantVault.Order memory it = _toyOrder(alice, module, side, stake);
        _fillToy(it);
        c.id = vault.hashOrder(it);
        c.rec = _toyRecord(module, side, stake, state);
        assertEq(vault.trades(c.id), vault.hashTrade(c.rec), "opened as expected");
    }

    function _fillToy(InstantVault.Order memory it) internal {
        InstantVault.Fill[] memory fills = _one(_fill(it, aliceSessionKey, 190, 0, 0));
        InstantVault.SignedReading[] memory rs = _one(_signedData(TOY_MATCH, seq++, 0, bytes32(0)));
        vm.prank(operator);
        vault.openTrades(fills, rs);
    }

    /// Alice's toy-market trade as the vault records it.
    function _toyRecord(uint32 module, uint8 side, uint256 stake, bytes32 state)
        internal
        view
        returns (InstantVault.TradeRecord memory rec)
    {
        (,,, uint32 epoch,,,,) = vault.players(alice);
        rec.wallet = alice;
        rec.sessionKey = aliceSession;
        rec.module = module;
        rec.eventId = EVENT;
        rec.marketId = TOY_MATCH;
        rec.side = side;
        rec.stakeUnits = uint64(stake / CENT);
        rec.priceX100 = 190;
        rec.epoch = epoch;
        rec.state = state;
    }

    function _signedData(bytes32 m, uint64 s, int64 clock, bytes32 data)
        internal
        view
        returns (InstantVault.SignedReading memory)
    {
        Reading memory r = Reading({marketId: m, seq: s, clock: clock, line: data});
        return InstantVault.SignedReading({
            eventId: EVENT,
            reading: r,
            signature: _sign(oracleKey, vault.hashReading(EVENT, r))
        });
    }

    /// Settles a toy-market trade on one evidence reading carrying `data` as its line.
    function _settleToy(Opened memory c, bytes32 data) internal {
        InstantVault.SignedReading memory r = _signedData(TOY_MATCH, seq++, 1, data);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0), witness: ""});
        vm.prank(operator);
        vault.settleTrades(items, _one(r));
    }

    function _expectSettleToyRefused(Opened memory c, InstantVault.Refusal why, uint16 code) internal {
        InstantVault.SignedReading memory r = _signedData(TOY_MATCH, seq++, 1, bytes32(0));
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0), witness: ""});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, why, code));
        vault.settleTrades(items, _one(r));
    }
}

/// @notice Adding, closing and reopening modules: admin only, behind the key-change delay, never replaced.
contract RegistryTest is ModuleBase {
    ToyModule toy;

    function setUp() public override {
        super.setUp();
        toy = new ToyModule();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function _propose(uint32 id, address impl) internal {
        vm.prank(admin);
        vault.proposeModule(id, impl, PRICE_CAP);
    }

    function test_proposeThenAddAfterTheDelay() public {
        uint256 t = vm.getBlockTimestamp();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.ModuleProposed(2, address(toy), address(toy).codehash, uint64(t + 24 hours), PRICE_CAP);
        _propose(2, address(toy));
        vm.warp(t + 24 hours - 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.ModuleNotReady.selector, uint64(t + 24 hours)));
        vault.addModule(2);
        vm.warp(t + 24 hours);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.ModuleAdded(2, address(toy), address(toy).codehash, PRICE_CAP);
        vm.prank(admin);
        vault.addModule(2);
        (address impl, bool open,, bytes32 codehash) = vault.modules(2);
        assertEq(impl, address(toy));
        assertEq(codehash, address(toy).codehash);
        assertTrue(open);
        // And it opens trades.
        Opened memory c = _openUnder(2, 0, 1 * USDT, toy.STATE());
        _settleToy(c, bytes32(uint256(0))); // won
        assertEq(_balance(alice), 99 * USDT + 190 * CENT);
    }

    function test_revert_onlyAdminProposesAddsCancels() public {
        address[3] memory who = [operator, guardian, makeAddr("anyone")];
        for (uint256 k; k < 3; ++k) {
            vm.startPrank(who[k]);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.proposeModule(2, address(toy), PRICE_CAP);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.addModule(2);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.cancelModule(2);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.reopenModule(1);
            vm.stopPrank();
        }
    }

    function test_revert_badProposals() public {
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.ModuleExists.selector);
        vault.proposeModule(0, address(toy), PRICE_CAP); // id 0 is never a module
        vm.expectRevert(InstantVault.ModuleExists.selector);
        vault.proposeModule(1, address(toy), PRICE_CAP); // module 1 is taken, and never replaced
        vm.expectRevert(InstantVault.BadModule.selector);
        vault.proposeModule(2, makeAddr("no code"), PRICE_CAP);
        vm.stopPrank();
    }

    function test_idsAreNeverReused() public {
        _propose(2, address(toy));
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vault.addModule(2);
        address another = address(new ToyModule());
        vm.prank(admin);
        vm.expectRevert(InstantVault.ModuleExists.selector);
        vault.proposeModule(2, another, PRICE_CAP);
    }

    function test_cancel() public {
        _propose(2, address(toy));
        vm.expectEmit(true, false, false, false, address(vault));
        emit InstantVault.ModuleProposalCancelled(2);
        vm.prank(admin);
        vault.cancelModule(2);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vm.expectRevert(InstantVault.NoPendingModule.selector);
        vault.addModule(2);
        vm.prank(admin);
        vm.expectRevert(InstantVault.NoPendingModule.selector);
        vault.cancelModule(2);
    }

    /// The code that takes effect is the code that was announced.
    function test_revert_codeChangedBetweenProposalAndAdd() public {
        _propose(2, address(toy));
        vm.etch(address(toy), address(new AlwaysWinModule()).code);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vm.expectRevert(InstantVault.BadModule.selector);
        vault.addModule(2);
    }

    function test_closeByAdminOrGuardianStopsNewTradesOnly() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.expectEmit(true, true, false, false, address(vault));
        emit InstantVault.ModuleClosed(UPDOWN, guardian);
        vm.prank(guardian);
        vault.closeModule(UPDOWN);
        // No new trade under it.
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.ModuleClosed
        );
        // The open trade still settles.
        _settleOne(c, 1);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }

    function test_revert_close() public {
        vm.prank(operator);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.closeModule(UPDOWN);
        vm.prank(admin);
        vm.expectRevert(InstantVault.UnknownModuleId.selector);
        vault.closeModule(9);
        vm.prank(admin);
        vault.closeModule(UPDOWN);
        vm.prank(admin);
        vm.expectRevert(InstantVault.ModuleNotOpen.selector);
        vault.closeModule(UPDOWN);
    }

    /// A close (by the guardian, perhaps by mistake) is undone by the admin at once, as `unpause` undoes `pause`.
    function test_adminReopensAtOnce() public {
        vm.prank(admin);
        vm.expectRevert(InstantVault.ModuleNotClosed.selector);
        vault.reopenModule(UPDOWN);
        vm.prank(guardian);
        vault.closeModule(UPDOWN);
        vm.expectEmit(true, false, false, false, address(vault));
        emit InstantVault.ModuleReopened(UPDOWN);
        vm.prank(admin);
        vault.reopenModule(UPDOWN);
        (, bool open,,) = vault.modules(UPDOWN);
        assertTrue(open);
        _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
    }

    function test_revert_reopen() public {
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.UnknownModuleId.selector);
        vault.reopenModule(9);
        vm.stopPrank();
        vm.prank(guardian);
        vault.closeModule(UPDOWN);
        vm.prank(guardian);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.reopenModule(UPDOWN); // the guardian can only stop, never start
    }

    function test_revert_reopenWithChangedCode() public {
        vm.prank(admin);
        vault.closeModule(UPDOWN);
        vm.etch(address(updown), address(new AlwaysWinModule()).code);
        vm.prank(admin);
        vm.expectRevert(InstantVault.BadModule.selector);
        vault.reopenModule(UPDOWN);
    }

    /// A module whose code is not what was registered decides nothing: no new trade, no settle.
    function test_changedCodeIsRefusedAtUse() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.etch(address(updown), address(new AlwaysWinModule()).code);
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.ModuleCodeChanged
        );
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 1));
        InstantVault.SettleItem[] memory items = _settleItem(c);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.ModuleCodeChanged, 0)
        );
        vault.settleTrades(items, rs);
        // The money is never trapped: the operator can return it.
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: c.id, trade: c.rec, reason: "module_changed"});
        vm.prank(operator);
        vault.voidTrades(v);
        assertEq(_balance(alice), 100 * USDT);
    }

    function test_revert_unknownModuleInOrder() public {
        InstantVault.Order memory it = _toyOrder(alice, 7, 0, 1 * USDT);
        _openExpectRejected(
            _one(_fill(it, aliceSessionKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            InstantVault.Refusal.UnknownModule
        );
    }

    function test_revert_badModuleAtDeploy() public {
        address[] memory m = new address[](1);
        m[0] = makeAddr("no code");
        vm.expectRevert(InstantVault.BadModule.selector);
        new InstantVault(_config(), _inits(m));
    }
}

/// @notice A trade belongs to the module its player signed for, and two modules run side by side.
contract ScopeTest is ModuleBase {
    ToyModule toy;

    function _modules() internal override returns (address[] memory m) {
        toy = new ToyModule();
        m = new address[](2);
        m[0] = address(updown);
        m[1] = address(toy);
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        _deposit(bob, bobSession, 100 * USDT);
    }

    function test_anOrderCannotBeMovedToAnotherModule() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        o.order.module = 2; // signed for module 1
        _openExpectRejected(_one(o), _one(_reading(MARKET, seq, 600, 0)), 0, InstantVault.Refusal.NoPermission);
    }

    function test_aTradeCannotBeDecidedByAnotherModule() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        c.rec.module = 2;
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0), witness: ""});
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 630, 0);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.UnknownTrade, 0)
        );
        vault.settleTrades(items, _one(r));
    }

    function test_evidenceFromAnotherMarketIsRefused() public {
        Opened memory c = _openUnder(2, 0, 1 * USDT, toy.STATE());
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 1, 0); // module 1's market, not the toy's
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0), witness: ""});
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.WrongMarket, 0)
        );
        vault.settleTrades(items, _one(r));
    }

    function test_twoModulesInOneBatch() public {
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_order(alice, 0, 2 * USDT, 30), aliceSessionKey, 190, 0, 0);
        items[1] = _fill(_toyOrder(bob, 2, 3, 3 * USDT), bobSessionKey, 190, 0, 1);
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 600, 0), _signedData(TOY_MATCH, seq, 0, 0));
        vm.prank(operator);
        vault.openTrades(items, rs);
        assertEq(_openStake(alice), 2 * USDT);
        assertEq(_openStake(bob), 3 * USDT);
    }

    function test_everyToyOutcomeMovesTheRightMoney() public {
        uint256 houseBefore = _poolFree();
        Opened memory w = _openUnder(2, 0, 1 * USDT, toy.STATE());
        _settleToy(w, bytes32(uint256(0))); // won: 1.90
        Opened memory l = _openUnder(2, 1, 1 * USDT, toy.STATE());
        _settleToy(l, bytes32(uint256(1))); // lost
        Opened memory lv = _openUnder(2, 2, 1 * USDT, toy.STATE());
        _settleToy(lv, bytes32(uint256(2))); // tied
        Opened memory v = _openUnder(2, 3, 1 * USDT, toy.STATE());
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(v.id, alice, EVENT, 1_000_000, 0, toy.TOY_VOID(), 1 * USDT, 0);
        _settleToy(v, bytes32(uint256(3))); // void, proven by the module
        // +0.90 on the win, -1 on the loss, nothing on tied and void.
        assertEq(_balance(alice), 100 * USDT - 10 * CENT);
        assertEq(_poolFree(), houseBefore + 10 * CENT);
        assertEq(_poolLocked(), 0);
    }

    function test_toyRefusalsCarryTheModuleCode() public {
        _openExpectRejected(
            _one(_fill(_toyOrder(alice, 2, 4, 1 * USDT), aliceSessionKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            1
        );
    }
}

/// @notice Modules that misbehave. Each refuses its own order and touches nothing else, and no trade under one is
///         ever trapped.
contract HostileModuleTest is ModuleBase {
    uint32 constant REVERTS = 2;
    uint32 constant BURNS = 3;
    uint32 constant ONE_WORD = 4;
    uint32 constant WIDE = 5;
    uint32 constant WRITES = 6;
    uint32 constant ALWAYS_WIN = 7;
    uint32 constant DECIDE_REVERTS = 8;
    uint32 constant NEVER_DECIDES = 9;
    uint32 constant VOID_NO_LABEL = 10; // a refund with no reason
    uint32 constant SHARE_ABOVE_WHOLE = 11; // paid more than the whole maximum
    uint32 constant REFUND_ABOVE_WHOLE = 12; // refunded more than the whole stake

    function _modules() internal override returns (address[] memory m) {
        m = new address[](12);
        m[0] = address(updown);
        m[1] = address(new RevertingModule());
        m[2] = address(new GasBurnModule());
        m[3] = address(new MalformedModule(0));
        m[4] = address(new MalformedModule(1));
        m[5] = address(new StateWritingModule());
        m[6] = address(new AlwaysWinModule());
        m[7] = address(new DecideRevertsModule());
        m[8] = address(new NeverDecidesModule());
        m[9] = address(new MalformedModule(2));
        m[10] = address(new MalformedModule(3));
        m[11] = address(new MalformedModule(4));
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        _deposit(bob, bobSession, 100 * USDT);
    }

    function _expectOpenFails(uint32 module) internal {
        uint256 houseBefore = _poolFree();
        _openExpectRejected(
            _one(_fill(_toyOrder(alice, module, 0, 1 * USDT), aliceSessionKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            InstantVault.Refusal.ModuleFailed
        );
        assertEq(_poolFree(), houseBefore);
    }

    function test_openFailuresRefuseOnlyTheirOwnOrder() public {
        _expectOpenFails(REVERTS);
        _expectOpenFails(BURNS);
        _expectOpenFails(ONE_WORD);
        _expectOpenFails(WIDE);
        _expectOpenFails(WRITES);
    }

    function test_aBadModuleDoesNotStopTheBatch() public {
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_toyOrder(bob, BURNS, 0, 1 * USDT), bobSessionKey, 190, 0, 1);
        items[1] = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 600, 0), _signedData(TOY_MATCH, seq, 0, 0));
        _openExpectRejected(items, rs, 0, InstantVault.Refusal.ModuleFailed);
        assertEq(_openStake(alice), 1 * USDT, "module 1's trade opened");
        assertEq(_openStake(bob), 0);
    }

    /// The operator cannot make a module call fail by giving the batch too little gas.
    function test_revert_notEnoughGasForTheModule() public {
        InstantVault.Fill memory o = _fill(_toyOrder(alice, ALWAYS_WIN, 0, 1 * USDT), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _signedData(TOY_MATCH, seq, 0, 0);
        InstantVault.Fill[] memory items = _one(o);
        InstantVault.SignedReading[] memory rs = _one(r);
        vm.prank(operator);
        vm.expectRevert(InstantVault.NotEnoughGas.selector);
        vault.openTrades{gas: 180_000}(items, rs);
    }

    /// A module that always says won can pay only the trades opened under it, and only what the vault locked.
    function test_anAlwaysWinModuleIsBoundedByWhatWasLocked() public {
        Opened memory mine = _openOne(bob, bobSessionKey, 0, 10 * USDT, 190, 0, 0); // module 1, another player
        uint256 houseBefore = _poolFree();
        Opened memory c = _openUnder(ALWAYS_WIN, 0, 10 * USDT, bytes32(uint256(1)));
        assertEq(_poolFree(), houseBefore - 9 * USDT, "locked the liability");
        _settleToy(c, 0);
        assertEq(_balance(alice), 90 * USDT + 19 * USDT, "paid exactly stake x price");
        assertEq(_poolFree(), houseBefore - 9 * USDT, "the house lost only what it locked");
        assertEq(_poolLocked(), 9 * USDT, "bob's lock untouched");
        assertEq(vault.trades(mine.id), vault.hashTrade(mine.rec), "bob's trade untouched");
        assertEq(_balance(bob), 90 * USDT);
    }

    function test_decideFailuresRevertTheBatchButTrapNothing() public {
        Opened memory a = _openUnder(DECIDE_REVERTS, 0, 1 * USDT, bytes32(uint256(1)));
        _expectSettleToyRefused(a, InstantVault.Refusal.ModuleFailed, 0);
        Opened memory b = _openUnder(NEVER_DECIDES, 0, 1 * USDT, bytes32(uint256(1)));
        _expectSettleToyRefused(b, InstantVault.Refusal.NotDecided, 42);
        Opened memory c = _openUnder(VOID_NO_LABEL, 0, 1 * USDT, bytes32(uint256(500_000)));
        _expectSettleToyRefused(c, InstantVault.Refusal.ModuleFailed, 0);
        Opened memory d = _openUnder(REFUND_ABOVE_WHOLE, 0, 1 * USDT, bytes32(uint256(1_000_001)));
        _expectSettleToyRefused(d, InstantVault.Refusal.ModuleFailed, 0);
        Opened memory e = _openUnder(SHARE_ABOVE_WHOLE, 0, 1 * USDT, bytes32(uint256(1)));
        _expectSettleToyRefused(e, InstantVault.Refusal.ModuleFailed, 0);
        // The operator returns a, b and e; the player's exit returns c and d.
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](3);
        v[0] = InstantVault.VoidItem({id: a.id, trade: a.rec, reason: "module_broken"});
        v[1] = InstantVault.VoidItem({id: b.id, trade: b.rec, reason: "module_broken"});
        v[2] = InstantVault.VoidItem({id: e.id, trade: e.rec, reason: "module_broken"});
        vm.prank(operator);
        vault.voidTrades(v);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        uint256 before = usdt.balanceOf(alice);
        vm.prank(alice);
        vault.exit();
        assertEq(usdt.balanceOf(alice), before + 100 * USDT, "every stake back");
        // c and d keep their locks in the pool until released; then nothing is left locked.
        assertEq(_poolLocked(), 2 * 90 * CENT);
        InstantVault.TradeRef[] memory refs = new InstantVault.TradeRef[](2);
        refs[0] = InstantVault.TradeRef({id: c.id, trade: c.rec});
        refs[1] = InstantVault.TradeRef({id: d.id, trade: d.rec});
        vault.releaseStale(refs);
        assertEq(_poolLocked(), 0);
        assertEq(_poolTrades(EVENT), 0);
    }
}

/// @notice Module 1 on its own: the terms, the data, the proof, and its caps.
contract UpDownModuleTest is Test {
    UpDownModule updown = new UpDownModule(120, 10);
    bytes32 constant M = keccak256("m");

    function _r(uint64 s, int64 clock, int64 line) internal pure returns (Reading memory) {
        return Reading({marketId: M, seq: s, clock: clock, line: bytes32(uint256(int256(line)))});
    }

    function _one(Reading memory r) internal pure returns (Reading[] memory a) {
        a = new Reading[](1);
        a[0] = r;
    }

    function _two(Reading memory a0, Reading memory a1) internal pure returns (Reading[] memory a) {
        a = new Reading[](2);
        a[0] = a0;
        a[1] = a1;
    }

    function _open(uint8 side, bytes memory terms, Reading[] memory entry) internal view returns (bytes32, uint16) {
        return updown.open(M, side, terms, 190, entry, "");
    }

    function _decide(uint8 side, bytes32 st, Reading[] memory evidence) internal view returns (Outcome, bytes32, uint16) {
        (uint32 refund, uint32 share, bytes32 reason, uint16 code) = updown.decide(bytes32(0), address(0), M, side, st, 190, evidence, "");
        return (asOutcome(refund, share, reason, code), reason, code);
    }

    function test_openRefusals() public view {
        bytes memory ok = abi.encode(uint32(30), uint64(100), uint32(3), uint32(20));
        Reading[] memory e = _one(_r(100, 600, 5));
        (, uint16 code) = _open(2, ok, e);
        assertEq(code, updown.BAD_SIDE());
        (, code) = _open(0, hex"00", e);
        assertEq(code, updown.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint256(1) << 40, uint64(100), uint32(3), uint32(20)), e); // duration too wide
        assertEq(code, updown.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint32(0), uint64(100), uint32(3), uint32(20)), e); // zero duration
        assertEq(code, updown.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint32(30), uint64(100), uint32(3), uint32(121)), e);
        assertEq(code, updown.LATE_ABOVE_CAP());
        (, code) = _open(0, abi.encode(uint32(30), uint64(100), uint32(11), uint32(20)), e);
        assertEq(code, updown.LAG_ABOVE_CAP());
        (, code) = _open(0, ok, _two(_r(100, 600, 5), _r(101, 601, 5)));
        assertEq(code, updown.ENTRY_COUNT());
        (, code) = _open(0, ok, _one(_r(99, 600, 5)));
        assertEq(code, updown.ENTRY_OUT_OF_RANGE());
        (, code) = _open(0, ok, _one(_r(104, 600, 5)));
        assertEq(code, updown.ENTRY_OUT_OF_RANGE());
        Reading memory dirty = _r(100, 600, 5);
        dirty.line = bytes32(uint256(1) << 100); // not an int64
        (, code) = _open(0, ok, _one(dirty));
        assertEq(code, updown.BAD_LINE());
        (bytes32 st, uint16 none) = _open(0, ok, e);
        assertEq(none, 0);
        (int64 line, uint64 s, int64 settleAt, uint32 late) = updown.unpack(st);
        assertEq(line, 5);
        assertEq(s, 100);
        assertEq(settleAt, 630);
        assertEq(late, 20);
    }

    function test_decideRefusalsAndVoid() public view {
        bytes32 st = updown.pack(5, 100, 630, 3); // F1's 3 seconds
        (Outcome o, bytes32 reason, uint16 code) = _decide(0, st, _one(_r(101, 630, 9)));
        assertEq(code, updown.EVIDENCE_COUNT());
        (o, reason, code) = _decide(0, st, _two(_r(101, 629, 5), _r(103, 630, 9)));
        assertEq(code, updown.NOT_CONSECUTIVE());
        (o, reason, code) = _decide(0, st, _two(_r(type(uint64).max, 629, 5), _r(0, 630, 9)));
        assertEq(code, updown.NOT_CONSECUTIVE());
        (o, reason, code) = _decide(0, st, _two(_r(98, 629, 5), _r(99, 630, 9)));
        assertEq(code, updown.NOT_CONSECUTIVE());
        (o, reason, code) = _decide(0, st, _two(_r(101, 630, 5), _r(102, 631, 9)));
        assertEq(code, updown.NOT_FIRST_AT_OR_AFTER());
        (o, reason, code) = _decide(0, st, _two(_r(101, 629, 5), _r(102, 634, 9)));
        assertEq(uint8(o), uint8(Outcome.Void));
        assertEq(reason, updown.LATE_TICK());
        (o, reason, code) = _decide(0, st, _two(_r(101, 629, 5), _r(102, 633, 9)));
        assertEq(uint8(o), uint8(Outcome.Won));
        assertEq(code, 0);
    }

    function testFuzz_packRoundTrips(int64 line, uint64 s, int64 settleAt, uint32 late) public view {
        (int64 l, uint64 q, int64 a, uint32 t) = updown.unpack(updown.pack(line, s, settleAt, late));
        assertEq(l, line);
        assertEq(q, s);
        assertEq(a, settleAt);
        assertEq(t, late);
    }

    function testFuzz_lineRoundTrips(int64 line) public view {
        (bool ok, int64 back) = updown.readLine(updown.encodeLine(line));
        assertTrue(ok);
        assertEq(back, line);
    }

    function testFuzz_termsRoundTrip(uint32 duration, uint64 quotedSeq, uint32 lag, uint32 late) public view {
        (bool ok, uint32 a, uint64 b, uint32 c, uint32 d) =
            updown.readTerms(updown.encodeTerms(duration, quotedSeq, lag, late));
        assertTrue(ok);
        assertEq(a, duration);
        assertEq(b, quotedSeq);
        assertEq(c, lag);
        assertEq(d, late);
    }
}

/// @notice Each game's timing travels in the order: Dota signs 20 seconds of lateness, F1 signs 3.
contract PerGameTimingTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function _openWithLate(uint32 late) internal returns (Opened memory c) {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 15);
        it.terms = _terms(15, seq, LAG, late);
        InstantVault.Fill memory o = _fill(it, aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory entry = _reading(MARKET, seq, 600, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(entry));
        seq += 1;
        c = _opened(vault.hashOrder(it), _record(o, entry.reading, 0));
    }

    function test_f1TradeIsVoidFourSecondsLate() public {
        Opened memory c = _openWithLate(3);
        uint256 before = _balance(alice);
        _settleAt(c, 5, 614, 619); // 4 s past 615
        assertEq(_balance(alice), before + 1 * USDT, "returned whole");
    }

    function test_f1TradeSettlesThreeSecondsLate() public {
        Opened memory c = _openWithLate(3);
        uint256 before = _balance(alice);
        _settleAt(c, 5, 614, 618);
        assertEq(_balance(alice), before + 190 * CENT, "won");
    }

    function test_dotaTradeSettlesTwentySecondsLate() public {
        Opened memory c = _openWithLate(20);
        uint256 before = _balance(alice);
        _settleAt(c, 5, 614, 635);
        assertEq(_balance(alice), before + 190 * CENT, "won");
    }

    function test_aPlayerCannotSignPastTheModuleCap() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 15);
        it.terms = _terms(15, seq, LAG, 121);
        _openExpectRejected(
            _one(_fill(it, aliceSessionKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            updown.LATE_ABOVE_CAP()
        );
    }
}
