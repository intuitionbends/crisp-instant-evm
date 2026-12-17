// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";

/// @notice Replacing the operator, oracle, guardian and allocator keys: admin only, announced, and possible only
///         after `keyChangeDelay` (24 hours, the recommended value, in these tests).
contract KeyRotationTest is Base {
    uint8 constant OPERATOR = uint8(InstantVault.Role.Operator);

    address newOperator = makeAddr("newOperator");
    address newGuardian = makeAddr("newGuardian");
    address newAllocator = makeAddr("newAllocator");
    uint256 newOracleKey;
    address newOracle;

    function setUp() public override {
        super.setUp();
        (newOracle, newOracleKey) = makeAddrAndKey("newOracle");
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function _propose(InstantVault.Role role, address key) internal {
        vm.prank(admin);
        vault.proposeKey(role, key);
    }

    function _execute(InstantVault.Role role) internal {
        vm.prank(admin);
        vault.executeKey(role);
    }

    // ------------------------------------------------------------------------------------------ the delay

    function test_proposalIsAnnouncedWithItsTime() public {
        uint64 eta = uint64(vm.getBlockTimestamp() + 24 hours);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.KeyChangeProposed(InstantVault.Role.Operator, operator, newOperator, eta);
        _propose(InstantVault.Role.Operator, newOperator);
        (address key, uint64 when) = vault.pendingKeys(InstantVault.Role.Operator);
        assertEq(key, newOperator);
        assertEq(when, eta);
        assertEq(vault.operator(), operator, "nothing changes on proposal");
    }

    function test_cannotTakeEffectBeforeTheDelay() public {
        uint256 t = vm.getBlockTimestamp();
        _propose(InstantVault.Role.Operator, newOperator);
        vm.warp(t + 24 hours - 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.KeyChangeNotReady.selector, uint64(t + 24 hours)));
        vault.executeKey(InstantVault.Role.Operator);
        vm.warp(t + 24 hours);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.KeyChanged(InstantVault.Role.Operator, operator, newOperator);
        _execute(InstantVault.Role.Operator);
        assertEq(vault.operator(), newOperator);
        (address key,) = vault.pendingKeys(InstantVault.Role.Operator);
        assertEq(key, address(0), "the proposal is used up");
    }

    function test_aNewProposalRestartsTheDelay() public {
        uint256 t = vm.getBlockTimestamp();
        _propose(InstantVault.Role.Operator, newOperator);
        vm.warp(t + 12 hours);
        address other = makeAddr("otherOperator");
        _propose(InstantVault.Role.Operator, other);
        vm.warp(t + 24 hours); // the first proposal's time, not the second's
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.KeyChangeNotReady.selector, uint64(t + 36 hours)));
        vault.executeKey(InstantVault.Role.Operator);
        vm.warp(t + 36 hours);
        _execute(InstantVault.Role.Operator);
        assertEq(vault.operator(), other);
    }

    function test_cancel() public {
        _propose(InstantVault.Role.Guardian, newGuardian);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.KeyChangeCancelled(InstantVault.Role.Guardian, newGuardian);
        vm.prank(admin);
        vault.cancelKey(InstantVault.Role.Guardian);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(admin);
        vm.expectRevert(InstantVault.NoPendingKey.selector);
        vault.executeKey(InstantVault.Role.Guardian);
        vm.prank(admin);
        vm.expectRevert(InstantVault.NoPendingKey.selector);
        vault.cancelKey(InstantVault.Role.Guardian);
        assertEq(vault.guardian(), guardian);
    }

    // ------------------------------------------------------------------------------------- each role moves

    function test_operatorMoves() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        _propose(InstantVault.Role.Operator, newOperator);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Operator);

        vm.prank(operator);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.deposit(alice, aliceSession, 1);

        // The new operator settles a trade the old one opened, and can withdraw to the owner.
        operator = newOperator;
        _settleOne(c, 1);
        assertEq(_balance(alice), 90 * USDT + 19 * USDT);
        vm.prank(newOperator);
        vault.withdraw(alice, 1);
    }

    function test_oracleMoves() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        _propose(InstantVault.Role.Oracle, newOracle);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Oracle);

        // Readings from the old oracle are no longer accepted.
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 9));
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        vault.settleTrades(items, rs);

        // The new oracle's readings settle the trade opened on the old oracle's reading.
        oracleKey = newOracleKey;
        _settleOne(c, 9);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }

    function test_guardianMoves() public {
        _propose(InstantVault.Role.Guardian, newGuardian);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Guardian);
        vm.prank(guardian);
        vm.expectRevert(InstantVault.NotGuardian.selector);
        vault.pause();
        vm.prank(newGuardian);
        vault.pause();
        (,,, bool paused) = vault.state();
        assertTrue(paused);
    }

    /// The allocator moves like the other keys: announced, after the delay, and the old key loses every power over
    /// the pools at that moment.
    function test_allocatorMoves() public {
        uint256 t = vm.getBlockTimestamp();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.KeyChangeProposed(InstantVault.Role.Allocator, allocator, newAllocator, uint64(t + 24 hours));
        _propose(InstantVault.Role.Allocator, newAllocator);
        vm.warp(t + 24 hours - 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.KeyChangeNotReady.selector, uint64(t + 24 hours)));
        vault.executeKey(InstantVault.Role.Allocator);
        // Until then the old key still acts.
        vm.prank(allocator);
        vault.openPool(OTHER_EVENT, 10 * USDT);
        vm.warp(t + 24 hours);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.KeyChanged(InstantVault.Role.Allocator, allocator, newAllocator);
        _execute(InstantVault.Role.Allocator);
        assertEq(vault.allocator(), newAllocator);
        vm.startPrank(allocator);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.fundPool(OTHER_EVENT, 1 * USDT);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.sweepPool(OTHER_EVENT, 1 * USDT);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.closePool(OTHER_EVENT);
        vm.expectRevert(InstantVault.NotAllocator.selector);
        vault.openPool(bytes32(uint256(1003)), 0);
        vm.stopPrank();
        vm.prank(newAllocator);
        vault.closePool(OTHER_EVENT);
        assertFalse(_poolOpen(OTHER_EVENT));
    }

    /// Trades open in a pool stand across an allocator rotation and settle in it as before.
    function test_openTradesStandAcrossAnAllocatorRotation() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _propose(InstantVault.Role.Allocator, newAllocator);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Allocator);
        _settleOne(c, 9);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
        assertEq(_poolLocked(), 0);
    }

    /// A stolen guardian key re-pausing the vault is ended by rotating the guardian.
    function test_aStolenGuardianIsRotatedOut() public {
        uint256 t = vm.getBlockTimestamp();
        vm.prank(guardian);
        vault.pause();
        _propose(InstantVault.Role.Guardian, newGuardian);
        for (uint256 d = 1; d <= 2; ++d) {
            vm.prank(admin);
            vault.unpause();
            vm.prank(guardian); // the thief pauses again
            vault.pause();
            vm.warp(t + d * 12 hours);
        }
        _execute(InstantVault.Role.Guardian);
        vm.prank(admin);
        vault.unpause();
        vm.prank(guardian);
        vm.expectRevert(InstantVault.NotGuardian.selector);
        vault.pause();
    }

    function test_rotationWorksWhilePaused() public {
        vm.prank(guardian);
        vault.pause();
        _propose(InstantVault.Role.Operator, newOperator);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Operator);
        assertEq(vault.operator(), newOperator);
    }

    function test_rotationDoesNotResetTheExitClock() public {
        uint256 t = vm.getBlockTimestamp();
        _propose(InstantVault.Role.Operator, newOperator);
        vm.warp(t + 24 hours);
        _execute(InstantVault.Role.Operator);
        // The new operator has done nothing; the old one was last active at t. Users can exit.
        vm.prank(alice);
        vault.exit();
        assertEq(_balance(alice), 0);
    }

    // ------------------------------------------------------------------------------------------ refusals

    function test_revert_onlyAdmin() public {
        address[4] memory who = [operator, guardian, allocator, makeAddr("anyone")];
        for (uint256 k; k < 4; ++k) {
            vm.startPrank(who[k]);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.proposeKey(InstantVault.Role.Operator, who[k]);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.cancelKey(InstantVault.Role.Operator);
            vm.expectRevert(InstantVault.NotAdmin.selector);
            vault.executeKey(InstantVault.Role.Operator);
            vm.stopPrank();
        }
    }

    function test_revert_zeroKey() public {
        vm.prank(admin);
        vm.expectRevert(InstantVault.ZeroAddress.selector);
        vault.proposeKey(InstantVault.Role.Oracle, address(0));
    }

    function test_revert_executeWithNothingProposed() public {
        vm.prank(admin);
        vm.expectRevert(InstantVault.NoPendingKey.selector);
        vault.executeKey(InstantVault.Role.Oracle);
    }

    function test_revert_operatorAndOracleMustDiffer() public {
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Operator, oracle);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Oracle, operator);
        vm.stopPrank();
    }

    /// The allocator is never the operator's or the oracle's key, whichever role is proposed; the guardian may be.
    function test_revert_allocatorMustDifferFromOperatorAndOracle() public {
        vm.startPrank(admin);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Allocator, operator);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Allocator, oracle);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Operator, allocator);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.proposeKey(InstantVault.Role.Oracle, allocator);
        vault.proposeKey(InstantVault.Role.Allocator, guardian);
        vault.proposeKey(InstantVault.Role.Guardian, allocator);
        vm.stopPrank();
    }

    /// The operator and the allocator proposed as the same new key: the first to take effect blocks the second.
    function test_revert_allocatorMustDifferAtExecution() public {
        address shared = makeAddr("shared");
        _propose(InstantVault.Role.Allocator, shared);
        _propose(InstantVault.Role.Operator, shared);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Operator);
        vm.prank(admin);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.executeKey(InstantVault.Role.Allocator);
        assertEq(vault.allocator(), allocator);
    }

    /// Both keys proposed as the same new address: the first to take effect blocks the second.
    function test_revert_operatorAndOracleMustDifferAtExecution() public {
        address shared = makeAddr("shared");
        _propose(InstantVault.Role.Operator, shared);
        _propose(InstantVault.Role.Oracle, shared);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        _execute(InstantVault.Role.Oracle);
        vm.prank(admin);
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        vault.executeKey(InstantVault.Role.Operator);
        assertEq(vault.operator(), operator);
    }

    function test_revert_constructorChecks() public {
        InstantVault.Config memory c = _config();
        c.keyChangeDelay = 0;
        vm.expectRevert(InstantVault.BadConfig.selector);
        _newVault(c);
        c = _config();
        c.oracle = c.operator;
        vm.expectRevert(InstantVault.RolesMustDiffer.selector);
        _newVault(c);
    }

    function testFuzz_nobodyButTheAdminRotates(address who, uint8 roleSeed, address key) public {
        vm.assume(who != admin && key != address(0));
        InstantVault.Role role = InstantVault.Role(roleSeed % 4);
        vm.prank(who);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.proposeKey(role, key);
    }
}
