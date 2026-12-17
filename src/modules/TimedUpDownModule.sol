// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, Outcome, IRuleModule} from "../RuleModule.sol";

/// @title TimedUpDownModule (module 2)
/// @notice Up/Down on a line with a timed entry: the order names the reading its price was quoted on and how many
///         seconds after it the trade starts, and the trade enters on the first reading at or after that time, proven
///         here, not chosen. Up wins if the line is higher at the first reading at or after the settle time than at
///         entry, Down if it is lower; an unchanged line is a tie, as module 1.
/// @dev    Terms: `abi.encode(uint32 duration, uint64 quotedSeq, uint32 entryWait, uint32 maxLate)`; `entryWait` in
///         the market's clock units (seconds), at least 1. Reading line: `abi.encode(int64 line)`. State: entry line,
///         entry `seq`, settle time and lateness limit, packed into 32 bytes as module 1 packs them, and decided the
///         same way (crisp-instant docs/crypto-markets.md, "The entry wait on chain").
///
///         Entry evidence is three readings: the quoted reading, and two readings with consecutive `seq` either side
///         of `quoted.clock + entryWait`, the first not before the quoted one (it may be the quoted reading itself).
///         The oracle signs one reading per `seq`, so nothing lies between those two: the second is the first reading
///         at or after the wait. A trade whose entry reading comes more than `maxLate` after the wait is refused: a
///         gap in the readings does not enter a player on a reading later than they signed for.
contract TimedUpDownModule is IRuleModule {
    uint8 public constant UP = 0;
    uint8 public constant DOWN = 1;

    /// @notice Refusal codes. 1 to 10 mean what module 1's do, except 4 and 6, which are this module's own.
    uint16 public constant BAD_SIDE = 1;
    uint16 public constant BAD_TERMS = 2;
    uint16 public constant LATE_ABOVE_CAP = 3;
    uint16 public constant WAIT_ABOVE_CAP = 4;
    uint16 public constant ENTRY_COUNT = 5;
    uint16 public constant ENTRY_NOT_FIRST = 6;
    uint16 public constant BAD_LINE = 7;
    uint16 public constant EVIDENCE_COUNT = 8;
    uint16 public constant NOT_CONSECUTIVE = 9;
    uint16 public constant NOT_FIRST_AT_OR_AFTER = 10;
    uint16 public constant NOT_QUOTED = 11;
    uint16 public constant ENTRY_LATE = 12;

    /// @notice The void reason of a trade whose first reading at or after its settle time came later than it signed
    ///         for.
    bytes32 public constant LATE_TICK = "late_tick";
    /// @notice The refund reason of a trade whose line ended where it began.
    bytes32 public constant TIE = "tie";

    /// @notice The most a player may sign for: seconds a reading may be late (at entry and at settle), and seconds an
    ///         entry may wait after the quoted reading.
    uint32 public immutable maxLateCap;
    uint32 public immutable maxEntryWaitCap;

    constructor(uint32 maxLateCap_, uint32 maxEntryWaitCap_) {
        maxLateCap = maxLateCap_;
        maxEntryWaitCap = maxEntryWaitCap_;
    }

    /// @inheritdoc IRuleModule
    /// @dev `entry` is [quoted, before, entry]: `quoted.seq == quotedSeq`, `entry.seq == before.seq + 1`,
    ///      `before.seq >= quoted.seq`, and `before.clock < quoted.clock + entryWait <= entry.clock`.
    function open(bytes32, uint8 side, bytes calldata terms, uint16, Reading[] calldata entry, bytes calldata)
        external
        view
        returns (bytes32 state, uint16 refusal)
    {
        if (side > DOWN) return (0, BAD_SIDE);
        (bool ok, uint32 duration, uint64 quotedSeq, uint32 entryWait, uint32 maxLate) = readTerms(terms);
        if (!ok || duration == 0 || entryWait == 0) return (0, BAD_TERMS);
        if (maxLate > maxLateCap) return (0, LATE_ABOVE_CAP);
        if (entryWait > maxEntryWaitCap) return (0, WAIT_ABOVE_CAP);
        if (entry.length != 3) return (0, ENTRY_COUNT);
        Reading calldata quoted = entry[0];
        Reading calldata before = entry[1];
        Reading calldata r = entry[2];
        if (quoted.seq != quotedSeq) return (0, NOT_QUOTED);
        if (before.seq < quoted.seq || before.seq == type(uint64).max || r.seq != before.seq + 1) {
            return (0, NOT_CONSECUTIVE);
        }
        int256 startAt = int256(quoted.clock) + int256(uint256(entryWait));
        if (!(before.clock < startAt && r.clock >= startAt)) return (0, ENTRY_NOT_FIRST);
        if (int256(r.clock) - startAt > int256(uint256(maxLate))) return (0, ENTRY_LATE);
        (bool lineOk, int64 entryLine) = readLine(r.line);
        if (!lineOk) return (0, BAD_LINE);
        int256 settleAt = int256(r.clock) + int256(uint256(duration));
        if (settleAt > type(int64).max) return (0, BAD_LINE);
        state = pack(entryLine, r.seq, int64(settleAt), maxLate);
    }

    /// @inheritdoc IRuleModule
    /// @dev As module 1: two readings with consecutive `seq`, the first before the settle time and the second at or
    ///      after it, the first not before the entry reading.
    function decide(bytes32, address, bytes32, uint8 side, bytes32 state, uint16, Reading[] calldata evidence, bytes calldata)
        external
        pure
        returns (uint32, uint32, bytes32, uint16)
    {
        (int64 entryLine, uint64 entrySeq, int64 settleAt, uint32 maxLate) = unpack(state);
        if (evidence.length != 2) return (0, 0, 0, EVIDENCE_COUNT);
        Reading calldata p = evidence[0];
        Reading calldata q = evidence[1];
        if (p.seq == type(uint64).max || q.seq != p.seq + 1 || p.seq < entrySeq) {
            return (0, 0, 0, NOT_CONSECUTIVE);
        }
        if (!(p.clock < settleAt && q.clock >= settleAt)) return (0, 0, 0, NOT_FIRST_AT_OR_AFTER);
        if (int256(q.clock) - int256(settleAt) > int256(uint256(maxLate))) return (1_000_000, 0, LATE_TICK, 0);
        (bool lineOk, int64 settleLine) = readLine(q.line);
        if (!lineOk) return (0, 0, 0, BAD_LINE);
        Outcome o = outcome(side, entryLine, settleLine);
        if (o == Outcome.Tied) return (1_000_000, 0, TIE, 0); // the whole stake back, fee included
        return (0, o == Outcome.Won ? 1_000_000 : 0, 0, 0);
    }

    /// @notice `rules::outcome` restated: Up wins if the line rose, Down if it fell, unchanged is a tie.
    function outcome(uint8 side, int64 entryLine, int64 settleLine) public pure returns (Outcome) {
        if (settleLine == entryLine) return Outcome.Tied;
        return ((settleLine > entryLine) == (side == UP)) ? Outcome.Won : Outcome.Lost;
    }

    // ------------------------------------------------------------------------------------- encoding helpers

    function encodeTerms(uint32 duration, uint64 quotedSeq, uint32 entryWait, uint32 maxLate)
        external
        pure
        returns (bytes memory)
    {
        return abi.encode(duration, quotedSeq, entryWait, maxLate);
    }

    function encodeLine(int64 line) external pure returns (bytes32) {
        return bytes32(uint256(int256(line)));
    }

    /// @notice Terms as four ABI words; anything else, or a word too wide for its field, is not ok.
    function readTerms(bytes calldata terms)
        public
        pure
        returns (bool ok, uint32 duration, uint64 quotedSeq, uint32 entryWait, uint32 maxLate)
    {
        if (terms.length != 128) return (false, 0, 0, 0, 0);
        uint256 w0 = uint256(bytes32(terms[0:32]));
        uint256 w1 = uint256(bytes32(terms[32:64]));
        uint256 w2 = uint256(bytes32(terms[64:96]));
        uint256 w3 = uint256(bytes32(terms[96:128]));
        if (w0 > type(uint32).max || w1 > type(uint64).max || w2 > type(uint32).max || w3 > type(uint32).max) {
            return (false, 0, 0, 0, 0);
        }
        return (true, uint32(w0), uint64(w1), uint32(w2), uint32(w3));
    }

    /// @notice A line as one ABI-encoded `int64`; a word outside its range is not ok.
    function readLine(bytes32 word) public pure returns (bool ok, int64 line) {
        int256 v = int256(uint256(word));
        if (v < type(int64).min || v > type(int64).max) return (false, 0);
        return (true, int64(v));
    }

    function pack(int64 entryLine, uint64 entrySeq, int64 settleAt, uint32 maxLate) public pure returns (bytes32) {
        return bytes32(
            uint256(uint64(entryLine)) | (uint256(entrySeq) << 64) | (uint256(uint64(settleAt)) << 128)
                | (uint256(maxLate) << 192)
        );
    }

    function unpack(bytes32 state)
        public
        pure
        returns (int64 entryLine, uint64 entrySeq, int64 settleAt, uint32 maxLate)
    {
        uint256 s = uint256(state);
        entryLine = int64(uint64(s));
        entrySeq = uint64(s >> 64);
        settleAt = int64(uint64(s >> 128));
        maxLate = uint32(s >> 192);
    }
}
