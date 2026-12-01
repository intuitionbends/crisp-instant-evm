// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {UpDownVault} from "../../src/UpDownVault.sol";
import {Reading} from "../../src/RuleModule.sol";
import {MockUSDT, MockSmartAccount} from "../utils/Mocks.sol";

/// @notice Drives the vault through random sequences of every state-changing function, as the operator, the
///         players, the admin, the guardian and outsiders would, on two modules side by side: module 1 (the line
///         game) and module 2, a toy that answers won, lost, level or void as its evidence reading says. It keeps a
///         shadow ledger worked out independently of the contract, and counts any attack that succeeds.
contract Handler is Test {
    uint256 internal constant CENT = 1e16;
    uint256 internal constant USDT = 1e18;
    uint256 internal constant N = 4;
    uint256 public constant DAILY_LIMIT = 1_500 * USDT;
    uint32 internal constant LINE = 1;
    uint32 internal constant TOY = 2;
    uint32 internal constant LATE = 20;
    bytes32 internal constant TOY_STATE = bytes32(uint256(7));
    int64 internal constant SETTLE_AT = 630; // every line call opens at clock 600 for 30 seconds

    UpDownVault public vault;
    MockUSDT public usdt;
    address public admin;
    address public operator;
    address public guardian;
    address public feeRecipient;
    address public houseSink = makeAddr("houseSink");
    uint256 internal oracleKey;

    address[N] public actors;
    uint256[N] internal deviceKeys;
    address[N] internal devices;

    // Shadow ledger, in wei.
    mapping(address => uint256) public shadowFloat;
    mapping(address => uint256) public shadowOpen;
    mapping(address => uint256) public shadowLiability;
    mapping(address => uint256) public ghostOut; // sent to the actor by recall or exit
    uint256 public ghostHouseOut;
    uint256 public ghostFeesOut;
    uint256 public ghostDonated;
    uint256 public shadowFees;
    uint256 public attacksSucceeded;

    /// An open call as the handler tracks it: the vault's record, and module 1's entry lead.
    struct Open {
        bytes32 id;
        UpDownVault.CallRecord rec;
        int64 entryLead;
    }

    Open[] internal opens;
    // The last call opened and the last call settled, kept for replay attempts.
    UpDownVault.OpenItem internal lastItem;
    UpDownVault.SignedReading internal lastEntry;
    bool internal haveLast;
    Open internal lastSettled;
    bool internal haveSettled;
    mapping(bytes32 => uint64) internal nextSeq;
    uint256 internal nonce;
    mapping(string => uint256) public calls;

    constructor(
        UpDownVault vault_,
        MockUSDT usdt_,
        address admin_,
        address operator_,
        address guardian_,
        address feeRecipient_,
        uint256 oracleKey_
    ) {
        vault = vault_;
        usdt = usdt_;
        admin = admin_;
        operator = operator_;
        guardian = guardian_;
        feeRecipient = feeRecipient_;
        oracleKey = oracleKey_;

        for (uint256 i; i < N; ++i) {
            (address owner, uint256 ownerKey) = makeAddrAndKey(string.concat("player", vm.toString(i)));
            // Half the players are smart accounts, half ordinary wallets.
            address acct = i % 2 == 0 ? owner : address(new MockSmartAccount(owner));
            actors[i] = acct;
            (devices[i], deviceKeys[i]) = makeAddrAndKey(string.concat("device", vm.toString(i)));
            usdt.mint(acct, 1_000_000 * USDT);
            vm.prank(acct);
            usdt.approve(address(vault), type(uint256).max);

            UpDownVault.Permission memory p = UpDownVault.Permission({
                account: acct,
                deviceKey: devices[i],
                floatCap: 100_000 * USDT,
                perCallMax: 1_000 * USDT,
                dailyLossLimit: DAILY_LIMIT,
                validUntil: type(uint32).max,
                nonce: 1
            });
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerKey, vault.hashPermission(p));
            vm.prank(operator);
            vault.authorise(p, abi.encodePacked(r, s, v));
        }
        nextSeq[keccak256("m0")] = 1;
        nextSeq[keccak256("m1")] = 1;
        nextSeq[keccak256("toy")] = 1;
    }

    // ----------------------------------------------------------------------------------------- helpers

    function actorCount() external pure returns (uint256) {
        return N;
    }

    function openCount() external view returns (uint256) {
        return opens.length;
    }

    function openLiabilityTotal() external view returns (uint256 total) {
        for (uint256 i; i < opens.length; ++i) {
            (,, uint256 liab) = _amounts(opens[i].rec);
            total += liab * CENT;
        }
    }

    function _paused() internal view returns (bool p) {
        (,,, p) = vault.state();
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signed(bytes32 m, uint64 s, int64 clock, bytes32 data)
        internal
        view
        returns (UpDownVault.SignedReading memory)
    {
        Reading memory r = Reading({matchId: m, seq: s, clock: clock, data: data});
        return UpDownVault.SignedReading({reading: r, signature: _sign(oracleKey, vault.hashReading(r))});
    }

    function _lead(int64 lead) internal pure returns (bytes32) {
        return bytes32(uint256(int256(lead)));
    }

    function _idx(uint256 i) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = i;
    }

    function _idx(uint256 i, uint256 j) internal pure returns (uint256[] memory a) {
        a = new uint256[](2);
        a[0] = i;
        a[1] = j;
    }

    function _lineState(int64 lead, uint64 s) internal pure returns (bytes32) {
        return bytes32(
            uint256(uint64(lead)) | (uint256(s) << 64) | (uint256(uint64(SETTLE_AT)) << 128) | (uint256(LATE) << 192)
        );
    }

    /// The engine's rule, worked out here and not by the contract: fee down to the cent, payout on the rest.
    function _amounts(UpDownVault.CallRecord memory c) internal pure returns (uint256 fee, uint256 pay, uint256 liab) {
        fee = uint256(c.stakeUnits) * c.feeBps / 10_000;
        uint256 net = c.stakeUnits - fee;
        pay = net * c.priceX100 / 100;
        liab = pay - net;
    }

    function _remove(uint256 i) internal {
        opens[i] = opens[opens.length - 1];
        opens.pop();
    }

    function _warp(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
    }

    /// The evidence readings for settling `o`, and how the handler expects it to come out (0 won, 1 lost,
    /// 2 level, 3 void). Module 1: a reading pair straddling 630, the second `late` seconds past it. Toy: one
    /// reading naming the outcome.
    function _evidence(Open memory o, int64 lead, uint256 late, uint256 toyOutcome)
        internal
        returns (UpDownVault.SignedReading[] memory rs, uint256[] memory idx, uint256 expect)
    {
        bytes32 m = o.rec.matchId;
        uint64 s = nextSeq[m];
        if (o.rec.module == TOY) {
            nextSeq[m] = s + 1;
            rs = new UpDownVault.SignedReading[](1);
            rs[0] = _signed(m, s, 0, bytes32(toyOutcome & 3));
            return (rs, _idx(0), toyOutcome & 3);
        }
        nextSeq[m] = s + 2;
        rs = new UpDownVault.SignedReading[](2);
        rs[0] = _signed(m, s, SETTLE_AT - 1, _lead(o.entryLead));
        rs[1] = _signed(m, s + 1, SETTLE_AT + int64(uint64(late)), _lead(lead));
        idx = _idx(0, 1);
        if (late > LATE) expect = 3;
        else if (lead == o.entryLead) expect = 2;
        else expect = ((lead > o.entryLead) == (o.rec.pick == 0)) ? 0 : 1;
    }

    /// Moves the shadow ledger for a call that came out `expect`.
    function _book(Open memory o, uint256 expect) internal {
        (uint256 fee, uint256 pay, uint256 liab) = _amounts(o.rec);
        address a = o.rec.account;
        shadowOpen[a] -= uint256(o.rec.stakeUnits) * CENT;
        shadowLiability[a] -= liab * CENT;
        if (expect == 0) {
            shadowFloat[a] += pay * CENT;
            shadowFees += fee * CENT;
        } else if (expect == 1) {
            shadowFees += fee * CENT;
        } else {
            shadowFloat[a] += uint256(o.rec.stakeUnits) * CENT;
        }
    }

    // ------------------------------------------------------------------------------------------ actions

    function fill(uint256 who, uint256 amount) external {
        if (_paused()) return;
        uint256 i = who % N;
        address a = actors[i];
        uint256 held = vault.floatOf(a) + shadowOpen[a];
        uint256 cap = 100_000 * USDT;
        if (held >= cap) return;
        amount = _bound(amount, 1, cap - held);
        vm.prank(operator);
        vault.fill(a, devices[i], amount);
        shadowFloat[a] += amount;
        calls["fill"]++;
    }

    function open(
        uint256 who,
        uint8 pickSeed,
        uint256 stakeSeed,
        uint256 priceSeed,
        uint256 feeSeed,
        int64 lead,
        uint8 kind
    ) external {
        if (_paused()) return;
        uint256 i = who % N;
        address a = actors[i];
        // Spread evenly up to the per-call maximum (1,000 USDT); the fuzzer alone favours tiny stakes.
        uint256 stakeCents = stakeSeed % 100_000 + 1;
        if (shadowFloat[a] < stakeCents * CENT) {
            // The operator tops the float up first, as the engine does when it runs low.
            uint256 top = stakeCents * CENT - shadowFloat[a];
            if (shadowFloat[a] + shadowOpen[a] + top > 100_000 * USDT) return;
            vm.prank(operator);
            vault.fill(a, devices[i], top);
            shadowFloat[a] += top;
        }
        (,, uint16 ceiling,) = vault.state();
        bool toy = kind % 3 == 2;
        bytes32 m = toy ? keccak256("toy") : (kind % 3 == 1 ? keccak256("m1") : keccak256("m0"));
        uint64 s = nextSeq[m]++;
        int64 entryLead = int64(_bound(lead, -50_000, 50_000));
        (,,, uint32 epoch,,,) = vault.accounts(a);
        UpDownVault.CallRecord memory rec = UpDownVault.CallRecord({
            account: a,
            module: toy ? TOY : LINE,
            matchId: m,
            pick: toy ? pickSeed % 4 : pickSeed % 2,
            stakeUnits: uint64(stakeCents),
            priceX100: uint16(_bound(priceSeed, 101, 500)),
            feeBps: uint16(_bound(feeSeed, 0, ceiling)),
            epoch: epoch,
            state: toy ? TOY_STATE : _lineState(entryLead, s)
        });
        _openCall(i, rec, s, entryLead);
    }

    function _intent(UpDownVault.CallRecord memory rec, uint64 s) internal returns (UpDownVault.CallIntent memory) {
        return UpDownVault.CallIntent({
            account: rec.account,
            module: rec.module,
            matchId: rec.matchId,
            pick: rec.pick,
            stake: uint256(rec.stakeUnits) * CENT,
            minPriceX100: 101,
            maxFeeBps: 500,
            terms: rec.module == TOY ? bytes("") : abi.encode(uint32(30), s, uint32(3), LATE),
            nonce: ++nonce,
            deadline: uint64(vm.getBlockTimestamp() + 60)
        });
    }

    function _openCall(uint256 i, UpDownVault.CallRecord memory rec, uint64 s, int64 entryLead) internal {
        (,, uint256 liab) = _amounts(rec);
        (uint256 free,) = vault.house();
        if (free < liab * CENT) return;

        UpDownVault.CallIntent memory it = _intent(rec, s);
        UpDownVault.OpenItem[] memory items = new UpDownVault.OpenItem[](1);
        items[0] = UpDownVault.OpenItem({
            intent: it,
            signature: _sign(deviceKeys[i], vault.hashIntent(it)),
            priceX100: rec.priceX100,
            feeBps: rec.feeBps,
            entry: _idx(0)
        });
        UpDownVault.SignedReading[] memory rs = new UpDownVault.SignedReading[](1);
        rs[0] = _signed(rec.matchId, s, 600, _lead(entryLead));
        vm.prank(operator);
        vault.openCalls(items, rs);
        bytes32 id = vault.hashIntent(it);
        if (vault.calls(id) == bytes32(0)) {
            // Rejected (the daily loss limit, here): nothing of it may have been taken.
            calls["openRejected"]++;
            return;
        }
        if (vault.calls(id) != keccak256(abi.encode(rec))) attacksSucceeded++; // stored something unexpected
        lastItem = items[0];
        lastEntry = rs[0];
        haveLast = true;

        address a = rec.account;
        opens.push(Open({id: id, rec: rec, entryLead: entryLead}));
        shadowFloat[a] -= uint256(rec.stakeUnits) * CENT;
        shadowOpen[a] += uint256(rec.stakeUnits) * CENT;
        shadowLiability[a] += liab * CENT;
        calls[rec.module == TOY ? "openToy" : "open"]++;
    }

    function settle(uint256 pick, int64 lead, uint256 late, uint256 toyOutcome) external {
        if (opens.length == 0) return;
        uint256 k = pick % opens.length;
        Open memory o = opens[k];
        lead = int64(_bound(lead, -50_000, 50_000));
        (UpDownVault.SignedReading[] memory rs, uint256[] memory idx, uint256 expect) =
            _evidence(o, lead, _bound(late, 0, 25), toyOutcome);
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: o.id, call: o.rec, evidence: idx});
        vm.prank(operator);
        vault.settleCalls(items, rs);
        _book(o, expect);
        lastSettled = o;
        haveSettled = true;
        _remove(k);
        calls[expect == 3 ? "settleVoid" : "settle"]++;
    }

    // ------------------------------------------------------------------------------------ replays and griefing

    /// The operator resends a batch that already landed. Nothing may move.
    function replayOpen() external {
        if (!haveLast || _paused()) return;
        address a = lastItem.intent.account;
        uint256 floatBefore = vault.floatOf(a);
        (uint256 freeBefore,) = vault.house();
        UpDownVault.OpenItem[] memory items = new UpDownVault.OpenItem[](1);
        items[0] = lastItem;
        UpDownVault.SignedReading[] memory rs = new UpDownVault.SignedReading[](1);
        rs[0] = lastEntry;
        vm.prank(operator);
        vault.openCalls(items, rs);
        (uint256 freeAfter,) = vault.house();
        if (vault.floatOf(a) != floatBefore || freeAfter != freeBefore) attacksSucceeded++;
        calls["replayOpen"]++;
    }

    /// The operator resends a settle that already landed, with a different result. Nothing may move.
    function replaySettle(int64 lead, uint256 toyOutcome) external {
        if (!haveSettled) return;
        Open memory o = lastSettled;
        address a = o.rec.account;
        uint256 floatBefore = vault.floatOf(a);
        (uint128 feesBefore,,,) = vault.state();
        (UpDownVault.SignedReading[] memory rs, uint256[] memory idx,) =
            _evidence(o, int64(_bound(lead, -50_000, 50_000)), 0, toyOutcome);
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: o.id, call: o.rec, evidence: idx});
        vm.prank(operator);
        vault.settleCalls(items, rs); // must not revert: skipped
        (uint128 feesAfter,,,) = vault.state();
        if (vault.floatOf(a) != floatBefore || feesAfter != feesBefore) attacksSucceeded++;
        calls["replaySettle"]++;
    }

    /// A player empties their float just before a batch with someone else's call lands. The other call must
    /// still open, and the griefer's must be rejected without taking anything.
    function griefBatch(uint256 griefer, uint256 stakeSeed) external {
        if (_paused()) return;
        uint256 gi = griefer % N;
        uint256 vi = (gi + 1) % N;
        address g = actors[gi];
        address v = actors[vi];
        uint256 stakeCents = _bound(stakeSeed, 1, 1_000);
        // The victim needs float for the call, and room under the cap and the daily limit.
        if (shadowFloat[v] < stakeCents * CENT) return;
        (, uint48 vOpen,,,, uint32 vDay, int64 vLoss) = vault.accounts(v);
        int256 lossToday = vDay == vault.today() && vLoss > 0 ? int256(vLoss) : int256(0);
        if (lossToday + int256(uint256(vOpen) + stakeCents) > int256(DAILY_LIMIT / CENT)) return;
        (uint256 free,) = vault.house();
        if (free < stakeCents * CENT * 4) return;

        bytes32 m = keccak256("m0");
        uint64 s = nextSeq[m]++;
        (,,, uint32 epoch,,,) = vault.accounts(v);
        UpDownVault.CallRecord memory rec = UpDownVault.CallRecord({
            account: v,
            module: LINE,
            matchId: m,
            pick: 0,
            stakeUnits: uint64(stakeCents),
            priceX100: 190,
            feeBps: 0,
            epoch: epoch,
            state: _lineState(0, s)
        });
        UpDownVault.CallRecord memory gRec = UpDownVault.CallRecord({
            account: g,
            module: LINE,
            matchId: m,
            pick: 0,
            stakeUnits: uint64(_min(stakeCents + shadowFloat[g] / CENT + 1, 100_000)),
            priceX100: 190,
            feeBps: 0,
            epoch: 0,
            state: 0
        });
        UpDownVault.OpenItem[] memory items = new UpDownVault.OpenItem[](2);
        items[0] = _griefItem(gi, _intent(gRec, s));
        items[1] = _griefItem(vi, _intent(rec, s));
        UpDownVault.SignedReading[] memory rs = new UpDownVault.SignedReading[](1);
        rs[0] = _signed(m, s, 600, _lead(0));

        if (shadowFloat[g] != 0) {
            vm.prank(g);
            vault.recall(g, type(uint256).max);
            ghostOut[g] += shadowFloat[g];
            shadowFloat[g] = 0;
        }
        vm.prank(operator);
        vault.openCalls(items, rs);
        if (vault.calls(vault.hashIntent(items[0].intent)) != bytes32(0)) attacksSucceeded++;
        bytes32 vid = vault.hashIntent(items[1].intent);
        if (vault.calls(vid) == bytes32(0)) {
            attacksSucceeded++; // the griefer stopped someone else's call
            return;
        }
        (,, uint256 liab) = _amounts(rec);
        opens.push(Open({id: vid, rec: rec, entryLead: 0}));
        shadowFloat[v] -= stakeCents * CENT;
        shadowOpen[v] += stakeCents * CENT;
        shadowLiability[v] += liab * CENT;
        calls["griefBatch"]++;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _griefItem(uint256 i, UpDownVault.CallIntent memory it)
        internal
        view
        returns (UpDownVault.OpenItem memory)
    {
        return UpDownVault.OpenItem({
            intent: it,
            signature: _sign(deviceKeys[i], vault.hashIntent(it)),
            priceX100: 190,
            feeBps: 0,
            entry: _idx(0)
        });
    }

    function voidCall(uint256 pick, uint256 labelSeed) external {
        if (opens.length == 0) return;
        uint256 k = pick % opens.length;
        Open memory o = opens[k];
        UpDownVault.VoidItem[] memory items = new UpDownVault.VoidItem[](1);
        items[0] = UpDownVault.VoidItem({id: o.id, call: o.rec, label: bytes32(labelSeed | 1)});
        vm.prank(operator);
        vault.voidCalls(items);
        _book(o, 3);
        _remove(k);
        calls["void"]++;
    }

    function recall(uint256 who, uint256 amount, bool byOperator) external {
        address a = actors[who % N];
        if (shadowFloat[a] == 0) return;
        amount = _bound(amount, 1, shadowFloat[a]);
        vm.prank(byOperator ? operator : a);
        vault.recall(a, amount);
        shadowFloat[a] -= amount;
        ghostOut[a] += amount;
        calls["recall"]++;
    }

    function exit(uint256 who) external {
        address a = actors[who % N];
        uint256 amount = shadowFloat[a] + shadowOpen[a];
        if (amount == 0) return;
        _warp(vault.silenceSeconds());
        vm.prank(a);
        vault.exit();
        ghostOut[a] += amount;
        shadowFloat[a] = 0;
        shadowOpen[a] = 0;
        shadowLiability[a] = 0;
        for (uint256 k = opens.length; k > 0; --k) {
            if (opens[k - 1].rec.account == a) _remove(k - 1);
        }
        calls["exit"]++;
    }

    function fundHouse(uint256 amount) external {
        amount = _bound(amount, 1, 10_000 * USDT);
        usdt.mint(admin, amount);
        vm.prank(admin);
        vault.fundHouse(amount);
        calls["fundHouse"]++;
    }

    function withdrawHouse(uint256 amount) external {
        (uint256 free,) = vault.house();
        // Keep 20,000 USDT so the house can still take large calls; otherwise only tiny ones would open.
        if (free <= 20_000 * USDT) return;
        amount = _bound(amount, 1, free - 20_000 * USDT);
        vm.prank(admin);
        vault.withdrawHouse(houseSink, amount);
        ghostHouseOut += amount;
        calls["withdrawHouse"]++;
    }

    function withdrawFees(address anyone) external {
        uint256 f = shadowFees;
        vm.prank(anyone);
        vault.withdrawFees();
        ghostFeesOut += f;
        shadowFees = 0;
        calls["withdrawFees"]++;
    }

    function setFeeBps(uint256 bps) external {
        uint16 v = uint16(_bound(bps, 0, vault.feeLimitBps()));
        vm.prank(admin);
        vault.setFeeBps(v);
        calls["setFeeBps"]++;
    }

    function pauseOrUnpause(uint256 seed) external {
        bool p = seed % 4 == 0; // pause now and then, unpause more often
        vm.prank(p ? guardian : admin);
        if (p) vault.pause();
        else vault.unpause();
        calls["pause"]++;
    }

    function warp(uint256 secs) external {
        _warp(_bound(secs, 1, 3 days));
        calls["warp"]++;
    }

    /// Someone sends the token straight to the vault: it belongs to nobody and must not break accounting.
    function donate(uint256 amount) external {
        amount = _bound(amount, 1, 1_000 * USDT);
        usdt.mint(address(this), amount);
        usdt.transfer(address(vault), amount);
        ghostDonated += amount;
        calls["donate"]++;
    }

    // ------------------------------------------------------------------------------------------ attacks

    /// Anyone but the owner or the operator tries to move a player's float. Must always fail.
    function attackRecall(uint256 attackerSeed, uint256 victim, uint256 amount) external {
        address v = actors[victim % N];
        address[4] memory who = [admin, guardian, feeRecipient, actors[(victim % N + 1) % N]];
        address attacker = who[attackerSeed % 4];
        vm.prank(attacker);
        try vault.recall(v, _bound(amount, 0, shadowFloat[v])) {
            attacksSucceeded++;
        } catch {}
        calls["attackRecall"]++;
    }

    /// The admin tries to take more than the free house pool (locked money, floats or fees). Must fail.
    function attackWithdrawHouse(uint256 extra) external {
        (uint256 free,) = vault.house();
        vm.prank(admin);
        try vault.withdrawHouse(admin, free + _bound(extra, 1, 1_000_000 * USDT)) {
            attacksSucceeded++;
        } catch {}
        calls["attackWithdrawHouse"]++;
    }

    /// The operator settles an open call with its record altered in the house's favour, or under the other
    /// module (which would decide it by different rules). Must fail.
    function attackForgedSettle(uint256 pick, uint256 field, uint256 toyOutcome) external {
        if (opens.length == 0) return;
        Open memory o = opens[pick % opens.length];
        Open memory forged = Open({id: o.id, rec: o.rec, entryLead: o.entryLead});
        UpDownVault.CallRecord memory r = UpDownVault.CallRecord({
            account: o.rec.account,
            module: o.rec.module,
            matchId: o.rec.matchId,
            pick: o.rec.pick,
            stakeUnits: o.rec.stakeUnits,
            priceX100: o.rec.priceX100,
            feeBps: o.rec.feeBps,
            epoch: o.rec.epoch,
            state: o.rec.state
        });
        uint256 f = field % 5;
        if (f == 0) r.priceX100 = r.priceX100 == 101 ? 102 : 101;
        else if (f == 1) r.pick = r.pick ^ 1;
        else if (f == 2) r.state = bytes32(uint256(r.state) ^ 1);
        else if (f == 3) r.account = admin;
        else r.module = r.module == LINE ? TOY : LINE;
        forged.rec = r;
        (UpDownVault.SignedReading[] memory rs, uint256[] memory idx,) = _evidence(forged, 1, 0, toyOutcome);
        UpDownVault.SettleItem[] memory items = new UpDownVault.SettleItem[](1);
        items[0] = UpDownVault.SettleItem({id: o.id, call: r, evidence: idx});
        vm.prank(operator);
        try vault.settleCalls(items, rs) {
            attacksSucceeded++;
        } catch {}
        calls["attackForgedSettle"]++;
    }
}
