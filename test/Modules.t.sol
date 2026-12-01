// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {UpDownVault} from "../src/UpDownVault.sol";
import {Reading, Outcome} from "../src/RuleModule.sol";
import {LineModule} from "../src/modules/LineModule.sol";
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

/// @notice Helpers for opening and settling calls under any module.
abstract contract ModuleBase is Base {
    bytes32 internal constant TOY_MATCH = keccak256("toy:1");

    function _toyIntent(address account, uint32 module, uint8 pick, uint256 stake)
        internal
        returns (UpDownVault.CallIntent memory)
    {
        return UpDownVault.CallIntent({
            account: account,
            module: module,
            matchId: TOY_MATCH,
            pick: pick,
            stake: stake,
            minPriceX100: 101,
            maxFeeBps: 500,
            terms: "",
            nonce: ++intentNonce,
            deadline: uint64(block.timestamp + 60)
        });
    }

    /// Opens a call under `module` on one entry reading of the toy market. `state` is what that module returns.
    function _openUnder(uint32 module, uint8 pick, uint256 stake, bytes32 state) internal returns (Opened memory c) {
        UpDownVault.CallIntent memory it = _toyIntent(alice, module, pick, stake);
        UpDownVault.OpenItem memory o = _item(it, aliceDeviceKey, 190, 0, 0);
        UpDownVault.SignedReading memory r = _signedData(TOY_MATCH, seq++, 0, bytes32(0));
        vm.prank(operator);
        vault.openCalls(_one(o), _one(r));
        (,,, uint32 epoch,,,) = vault.accounts(alice);
        c.id = vault.hashIntent(it);
        c.rec = UpDownVault.CallRecord({
            account: alice,
            module: module,
            matchId: TOY_MATCH,
            pick: pick,
            stakeUnits: uint64(stake / CENT),
            priceX100: 190,
            feeBps: 0,
            epoch: epoch,
            state: state
        });
        assertEq(vault.calls(c.id), vault.hashCall(c.rec), "opened as expected");
    }

    function _signedData(bytes32 m, uint64 s, int64 clock, bytes32 data)
        internal
        view
        returns (UpDownVault.SignedReading memory)
    {
        Reading memory r = Reading({matchId: m, seq: s, clock: clock, data: data});
        return UpDownVault.SignedReading({reading: r, signature: _sign(oracleKey, vault.hashReading(r))});
    }

    /// Settles a toy-market call on one evidence reading carrying `data`.
    function _settleToy(Opened memory c, bytes32 data) internal {
        UpDownVault.SignedReading memory r = _signedData(TOY_MATCH, seq++, 1, data);
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: c.id, call: c.rec, evidence: _idx(0)});
        vm.prank(operator);
        vault.settleCalls(items, _one(r));
    }

    function _expectSettleToyRefused(Opened memory c, UpDownVault.Refusal why, uint16 code) internal {
        UpDownVault.SignedReading memory r = _signedData(TOY_MATCH, seq++, 1, bytes32(0));
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: c.id, call: c.rec, evidence: _idx(0)});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(UpDownVault.SettleRefused.selector, 0, why, code));
        vault.settleCalls(items, _one(r));
    }
}

/// @notice Adding, closing and reopening modules: admin only, behind the key-change delay, never replaced.
contract RegistryTest is ModuleBase {
    ToyModule toy;

    function setUp() public override {
        super.setUp();
        toy = new ToyModule();
        _authoriseDefaults();
        _fill(alice, aliceDevice, 100 * USDT);
    }

    function _propose(uint32 id, address impl) internal {
        vm.prank(admin);
        vault.proposeModule(id, impl);
    }

    function test_proposeThenAddAfterTheDelay() public {
        uint256 t = vm.getBlockTimestamp();
        vm.expectEmit(true, false, false, true, address(vault));
        emit UpDownVault.ModuleProposed(2, address(toy), address(toy).codehash, uint64(t + 24 hours));
        _propose(2, address(toy));
        vm.warp(t + 24 hours - 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(UpDownVault.ModuleNotReady.selector, uint64(t + 24 hours)));
        vault.addModule(2);
        vm.warp(t + 24 hours);
        vm.expectEmit(true, false, false, true, address(vault));
        emit UpDownVault.ModuleAdded(2, address(toy), address(toy).codehash);
        vm.prank(admin);
        vault.addModule(2);
        (address impl, bytes32 codehash, bool open) = vault.modules(2);
        assertEq(impl, address(toy));
        assertEq(codehash, address(toy).codehash);
        assertTrue(open);
        // And it takes calls.
        Opened memory c = _openUnder(2, 0, 1 * USDT, toy.STATE());
        _settleToy(c, bytes32(uint256(0))); // won
        assertEq(_float(alice), 99 * USDT + 190 * CENT);
    }

    function test_revert_onlyAdminProposesAddsCancels() public {
        address[3] memory who = [operator, guardian, makeAddr("anyone")];
        for (uint256 k; k < 3; ++k) {
            vm.startPrank(who[k]);
            vm.expectRevert(UpDownVault.NotAdmin.selector);
            vault.proposeModule(2, address(toy));
            vm.expectRevert(UpDownVault.NotAdmin.selector);
            vault.addModule(2);
            vm.expectRevert(UpDownVault.NotAdmin.selector);
            vault.cancelModule(2);
            vm.expectRevert(UpDownVault.NotAdmin.selector);
            vault.reopenModule(1);
            vm.stopPrank();
        }
    }

    function test_revert_badProposals() public {
        vm.startPrank(admin);
        vm.expectRevert(UpDownVault.ModuleExists.selector);
        vault.proposeModule(0, address(toy)); // id 0 is never a module
        vm.expectRevert(UpDownVault.ModuleExists.selector);
        vault.proposeModule(1, address(toy)); // module 1 is taken, and never replaced
        vm.expectRevert(UpDownVault.BadModule.selector);
        vault.proposeModule(2, makeAddr("no code"));
        vm.stopPrank();
    }

    function test_idsAreNeverReused() public {
        _propose(2, address(toy));
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vault.addModule(2);
        address another = address(new ToyModule());
        vm.prank(admin);
        vm.expectRevert(UpDownVault.ModuleExists.selector);
        vault.proposeModule(2, another);
    }

    function test_cancel() public {
        _propose(2, address(toy));
        vm.expectEmit(true, false, false, false, address(vault));
        emit UpDownVault.ModuleProposalCancelled(2);
        vm.prank(admin);
        vault.cancelModule(2);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.NoPendingModule.selector);
        vault.addModule(2);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.NoPendingModule.selector);
        vault.cancelModule(2);
    }

    /// The code that takes effect is the code that was announced.
    function test_revert_codeChangedBetweenProposalAndAdd() public {
        _propose(2, address(toy));
        vm.etch(address(toy), address(new AlwaysWinModule()).code);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.BadModule.selector);
        vault.addModule(2);
    }

    function test_closeByAdminOrGuardianStopsNewCallsOnly() public {
        Opened memory c = _openOne(alice, aliceDeviceKey, 0, 1 * USDT, 190, 0, 0);
        vm.expectEmit(true, true, false, false, address(vault));
        emit UpDownVault.ModuleClosed(LINE, guardian);
        vm.prank(guardian);
        vault.closeModule(LINE);
        // No new call under it.
        _openExpectRejected(
            _one(_item(_intent(alice, 0, 1 * USDT, 30), aliceDeviceKey, 190, 0, 0)),
            _one(_reading(MATCH, seq, 600, 0)),
            0,
            UpDownVault.Refusal.ModuleClosed
        );
        // The open call still settles.
        _settleOne(c, 1);
        assertEq(vault.calls(c.id), bytes32(uint256(1)));
    }

    function test_revert_close() public {
        vm.prank(operator);
        vm.expectRevert(UpDownVault.NotAllowed.selector);
        vault.closeModule(LINE);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.UnknownModuleId.selector);
        vault.closeModule(9);
        vm.prank(admin);
        vault.closeModule(LINE);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.ModuleNotOpen.selector);
        vault.closeModule(LINE);
    }

    /// A close (by the guardian, perhaps by mistake) is undone by the admin at once, as `unpause` undoes `pause`.
    function test_adminReopensAtOnce() public {
        vm.prank(admin);
        vm.expectRevert(UpDownVault.ModuleNotClosed.selector);
        vault.reopenModule(LINE);
        vm.prank(guardian);
        vault.closeModule(LINE);
        vm.expectEmit(true, false, false, false, address(vault));
        emit UpDownVault.ModuleReopened(LINE);
        vm.prank(admin);
        vault.reopenModule(LINE);
        (,, bool open) = vault.modules(LINE);
        assertTrue(open);
        _openOne(alice, aliceDeviceKey, 0, 1 * USDT, 190, 0, 0);
    }

    function test_revert_reopen() public {
        vm.startPrank(admin);
        vm.expectRevert(UpDownVault.UnknownModuleId.selector);
        vault.reopenModule(9);
        vm.stopPrank();
        vm.prank(guardian);
        vault.closeModule(LINE);
        vm.prank(guardian);
        vm.expectRevert(UpDownVault.NotAdmin.selector);
        vault.reopenModule(LINE); // the guardian can only stop, never start
    }

    function test_revert_reopenWithChangedCode() public {
        vm.prank(admin);
        vault.closeModule(LINE);
        vm.etch(address(line), address(new AlwaysWinModule()).code);
        vm.prank(admin);
        vm.expectRevert(UpDownVault.BadModule.selector);
        vault.reopenModule(LINE);
    }

    /// A module whose code is not what was registered decides nothing: no new call, no settle.
    function test_changedCodeIsRefusedAtUse() public {
        Opened memory c = _openOne(alice, aliceDeviceKey, 0, 1 * USDT, 190, 0, 0);
        vm.etch(address(line), address(new AlwaysWinModule()).code);
        _openExpectRejected(
            _one(_item(_intent(alice, 0, 1 * USDT, 30), aliceDeviceKey, 190, 0, 0)),
            _one(_reading(MATCH, seq, 600, 0)),
            0,
            UpDownVault.Refusal.ModuleCodeChanged
        );
        UpDownVault.SignedReading[] memory rs = _two(_reading(MATCH, seq, 629, 0), _reading(MATCH, seq + 1, 630, 1));
        UpDownVault.SettleItem[] memory items = _settleItem(c);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(UpDownVault.SettleRefused.selector, 0, UpDownVault.Refusal.ModuleCodeChanged, 0)
        );
        vault.settleCalls(items, rs);
        // The money is never trapped: the operator can return it.
        UpDownVault.VoidItem[] memory v = new UpDownVault.VoidItem[](1);
        v[0] = UpDownVault.VoidItem({id: c.id, call: c.rec, label: "module_changed"});
        vm.prank(operator);
        vault.voidCalls(v);
        assertEq(_float(alice), 100 * USDT);
    }

    function test_revert_unknownModuleInIntent() public {
        UpDownVault.CallIntent memory it = _toyIntent(alice, 7, 0, 1 * USDT);
        _openExpectRejected(
            _one(_item(it, aliceDeviceKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            UpDownVault.Refusal.UnknownModule
        );
    }

    function test_revert_badModuleAtDeploy() public {
        address[] memory m = new address[](1);
        m[0] = makeAddr("no code");
        vm.expectRevert(UpDownVault.BadModule.selector);
        new UpDownVault(_config(), m);
    }
}

/// @notice A call belongs to the module its player signed for, and two modules run side by side.
contract ScopeTest is ModuleBase {
    ToyModule toy;

    function _modules() internal override returns (address[] memory m) {
        toy = new ToyModule();
        m = new address[](2);
        m[0] = address(line);
        m[1] = address(toy);
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _fill(alice, aliceDevice, 100 * USDT);
        _fill(bob, bobDevice, 100 * USDT);
    }

    function test_anIntentCannotBeMovedToAnotherModule() public {
        UpDownVault.OpenItem memory o = _item(_intent(alice, 0, 1 * USDT, 30), aliceDeviceKey, 190, 0, 0);
        o.intent.module = 2; // signed for module 1
        _openExpectRejected(_one(o), _one(_reading(MATCH, seq, 600, 0)), 0, UpDownVault.Refusal.NoPermission);
    }

    function test_aCallCannotBeDecidedByAnotherModule() public {
        Opened memory c = _openOne(alice, aliceDeviceKey, 0, 1 * USDT, 190, 0, 0);
        c.rec.module = 2;
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: c.id, call: c.rec, evidence: _idx(0)});
        UpDownVault.SignedReading memory r = _reading(MATCH, seq, 630, 0);
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(UpDownVault.SettleRefused.selector, 0, UpDownVault.Refusal.UnknownCall, 0)
        );
        vault.settleCalls(items, _one(r));
    }

    function test_evidenceFromAnotherMarketIsRefused() public {
        Opened memory c = _openUnder(2, 0, 1 * USDT, toy.STATE());
        UpDownVault.SignedReading memory r = _reading(MATCH, seq, 1, 0); // module 1's market, not the toy's
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: c.id, call: c.rec, evidence: _idx(0)});
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(UpDownVault.SettleRefused.selector, 0, UpDownVault.Refusal.WrongMatch, 0)
        );
        vault.settleCalls(items, _one(r));
    }

    function test_twoModulesInOneBatch() public {
        UpDownVault.OpenItem[] memory items = new UpDownVault.OpenItem[](2);
        items[0] = _item(_intent(alice, 0, 2 * USDT, 30), aliceDeviceKey, 190, 0, 0);
        items[1] = _item(_toyIntent(bob, 2, 3, 3 * USDT), bobDeviceKey, 190, 0, 1);
        UpDownVault.SignedReading[] memory rs = _two(_reading(MATCH, seq, 600, 0), _signedData(TOY_MATCH, seq, 0, 0));
        vm.prank(operator);
        vault.openCalls(items, rs);
        assertEq(_openStake(alice), 2 * USDT);
        assertEq(_openStake(bob), 3 * USDT);
    }

    function test_everyToyOutcomeMovesTheRightMoney() public {
        uint256 houseBefore = _houseFree();
        Opened memory w = _openUnder(2, 0, 1 * USDT, toy.STATE());
        _settleToy(w, bytes32(uint256(0))); // won: 1.90
        Opened memory l = _openUnder(2, 1, 1 * USDT, toy.STATE());
        _settleToy(l, bytes32(uint256(1))); // lost
        Opened memory lv = _openUnder(2, 2, 1 * USDT, toy.STATE());
        _settleToy(lv, bytes32(uint256(2))); // level
        Opened memory v = _openUnder(2, 3, 1 * USDT, toy.STATE());
        vm.expectEmit(true, true, false, true, address(vault));
        emit UpDownVault.CallVoided(v.id, alice, toy.TOY_VOID(), 1 * USDT);
        _settleToy(v, bytes32(uint256(3))); // void, proven by the module
        // +0.90 on the win, -1 on the loss, nothing on level and void.
        assertEq(_float(alice), 100 * USDT - 10 * CENT);
        assertEq(_houseFree(), houseBefore + 10 * CENT);
        assertEq(_houseLocked(), 0);
    }

    function test_toyRefusalsCarryTheModuleCode() public {
        _openExpectRejected(
            _one(_item(_toyIntent(alice, 2, 4, 1 * USDT), aliceDeviceKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            UpDownVault.Refusal.ModuleRefused,
            1
        );
    }
}

/// @notice Modules that misbehave. Each refuses its own call and touches nothing else, and no call under one is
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
    uint32 constant VOID_NO_LABEL = 10;
    uint32 constant OUTCOME_OUT_OF_RANGE = 11;

    function _modules() internal override returns (address[] memory m) {
        m = new address[](11);
        m[0] = address(line);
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
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _fill(alice, aliceDevice, 100 * USDT);
        _fill(bob, bobDevice, 100 * USDT);
    }

    function _expectOpenFails(uint32 module) internal {
        uint256 houseBefore = _houseFree();
        _openExpectRejected(
            _one(_item(_toyIntent(alice, module, 0, 1 * USDT), aliceDeviceKey, 190, 0, 0)),
            _one(_signedData(TOY_MATCH, seq, 0, 0)),
            0,
            UpDownVault.Refusal.ModuleFailed
        );
        assertEq(_houseFree(), houseBefore);
    }

    function test_openFailuresRefuseOnlyTheirOwnCall() public {
        _expectOpenFails(REVERTS);
        _expectOpenFails(BURNS);
        _expectOpenFails(ONE_WORD);
        _expectOpenFails(WIDE);
        _expectOpenFails(WRITES);
    }

    function test_aBadModuleDoesNotStopTheBatch() public {
        UpDownVault.OpenItem[] memory items = new UpDownVault.OpenItem[](2);
        items[0] = _item(_toyIntent(bob, BURNS, 0, 1 * USDT), bobDeviceKey, 190, 0, 1);
        items[1] = _item(_intent(alice, 0, 1 * USDT, 30), aliceDeviceKey, 190, 0, 0);
        UpDownVault.SignedReading[] memory rs = _two(_reading(MATCH, seq, 600, 0), _signedData(TOY_MATCH, seq, 0, 0));
        _openExpectRejected(items, rs, 0, UpDownVault.Refusal.ModuleFailed);
        assertEq(_openStake(alice), 1 * USDT, "module 1's call opened");
        assertEq(_openStake(bob), 0);
    }

    /// The operator cannot make a module call fail by giving the batch too little gas.
    function test_revert_notEnoughGasForTheModule() public {
        UpDownVault.OpenItem memory o = _item(_toyIntent(alice, ALWAYS_WIN, 0, 1 * USDT), aliceDeviceKey, 190, 0, 0);
        UpDownVault.SignedReading memory r = _signedData(TOY_MATCH, seq, 0, 0);
        UpDownVault.OpenItem[] memory items = _one(o);
        UpDownVault.SignedReading[] memory rs = _one(r);
        vm.prank(operator);
        vm.expectRevert(UpDownVault.NotEnoughGas.selector);
        vault.openCalls{gas: 180_000}(items, rs);
    }

    /// A module that always says won can pay only the calls opened under it, and only what the vault locked.
    function test_anAlwaysWinModuleIsBoundedByWhatWasLocked() public {
        Opened memory mine = _openOne(bob, bobDeviceKey, 0, 10 * USDT, 190, 0, 0); // module 1, another player
        uint256 houseBefore = _houseFree();
        Opened memory c = _openUnder(ALWAYS_WIN, 0, 10 * USDT, bytes32(uint256(1)));
        assertEq(_houseFree(), houseBefore - 9 * USDT, "locked the liability");
        _settleToy(c, 0);
        assertEq(_float(alice), 90 * USDT + 19 * USDT, "paid exactly stake x price");
        assertEq(_houseFree(), houseBefore - 9 * USDT, "the house lost only what it locked");
        assertEq(_houseLocked(), 9 * USDT, "bob's lock untouched");
        assertEq(vault.calls(mine.id), vault.hashCall(mine.rec), "bob's call untouched");
        assertEq(_float(bob), 90 * USDT);
    }

    function test_decideFailuresRevertTheBatchButTrapNothing() public {
        Opened memory a = _openUnder(DECIDE_REVERTS, 0, 1 * USDT, bytes32(uint256(1)));
        _expectSettleToyRefused(a, UpDownVault.Refusal.ModuleFailed, 0);
        Opened memory b = _openUnder(NEVER_DECIDES, 0, 1 * USDT, bytes32(uint256(1)));
        _expectSettleToyRefused(b, UpDownVault.Refusal.NotDecided, 42);
        Opened memory c = _openUnder(VOID_NO_LABEL, 0, 1 * USDT, bytes32(uint256(4)));
        _expectSettleToyRefused(c, UpDownVault.Refusal.ModuleFailed, 0);
        Opened memory d = _openUnder(OUTCOME_OUT_OF_RANGE, 0, 1 * USDT, bytes32(uint256(9)));
        _expectSettleToyRefused(d, UpDownVault.Refusal.ModuleFailed, 0);
        // The operator returns a and b; the player's exit returns c and d.
        UpDownVault.VoidItem[] memory v = new UpDownVault.VoidItem[](2);
        v[0] = UpDownVault.VoidItem({id: a.id, call: a.rec, label: "module_broken"});
        v[1] = UpDownVault.VoidItem({id: b.id, call: b.rec, label: "module_broken"});
        vm.prank(operator);
        vault.voidCalls(v);
        vm.warp(vm.getBlockTimestamp() + 6 hours);
        uint256 before = usdt.balanceOf(alice);
        vm.prank(alice);
        vault.exit();
        assertEq(usdt.balanceOf(alice), before + 100 * USDT, "every stake back");
        assertEq(_houseLocked(), 0);
    }
}

/// @notice Module 1 on its own: the terms, the data, the proof, and its caps.
contract LineModuleTest is Test {
    LineModule line = new LineModule(120, 10);
    bytes32 constant M = keccak256("m");

    function _r(uint64 s, int64 clock, int64 lead) internal pure returns (Reading memory) {
        return Reading({matchId: M, seq: s, clock: clock, data: bytes32(uint256(int256(lead)))});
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

    function _open(uint8 pick, bytes memory terms, Reading[] memory entry) internal view returns (bytes32, uint16) {
        return line.open(M, pick, terms, entry);
    }

    function test_openRefusals() public view {
        bytes memory ok = abi.encode(uint32(30), uint64(100), uint32(3), uint32(20));
        Reading[] memory e = _one(_r(100, 600, 5));
        (, uint16 code) = _open(2, ok, e);
        assertEq(code, line.BAD_PICK());
        (, code) = _open(0, hex"00", e);
        assertEq(code, line.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint256(1) << 40, uint64(100), uint32(3), uint32(20)), e); // length too wide
        assertEq(code, line.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint32(0), uint64(100), uint32(3), uint32(20)), e); // zero length
        assertEq(code, line.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint32(30), uint64(100), uint32(3), uint32(121)), e);
        assertEq(code, line.LATE_ABOVE_CAP());
        (, code) = _open(0, abi.encode(uint32(30), uint64(100), uint32(11), uint32(20)), e);
        assertEq(code, line.LAG_ABOVE_CAP());
        (, code) = _open(0, ok, _two(_r(100, 600, 5), _r(101, 601, 5)));
        assertEq(code, line.ENTRY_COUNT());
        (, code) = _open(0, ok, _one(_r(99, 600, 5)));
        assertEq(code, line.ENTRY_OUT_OF_RANGE());
        (, code) = _open(0, ok, _one(_r(104, 600, 5)));
        assertEq(code, line.ENTRY_OUT_OF_RANGE());
        Reading memory dirty = _r(100, 600, 5);
        dirty.data = bytes32(uint256(1) << 100); // not an int64
        (, code) = _open(0, ok, _one(dirty));
        assertEq(code, line.BAD_DATA());
        (bytes32 st, uint16 none) = _open(0, ok, e);
        assertEq(none, 0);
        (int64 lead, uint64 s, int64 settleAt, uint32 late) = line.unpack(st);
        assertEq(lead, 5);
        assertEq(s, 100);
        assertEq(settleAt, 630);
        assertEq(late, 20);
    }

    function test_decideRefusalsAndVoid() public view {
        bytes32 st = line.pack(5, 100, 630, 3); // F1's 3 seconds
        (Outcome o, bytes32 label, uint16 code) = line.decide(M, 0, st, _one(_r(101, 630, 9)));
        assertEq(code, line.EVIDENCE_COUNT());
        (o, label, code) = line.decide(M, 0, st, _two(_r(101, 629, 5), _r(103, 630, 9)));
        assertEq(code, line.NOT_CONSECUTIVE());
        (o, label, code) = line.decide(M, 0, st, _two(_r(type(uint64).max, 629, 5), _r(0, 630, 9)));
        assertEq(code, line.NOT_CONSECUTIVE());
        (o, label, code) = line.decide(M, 0, st, _two(_r(98, 629, 5), _r(99, 630, 9)));
        assertEq(code, line.NOT_CONSECUTIVE());
        (o, label, code) = line.decide(M, 0, st, _two(_r(101, 630, 5), _r(102, 631, 9)));
        assertEq(code, line.NOT_FIRST_AT_OR_AFTER());
        (o, label, code) = line.decide(M, 0, st, _two(_r(101, 629, 5), _r(102, 634, 9)));
        assertEq(uint8(o), uint8(Outcome.Void));
        assertEq(label, line.LATE_TICK());
        (o, label, code) = line.decide(M, 0, st, _two(_r(101, 629, 5), _r(102, 633, 9)));
        assertEq(uint8(o), uint8(Outcome.Won));
        assertEq(code, 0);
    }

    function testFuzz_packRoundTrips(int64 lead, uint64 s, int64 settleAt, uint32 late) public view {
        (int64 l, uint64 q, int64 a, uint32 t) = line.unpack(line.pack(lead, s, settleAt, late));
        assertEq(l, lead);
        assertEq(q, s);
        assertEq(a, settleAt);
        assertEq(t, late);
    }

    function testFuzz_leadRoundTrips(int64 lead) public view {
        (bool ok, int64 back) = line.readLead(line.encodeLead(lead));
        assertTrue(ok);
        assertEq(back, lead);
    }

    function testFuzz_termsRoundTrip(uint32 length, uint64 seen, uint32 lag, uint32 late) public view {
        (bool ok, uint32 a, uint64 b, uint32 c, uint32 d) = line.readTerms(line.encodeTerms(length, seen, lag, late));
        assertTrue(ok);
        assertEq(a, length);
        assertEq(b, seen);
        assertEq(c, lag);
        assertEq(d, late);
    }
}

/// @notice Each game's timing travels in the intent: Dota signs 20 seconds of lateness, F1 signs 3.
contract PerGameTimingTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _fill(alice, aliceDevice, 100 * USDT);
    }

    function _openWithLate(uint32 late) internal returns (Opened memory c) {
        UpDownVault.CallIntent memory it = _intent(alice, 0, 1 * USDT, 15);
        it.terms = _terms(15, seq, LAG, late);
        UpDownVault.OpenItem memory o = _item(it, aliceDeviceKey, 190, 0, 0);
        UpDownVault.SignedReading memory entry = _reading(MATCH, seq, 600, 0);
        vm.prank(operator);
        vault.openCalls(_one(o), _one(entry));
        seq += 1;
        c = _opened(vault.hashIntent(it), _record(o, entry.reading, 0));
    }

    function test_f1CallIsVoidFourSecondsLate() public {
        Opened memory c = _openWithLate(3);
        uint256 before = _float(alice);
        _settleAt(c, 5, 614, 619); // 4 s past 615
        assertEq(_float(alice), before + 1 * USDT, "returned whole");
    }

    function test_f1CallSettlesThreeSecondsLate() public {
        Opened memory c = _openWithLate(3);
        uint256 before = _float(alice);
        _settleAt(c, 5, 614, 618);
        assertEq(_float(alice), before + 190 * CENT, "won");
    }

    function test_dotaCallSettlesTwentySecondsLate() public {
        Opened memory c = _openWithLate(20);
        uint256 before = _float(alice);
        _settleAt(c, 5, 614, 635);
        assertEq(_float(alice), before + 190 * CENT, "won");
    }

    function test_aPlayerCannotSignPastTheModuleCap() public {
        UpDownVault.CallIntent memory it = _intent(alice, 0, 1 * USDT, 15);
        it.terms = _terms(15, seq, LAG, 121);
        _openExpectRejected(
            _one(_item(it, aliceDeviceKey, 190, 0, 0)),
            _one(_reading(MATCH, seq, 600, 0)),
            0,
            UpDownVault.Refusal.ModuleRefused,
            line.LATE_ABOVE_CAP()
        );
    }
}
