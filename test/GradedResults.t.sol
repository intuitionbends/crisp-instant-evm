// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Reading} from "../src/RuleModule.sol";
import {ToyModule, WitnessModule, AlwaysWinModule} from "./utils/ModuleMocks.sol";

/// @notice VAULT-DESIGN-PROPOSAL.md, D1: graded results, witness bytes, a price ceiling per module, and the cash-out
///         door (a module may check a message the trade's own session key signed).
contract GradedResultsTest is Base {
    ToyModule toy;
    WitnessModule wit;
    uint32 constant TOY = 2;
    uint32 constant WIT = 3;
    uint32 constant LONG_ODDS = 4; // its own ceiling: 20.00x
    bytes32 constant TOY_MARKET = keccak256("toy market");

    function _modules() internal override returns (address[] memory m) {
        toy = new ToyModule();
        wit = new WitnessModule();
        m = new address[](4);
        m[0] = address(updown);
        m[1] = address(toy);
        m[2] = address(wit);
        m[3] = address(new AlwaysWinModule());
    }

    function _ceiling(uint256 i) internal pure override returns (uint16) {
        return i == 3 ? 2000 : PRICE_CAP;
    }

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function _orderUnder(uint32 module, uint256 stake) internal returns (InstantVault.Order memory o) {
        o = _orderFor(EVENT, alice, 0, stake, 30);
        o.module = module;
        o.marketId = TOY_MARKET;
        o.terms = "";
    }

    function _reading(uint64 s, bytes32 line) internal view returns (InstantVault.SignedReading memory) {
        Reading memory r = Reading({marketId: TOY_MARKET, seq: s, clock: 0, line: line});
        return InstantVault.SignedReading({eventId: EVENT, reading: r, signature: _sign(oracleKey, vault.hashReading(EVENT, r))});
    }

    /// Opens one trade under `module` at `price`, with `witness`; answers its id and record.
    function _open(uint32 module, uint256 stake, uint16 price, uint16 feeBps, bytes memory witness)
        internal
        returns (bytes32 id, InstantVault.TradeRecord memory rec)
    {
        InstantVault.Fill memory f = _fill(_orderUnder(module, stake), aliceSessionKey, price, feeBps, 0);
        f.witness = witness;
        InstantVault.SignedReading[] memory rs = _one(_reading(seq++, 0));
        vm.prank(operator);
        vault.openTrades(_one(f), rs);
        id = vault.hashOrder(f.order);
        (,,, uint32 epoch,,,,) = vault.players(alice);
        rec = InstantVault.TradeRecord({
            wallet: alice,
            sessionKey: aliceSession,
            module: module,
            eventId: EVENT,
            marketId: TOY_MARKET,
            side: 0,
            stakeUnits: uint64(stake / CENT),
            priceX100: price,
            feeBps: feeBps,
            epoch: epoch,
            state: module == TOY ? toy.STATE() : bytes32(uint256(1))
        });
        assertEq(vault.trades(id), vault.hashTrade(rec), "opened");
    }

    function _settle(bytes32 id, InstantVault.TradeRecord memory rec, bytes32 line, bytes memory witness) internal {
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: id, trade: rec, evidence: _idx(0), witness: witness});
        InstantVault.SignedReading[] memory rs = _one(_reading(seq++, line));
        vm.prank(operator);
        vault.settleTrades(items, rs);
    }

    /// A share of the maximum pays exactly that share, rounded down to a cent; the fee and the rest stay in the pool,
    /// and the books still equal the vault's tokens.
    function test_aGradedResultPaysItsShare() public {
        uint256 balance = _balance(alice);
        uint256 free = _poolFree();
        // $10 at 1.90 with a 1% fee: the stake after the fee is 990 cents, the most it can pay 1,881, the lock 891.
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(TOY, 10 * USDT, 190, 100, "");
        assertEq(_poolLocked(), 891 * CENT);
        uint32 share = 400_000; // 40%
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(id, alice, EVENT, 0, share, toy.GRADED(), 752 * CENT, 10 * CENT); // floor(1881 × 0.4)
        _settle(id, rec, toy.line(4, 0, share), "");
        assertEq(_balance(alice), balance - 10 * USDT + 752 * CENT);
        assertEq(_poolLocked(), 0);
        // The pool keeps the lock back and the rest of the stake after the fee: 891 + 990 - 752.
        assertEq(_poolFree(), free + (990 - 752) * CENT);
        assertEq(_poolFees(EVENT), 10 * CENT);
        (uint256 back, uint256 feeKept, uint256 gain) = vault.settled(1_000, 100, 190, 0, share);
        assertEq(back, 752);
        assertEq(feeKept, 10);
        assertEq(gain, 1_881 - 752);
    }

    /// A refund returns the whole stake, fee included, with the module's reason, and takes no fee.
    function test_aRefundReturnsTheWholeStakeWithItsReason() public {
        uint256 balance = _balance(alice);
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(TOY, 10 * USDT, 190, 100, "");
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(id, alice, EVENT, 1_000_000, 0, "tie", 10 * USDT, 0);
        _settle(id, rec, toy.line(2, 0, 0), "");
        assertEq(_balance(alice), balance);
        assertEq(_poolFees(EVENT), 0);
    }

    /// Module 1's tie is a refund too, as before, now with the reason "tie".
    function test_moduleOnesTieIsARefund() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 5 * USDT, 190, 100, 7);
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(c.id, alice, EVENT, 1_000_000, 0, "tie", 5 * USDT, 0);
        _settleOne(c, 7);
    }

    /// A half-loss (a quarter handicap): half the stake comes back with half its fee; the other half is lost, its fee
    /// kept. $10 at 1.90, 1% fee: fee 10, stake after fee 990, the most it can pay 1,881, the lock 891 (cents).
    function test_aHalfLossRefundsHalfTheStakeAndHalfItsFee() public {
        uint256 balance = _balance(alice);
        uint256 free = _poolFree();
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(TOY, 10 * USDT, 190, 100, "");
        // netBack 495, feeBack 5, won 0: back 500; fee kept 5; the pool's gain 1,881 − 495 = 1,386.
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(id, alice, EVENT, 500_000, 0, toy.GRADED(), 500 * CENT, 5 * CENT);
        _settle(id, rec, toy.line(4, 500_000, 0), "");
        assertEq(_balance(alice), balance - 10 * USDT + 500 * CENT);
        assertEq(_poolFees(EVENT), 5 * CENT);
        assertEq(_poolFree(), free - 891 * CENT + 1_386 * CENT);
        assertEq(_poolLocked(), 0);
    }

    /// A half-win: half the stake comes back with half its fee, the other half wins at the price.
    function test_aHalfWinRefundsHalfAndPaysTheOtherHalf() public {
        uint256 balance = _balance(alice);
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(TOY, 10 * USDT, 190, 100, "");
        // netBack 495, feeBack 5, won floor(495 × 1.90) = 940: back 1,440; fee kept 5; gain 1,881 − 495 − 940 = 446.
        _settle(id, rec, toy.line(4, 500_000, 1_000_000), "");
        assertEq(_balance(alice), balance - 10 * USDT + 1_440 * CENT);
        assertEq(_poolFees(EVENT), 5 * CENT);
        (uint256 back, uint256 feeKept, uint256 gain) = vault.settled(1_000, 100, 190, 500_000, 1_000_000);
        assertEq(back + feeKept + gain, 1_000 + 891, "the stake and the lock, to the cent");
        assertEq(gain, 446);
    }

    /// Integers only, rounded down at each step: for any stake, fee, price, refund and share, what moves adds up to the
    /// stake plus the lock exactly, the pool never pays more than it locked, and the vault's figures equal the formula
    /// restated here. The edges are the old answers: a whole refund returns the stake and keeps no fee, a whole win
    /// pays the most, a loss pays nothing.
    function testFuzz_settledAddsUpExactlyAndNeverMints(uint256 stake, uint16 bps, uint16 price, uint32 refund, uint32 share)
        public
        view
    {
        stake = bound(stake, 1, 1e12);
        bps = uint16(bound(bps, 0, 500));
        price = uint16(bound(price, 101, type(uint16).max));
        refund = uint32(bound(refund, 0, 1_000_000));
        share = uint32(bound(share, 0, 1_000_000));
        (uint256 back, uint256 feeKept, uint256 gain) = vault.settled(stake, bps, price, refund, share);
        uint256 fee = stake * bps / 10_000;
        uint256 net = stake - fee;
        uint256 pay = net * price / 100;
        uint256 lock = pay - net;
        assertEq(back + feeKept + gain, stake + lock, "adds up to the stake plus the lock");
        assertLe(back, stake + lock);
        uint256 netBack = net * refund / 1_000_000;
        uint256 won = (net - netBack) * price / 100 * share / 1_000_000;
        assertEq(back, netBack + fee * refund / 1_000_000 + won, "the formula, restated");
        assertEq(gain, pay - netBack - won);
        (uint256 b, uint256 k,) = vault.settled(stake, bps, price, 1_000_000, share);
        assertEq(b, stake, "a whole refund returns the stake");
        assertEq(k, 0, "and keeps no fee");
        (b,,) = vault.settled(stake, bps, price, 0, 1_000_000);
        assertEq(b, pay, "a whole win pays the most");
        (b,,) = vault.settled(stake, bps, price, 0, 0);
        assertEq(b, 0, "a loss pays nothing");
    }

    /// Each module's price ceiling is its own: 5.00x for module 1, 20.00x for the long-odds one.
    function test_eachModuleHasItsOwnPriceCeiling() public {
        (,, uint16 one,) = vault.modules(UPDOWN);
        (,, uint16 longOdds,) = vault.modules(LONG_ODDS);
        assertEq(one, PRICE_CAP);
        assertEq(longOdds, 2000);
        _openExpectRejected(
            _one(_fill(_orderUnder(TOY, 1 * USDT), aliceSessionKey, PRICE_CAP + 1, 0, 0)),
            _one(_reading(seq++, 0)),
            0,
            InstantVault.Refusal.PriceOutOfRange
        );
        _open(LONG_ODDS, 1 * USDT, 1500, 0, "");
        _openExpectRejected(
            _one(_fill(_orderUnder(LONG_ODDS, 1 * USDT), aliceSessionKey, 2001, 0, 0)),
            _one(_reading(seq++, 0)),
            0,
            InstantVault.Refusal.PriceOutOfRange
        );
    }

    function test_revert_aModuleWithNoRoomAbovePar() public {
        vm.prank(admin);
        vm.expectRevert(InstantVault.BadModule.selector);
        vault.proposeModule(9, address(toy), 100);
        InstantVault.ModuleInit[] memory m = new InstantVault.ModuleInit[](1);
        m[0] = InstantVault.ModuleInit({impl: address(toy), maxPriceX100: 100});
        vm.expectRevert(InstantVault.BadModule.selector);
        new InstantVault(_config(), m);
    }

    /// The operator's extra data reaches the module, which decides by it, up to the limit.
    function test_witnessReachesTheModuleWithinItsLimit() public {
        _open(WIT, 1 * USDT, 190, 0, "ok");
        InstantVault.Fill memory refused = _fill(_orderUnder(WIT, 1 * USDT), aliceSessionKey, 190, 0, 0);
        refused.witness = "not ok";
        _openExpectRejected(_one(refused), _one(_reading(seq++, 0)), 0, InstantVault.Refusal.ModuleRefused, 1);
        InstantVault.Fill memory long = _fill(_orderUnder(WIT, 1 * USDT), aliceSessionKey, 190, 0, 0);
        long.witness = new bytes(vault.MAX_WITNESS_BYTES() + 1);
        _openExpectRejected(_one(long), _one(_reading(seq++, 0)), 0, InstantVault.Refusal.WitnessTooLong);
    }

    function test_revert_settleWitnessTooLong() public {
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(WIT, 1 * USDT, 190, 0, "");
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: id, trade: rec, evidence: _idx(0), witness: new bytes(vault.MAX_WITNESS_BYTES() + 1)});
        InstantVault.SignedReading[] memory rs = _one(_reading(seq++, 0));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.WitnessTooLong, 0));
        vault.settleTrades(items, rs);
    }

    /// The cash-out door: a close the trade's own session key signed, carried in the witness, is checked by the
    /// module against the key the vault hands it; it pays the agreed share. A close signed by any other key decides
    /// nothing.
    function test_aCloseTheTradesOwnKeySignedPaysItsShare() public {
        uint256 balance = _balance(alice);
        (bytes32 id, InstantVault.TradeRecord memory rec) = _open(WIT, 10 * USDT, 190, 0, "");
        uint32 share = 250_000;
        bytes32 digest = keccak256(abi.encode("close", id, share));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(bobSessionKey, digest);
        bytes memory forged = abi.encodePacked(bytes4(share), bytes16(0), r, s, v);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: id, trade: rec, evidence: _idx(0), witness: forged});
        InstantVault.SignedReading[] memory rs = _one(_reading(seq++, 0));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.NotDecided, 1));
        vault.settleTrades(items, rs);

        (v, r, s) = vm.sign(aliceSessionKey, digest);
        _settle(id, rec, 0, abi.encodePacked(bytes4(share), bytes16(0), r, s, v));
        // 25% of the most it could pay (1,900 cents): 475.
        assertEq(_balance(alice), balance - 10 * USDT + 475 * CENT);
    }
}
