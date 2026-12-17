// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Reading, Outcome} from "../src/RuleModule.sol";
import {asOutcome} from "./utils/ModuleMocks.sol";
import {TimedUpDownModule} from "../src/modules/TimedUpDownModule.sol";

/// @notice Module 2 on its own: every refusal, the entry proven to be the first reading at or after the wait (and no
///         other reading accepted), settling as module 1.
contract TimedUpDownModuleTest is Test {
    TimedUpDownModule timed = new TimedUpDownModule(20, 30);
    bytes32 constant M = keccak256("crypto:btcusdt");

    function _r(uint64 s, int64 clock, int64 line) internal pure returns (Reading memory) {
        return Reading({marketId: M, seq: s, clock: clock, line: bytes32(uint256(int256(line)))});
    }

    function _three(Reading memory a0, Reading memory a1, Reading memory a2)
        internal
        pure
        returns (Reading[] memory a)
    {
        a = new Reading[](3);
        a[0] = a0;
        a[1] = a1;
        a[2] = a2;
    }

    function _two(Reading memory a0, Reading memory a1) internal pure returns (Reading[] memory a) {
        a = new Reading[](2);
        a[0] = a0;
        a[1] = a1;
    }

    function _terms(uint32 duration, uint64 quotedSeq, uint32 wait, uint32 late) internal pure returns (bytes memory) {
        return abi.encode(duration, quotedSeq, wait, late);
    }

    function _open(uint8 side, bytes memory terms, Reading[] memory entry) internal view returns (bytes32, uint16) {
        return timed.open(M, side, terms, 190, entry, "");
    }

    function _decide(uint8 side, bytes32 st, Reading[] memory evidence) internal view returns (Outcome, bytes32, uint16) {
        (uint32 refund, uint32 share, bytes32 reason, uint16 code) = timed.decide(bytes32(0), address(0), M, side, st, 190, evidence, "");
        return (asOutcome(refund, share, reason, code), reason, code);
    }

    /// Quoted at seq 100, clock 1000; a 5 s wait starts the trade at 1005: the reading before is 1004, the entry 1005.
    function test_opensOnTheFirstReadingAtOrAfterTheWait() public view {
        bytes memory t = _terms(15, 100, 5, 20);
        (bytes32 st, uint16 code) = _open(0, t, _three(_r(100, 1000, 7), _r(104, 1004, 8), _r(105, 1005, 9)));
        assertEq(code, 0);
        (int64 line, uint64 s, int64 settleAt, uint32 late) = timed.unpack(st);
        assertEq(line, 9, "entry line is the entry reading's");
        assertEq(s, 105);
        assertEq(settleAt, 1020, "settles 15 s after the entry reading's clock");
        assertEq(late, 20);
    }

    /// A one-second wait on readings a second apart: the reading before the entry is the quoted reading itself.
    function test_theQuotedReadingMayBeTheOneBefore() public view {
        (, uint16 code) = _open(1, _terms(15, 100, 1, 20), _three(_r(100, 1000, 7), _r(100, 1000, 7), _r(101, 1001, 6)));
        assertEq(code, 0);
    }

    /// Readings missing for a while: the entry is the first one after the gap, if within the lateness signed.
    function test_aGapEntersOnTheFirstReadingAfterIt() public view {
        bytes memory t = _terms(15, 100, 5, 3);
        (, uint16 code) = _open(0, t, _three(_r(100, 1000, 7), _r(102, 1002, 7), _r(103, 1008, 7)));
        assertEq(code, 0, "3 s after the wait, 3 s allowed");
        (, code) = _open(0, t, _three(_r(100, 1000, 7), _r(102, 1002, 7), _r(103, 1009, 7)));
        assertEq(code, timed.ENTRY_LATE(), "4 s after the wait, 3 s allowed");
    }

    function test_openRefusals() public view {
        bytes memory ok = _terms(15, 100, 5, 20);
        Reading[] memory e = _three(_r(100, 1000, 7), _r(104, 1004, 8), _r(105, 1005, 9));
        (, uint16 code) = _open(2, ok, e);
        assertEq(code, timed.BAD_SIDE());
        (, code) = _open(0, hex"00", e);
        assertEq(code, timed.BAD_TERMS());
        (, code) = _open(0, abi.encode(uint256(1) << 40, uint64(100), uint32(5), uint32(20)), e); // duration too wide
        assertEq(code, timed.BAD_TERMS());
        (, code) = _open(0, _terms(0, 100, 5, 20), e);
        assertEq(code, timed.BAD_TERMS(), "zero duration");
        (, code) = _open(0, _terms(15, 100, 0, 20), e);
        assertEq(code, timed.BAD_TERMS(), "zero wait: module 1's game");
        (, code) = _open(0, _terms(15, 100, 5, 21), e);
        assertEq(code, timed.LATE_ABOVE_CAP());
        (, code) = _open(0, _terms(15, 100, 31, 20), e);
        assertEq(code, timed.WAIT_ABOVE_CAP());
        (, code) = _open(0, ok, _two(_r(104, 1004, 8), _r(105, 1005, 9)));
        assertEq(code, timed.ENTRY_COUNT());
        (, code) = _open(0, ok, _three(_r(101, 1001, 7), _r(104, 1004, 8), _r(105, 1005, 9)));
        assertEq(code, timed.NOT_QUOTED(), "the first reading must be the one quoted");
        (, code) = _open(0, ok, _three(_r(100, 1000, 7), _r(99, 999, 8), _r(100, 1000, 9)));
        assertEq(code, timed.NOT_CONSECUTIVE(), "the reading before may not be before the quoted one");
        (, code) = _open(0, ok, _three(_r(100, 1000, 7), _r(104, 1004, 8), _r(106, 1006, 9)));
        assertEq(code, timed.NOT_CONSECUTIVE(), "a reading skipped between before and entry");
        Reading memory maxSeq = _r(type(uint64).max, 1004, 8);
        (, code) = _open(0, _terms(15, 100, 5, 20), _three(_r(100, 1000, 7), maxSeq, _r(0, 1005, 9)));
        assertEq(code, timed.NOT_CONSECUTIVE(), "no wrapping past the last seq");
        (, code) = _open(0, ok, _three(_r(100, 1000, 7), _r(105, 1005, 8), _r(106, 1006, 9)));
        assertEq(code, timed.ENTRY_NOT_FIRST(), "a later reading than the first at or after the wait");
        (, code) = _open(0, ok, _three(_r(100, 1000, 7), _r(103, 1003, 8), _r(104, 1004, 9)));
        assertEq(code, timed.ENTRY_NOT_FIRST(), "an entry before the wait is over");
        Reading memory dirty = _r(105, 1005, 9);
        dirty.line = bytes32(uint256(1) << 100); // not an int64
        (, code) = _open(0, ok, _three(_r(100, 1000, 7), _r(104, 1004, 8), dirty));
        assertEq(code, timed.BAD_LINE());
    }

    /// On any run of readings, exactly one reading is accepted as the entry: the first at or after the wait (or none,
    /// if that one comes later than the lateness allowed).
    function testFuzz_exactlyOneEntryIsAccepted(uint8 waitRaw, uint64 gaps, uint8 lateRaw) public view {
        uint32 wait = uint32(waitRaw % 30) + 1;
        uint32 late = uint32(lateRaw % 21);
        // Twelve readings after the quoted one, each 1 to 4 clock units after the one before (`gaps` sets them).
        Reading[] memory rs = new Reading[](13);
        rs[0] = _r(100, 1000, 0);
        for (uint256 k = 1; k < 13; ++k) {
            int64 step = int64(uint64((gaps >> (k * 2)) & 3)) + 1;
            rs[k] = _r(uint64(100 + k), rs[k - 1].clock + step, int64(int256(k)));
        }
        int64 startAt = 1000 + int64(uint64(wait));
        uint256 first = type(uint256).max;
        for (uint256 k = 1; k < 13; ++k) {
            if (rs[k].clock >= startAt) {
                first = k;
                break;
            }
        }
        bytes memory t = _terms(15, 100, wait, late);
        for (uint256 k = 1; k < 13; ++k) {
            (, uint16 code) = _open(0, t, _three(rs[0], rs[k - 1], rs[k]));
            bool expected = k == first && rs[k].clock - startAt <= int64(uint64(late));
            assertEq(code == 0, expected, "only the first reading at or after the wait opens");
        }
    }

    function test_decideAsModuleOne() public view {
        bytes32 st = timed.pack(9, 105, 1020, 3);
        (Outcome o, bytes32 reason, uint16 code) = _decide(0, st, _two(_r(118, 1019, 9), _r(120, 1020, 10)));
        assertEq(code, timed.NOT_CONSECUTIVE());
        (o, reason, code) = _decide(0, st, _two(_r(104, 1004, 9), _r(105, 1020, 10)));
        assertEq(code, timed.NOT_CONSECUTIVE(), "evidence from before the entry");
        (o, reason, code) = _decide(0, st, _two(_r(119, 1020, 9), _r(120, 1021, 10)));
        assertEq(code, timed.NOT_FIRST_AT_OR_AFTER());
        (o, reason, code) = _decide(0, st, _two(_r(119, 1019, 9), _r(120, 1024, 10)));
        assertEq(uint8(o), uint8(Outcome.Void));
        assertEq(reason, timed.LATE_TICK());
        (o, reason, code) = _decide(0, st, _two(_r(119, 1019, 9), _r(120, 1023, 10)));
        assertEq(uint8(o), uint8(Outcome.Won));
        (o, reason, code) = _decide(1, st, _two(_r(119, 1019, 9), _r(120, 1020, 10)));
        assertEq(uint8(o), uint8(Outcome.Lost));
        (o, reason, code) = _decide(1, st, _two(_r(119, 1019, 9), _r(120, 1020, 9)));
        assertEq(uint8(o), uint8(Outcome.Tied));
        (o, reason, code) = _decide(0, st, _two(_r(119, 1019, 9), _r(120, 1020, 10)));
        assertEq(code, 0);
    }

    function testFuzz_termsRoundTrip(uint32 duration, uint64 quotedSeq, uint32 wait, uint32 late) public view {
        (bool ok, uint32 a, uint64 b, uint32 c, uint32 d) =
            timed.readTerms(timed.encodeTerms(duration, quotedSeq, wait, late));
        assertTrue(ok);
        assertEq(a, duration);
        assertEq(b, quotedSeq);
        assertEq(c, wait);
        assertEq(d, late);
    }

    function testFuzz_packRoundTrips(int64 line, uint64 s, int64 settleAt, uint32 late) public view {
        (int64 l, uint64 q, int64 a, uint32 t) = timed.unpack(timed.pack(line, s, settleAt, late));
        assertEq(l, line);
        assertEq(q, s);
        assertEq(a, settleAt);
        assertEq(t, late);
    }
}

/// @notice Module 2 through the vault: added the way any module is (proposed, live after the key-change delay), its
///         trades opened on the three entry readings and settled, its refusals carried, and module 1 unchanged beside it.
contract TimedEntryVaultTest is Base {
    uint32 constant TIMED = 2;
    TimedUpDownModule timed;

    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        timed = new TimedUpDownModule(20, 30);
        vm.prank(admin);
        vault.proposeModule(TIMED, address(timed), 1000);
        vm.warp(vm.getBlockTimestamp() + 24 hours);
        vm.prank(admin);
        vault.addModule(TIMED);
    }

    function _timedOrder(uint8 side, uint64 quotedSeq, uint32 wait, uint32 late)
        internal
        returns (InstantVault.Order memory it)
    {
        it = _order(alice, side, 1 * USDT, 15);
        it.module = TIMED;
        it.terms = abi.encode(uint32(15), quotedSeq, wait, late);
    }

    function _timedFill(InstantVault.Order memory it, uint256 a, uint256 b, uint256 c)
        internal
        view
        returns (InstantVault.Fill memory f)
    {
        f = _fill(it, aliceSessionKey, 190, 0, 0);
        uint256[] memory idx = new uint256[](3);
        (idx[0], idx[1], idx[2]) = (a, b, c);
        f.entry = idx;
    }

    function _three(
        InstantVault.SignedReading memory r0,
        InstantVault.SignedReading memory r1,
        InstantVault.SignedReading memory r2
    ) internal pure returns (InstantVault.SignedReading[] memory a) {
        a = new InstantVault.SignedReading[](3);
        (a[0], a[1], a[2]) = (r0, r1, r2);
    }

    /// Quoted at `seq` (clock 600), 5 s wait: entry is `seq + 5` at clock 605; returns the open trade.
    function _openTimed(uint8 side, int64 entryLine) internal returns (Opened memory c) {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(side, q, 5, LATE);
        InstantVault.SignedReading memory quoted = _reading(MARKET, q, 600, 0);
        InstantVault.SignedReading memory before = _reading(MARKET, q + 4, 604, 0);
        InstantVault.SignedReading memory entry = _reading(MARKET, q + 5, 605, entryLine);
        InstantVault.Fill memory f = _timedFill(it, 0, 1, 2);
        (,,, uint32 epoch,,,,) = vault.players(alice);
        vm.prank(operator);
        vault.openTrades(_one(f), _three(quoted, before, entry));
        seq = q + 6;
        c = _opened(vault.hashOrder(it), _record(f, entry.reading, epoch));
        assertEq(vault.trades(c.id), vault.hashTrade(c.rec), "opened on the first reading after the wait");
    }

    function test_opensAfterTheWaitAndSettles() public {
        Opened memory c = _openTimed(0, 100);
        assertEq(c.entrySeq, seq - 1);
        assertEq(c.settleAt, 620, "15 s after the entry reading");
        uint256 before = _balance(alice);
        _settleAt(c, 101, 619, 620);
        assertEq(_balance(alice), before + 190 * CENT, "Up won");
    }

    function test_theQuotedReadingServesAsTheOneBefore() public {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(1, q, 1, LATE);
        InstantVault.SignedReading memory quoted = _reading(MARKET, q, 600, 0);
        InstantVault.SignedReading memory entry = _reading(MARKET, q + 1, 601, 0);
        InstantVault.Fill memory f = _timedFill(it, 0, 0, 1);
        vm.prank(operator);
        vault.openTrades(_one(f), _two(quoted, entry));
        assertTrue(vault.trades(vault.hashOrder(it)) != bytes32(0), "opened");
    }

    function test_aLaterReadingIsRefusedWithTheModuleCode() public {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(0, q, 5, LATE);
        _openExpectRejected(
            _one(_timedFill(it, 0, 1, 2)),
            _three(_reading(MARKET, q, 600, 0), _reading(MARKET, q + 5, 605, 0), _reading(MARKET, q + 6, 606, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            timed.ENTRY_NOT_FIRST()
        );
    }

    function test_anotherQuotedReadingIsRefused() public {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(0, q, 5, LATE);
        _openExpectRejected(
            _one(_timedFill(it, 0, 1, 2)),
            _three(_reading(MARKET, q + 1, 601, 0), _reading(MARKET, q + 5, 605, 0), _reading(MARKET, q + 6, 606, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            timed.NOT_QUOTED()
        );
    }

    function test_aWaitPastTheCapIsRefused() public {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(0, q, 31, LATE);
        _openExpectRejected(
            _one(_timedFill(it, 0, 1, 2)),
            _three(_reading(MARKET, q, 600, 0), _reading(MARKET, q + 30, 630, 0), _reading(MARKET, q + 31, 631, 0)),
            0,
            InstantVault.Refusal.ModuleRefused,
            timed.WAIT_ABOVE_CAP()
        );
    }

    function test_readingsOfAnotherMarketAreRefused() public {
        uint64 q = seq;
        InstantVault.Order memory it = _timedOrder(0, q, 5, LATE);
        _openExpectRejected(
            _one(_timedFill(it, 0, 1, 2)),
            _three(_reading(MARKET, q, 600, 0), _reading(OTHER_MARKET, q + 4, 604, 0), _reading(MARKET, q + 5, 605, 0)),
            0,
            InstantVault.Refusal.WrongMarket
        );
    }

    /// Module 1's trades are untouched by module 2 being there.
    function test_moduleOneStillOpensAndSettles() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 1, 1 * USDT, 190, 0, 50);
        uint256 before = _balance(alice);
        _settleOne(c, 49);
        assertEq(_balance(alice), before + 190 * CENT, "Down won on module 1");
    }
}
