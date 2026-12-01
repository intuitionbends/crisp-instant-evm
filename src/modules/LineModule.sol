// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, Outcome, IRuleModule} from "../RuleModule.sol";

/// @title LineModule (module 1)
/// @notice Up/Down on a line: today's game, restated from `crisp-updown/src/rules.rs`. Up wins if the line is higher
///         at the first reading at or after the settle time than at entry, Down if it is lower; an unchanged line
///         is level. Dota and F1 both use it, with their own timing in the terms the player signs.
/// @dev    Terms: `abi.encode(uint32 length, uint64 readingSeen, uint32 entryLag, uint32 maxLate)`.
///         Reading data: `abi.encode(int64 lead)`.
///         State: entry lead, entry `seq`, settle time and lateness limit, packed into 32 bytes.
contract LineModule is IRuleModule {
    uint8 public constant UP = 0;
    uint8 public constant DOWN = 1;

    /// @notice Refusal codes.
    uint16 public constant BAD_PICK = 1;
    uint16 public constant BAD_TERMS = 2;
    uint16 public constant LATE_ABOVE_CAP = 3;
    uint16 public constant LAG_ABOVE_CAP = 4;
    uint16 public constant ENTRY_COUNT = 5;
    uint16 public constant ENTRY_OUT_OF_RANGE = 6;
    uint16 public constant BAD_DATA = 7;
    uint16 public constant EVIDENCE_COUNT = 8;
    uint16 public constant NOT_CONSECUTIVE = 9;
    uint16 public constant NOT_FIRST_AT_OR_AFTER = 10;

    /// @notice The label of a call whose first reading at or after its settle time came later than it signed for.
    bytes32 public constant LATE_TICK = "late_tick";

    /// @notice The most a player may sign for: seconds a settle reading may be late, and readings an entry may lag.
    uint32 public immutable maxLateCap;
    uint32 public immutable maxEntryLagCap;

    constructor(uint32 maxLateCap_, uint32 maxEntryLagCap_) {
        maxLateCap = maxLateCap_;
        maxEntryLagCap = maxEntryLagCap_;
    }

    /// @inheritdoc IRuleModule
    function open(bytes32, uint8 pick, bytes calldata terms, Reading[] calldata entry)
        external
        view
        returns (bytes32 state, uint16 refusal)
    {
        if (pick > DOWN) return (0, BAD_PICK);
        (bool ok, uint32 length, uint64 seen, uint32 lag, uint32 late) = readTerms(terms);
        if (!ok || length == 0) return (0, BAD_TERMS);
        if (late > maxLateCap) return (0, LATE_ABOVE_CAP);
        if (lag > maxEntryLagCap) return (0, LAG_ABOVE_CAP);
        if (entry.length != 1) return (0, ENTRY_COUNT);
        Reading calldata r = entry[0];
        if (r.seq < seen || r.seq - seen > lag) return (0, ENTRY_OUT_OF_RANGE);
        (bool dataOk, int64 lead) = readLead(r.data);
        if (!dataOk) return (0, BAD_DATA);
        int256 settleAt = int256(r.clock) + int256(uint256(length));
        if (settleAt > type(int64).max) return (0, BAD_DATA);
        state = pack(lead, r.seq, int64(settleAt), late);
    }

    /// @inheritdoc IRuleModule
    /// @dev Evidence is two readings with consecutive `seq`, the first before the settle time and the second at or
    ///      after it, the first not before the entry reading. The oracle signs one reading per `seq`, so nothing
    ///      lies between them: the second is the first at or after the settle time.
    function decide(bytes32, uint8 pick, bytes32 state, Reading[] calldata evidence)
        external
        pure
        returns (Outcome, bytes32, uint16)
    {
        (int64 entryLead, uint64 entrySeq, int64 settleAt, uint32 late) = unpack(state);
        if (evidence.length != 2) return (Outcome.NotYet, 0, EVIDENCE_COUNT);
        Reading calldata p = evidence[0];
        Reading calldata q = evidence[1];
        if (p.seq == type(uint64).max || q.seq != p.seq + 1 || p.seq < entrySeq) {
            return (Outcome.NotYet, 0, NOT_CONSECUTIVE);
        }
        if (!(p.clock < settleAt && q.clock >= settleAt)) return (Outcome.NotYet, 0, NOT_FIRST_AT_OR_AFTER);
        if (int256(q.clock) - int256(settleAt) > int256(uint256(late))) return (Outcome.Void, LATE_TICK, 0);
        (bool dataOk, int64 lead) = readLead(q.data);
        if (!dataOk) return (Outcome.NotYet, 0, BAD_DATA);
        return (outcome(pick, entryLead, lead), 0, 0);
    }

    /// @notice `rules::outcome` restated: Up wins if the line rose, Down if it fell, unchanged is level.
    function outcome(uint8 pick, int64 entryLead, int64 settleLead) public pure returns (Outcome) {
        if (settleLead == entryLead) return Outcome.Level;
        return ((settleLead > entryLead) == (pick == UP)) ? Outcome.Won : Outcome.Lost;
    }

    // ------------------------------------------------------------------------------------- encoding helpers

    function encodeTerms(uint32 length, uint64 readingSeen, uint32 entryLag, uint32 maxLate)
        external
        pure
        returns (bytes memory)
    {
        return abi.encode(length, readingSeen, entryLag, maxLate);
    }

    function encodeLead(int64 lead) external pure returns (bytes32) {
        return bytes32(uint256(int256(lead)));
    }

    /// @notice Terms as four ABI words; anything else, or a word too wide for its field, is not ok.
    function readTerms(bytes calldata terms)
        public
        pure
        returns (bool ok, uint32 length, uint64 seen, uint32 lag, uint32 late)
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

    /// @notice A lead as one ABI-encoded `int64`; a word outside its range is not ok.
    function readLead(bytes32 data) public pure returns (bool ok, int64 lead) {
        int256 v = int256(uint256(data));
        if (v < type(int64).min || v > type(int64).max) return (false, 0);
        return (true, int64(v));
    }

    function pack(int64 lead, uint64 seq, int64 settleAt, uint32 late) public pure returns (bytes32) {
        return bytes32(
            uint256(uint64(lead)) | (uint256(seq) << 64) | (uint256(uint64(settleAt)) << 128) | (uint256(late) << 192)
        );
    }

    function unpack(bytes32 state) public pure returns (int64 lead, uint64 seq, int64 settleAt, uint32 late) {
        uint256 s = uint256(state);
        lead = int64(uint64(s));
        seq = uint64(s >> 64);
        settleAt = int64(uint64(s >> 128));
        late = uint32(s >> 192);
    }
}
