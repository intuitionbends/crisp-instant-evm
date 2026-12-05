// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {InstantVault} from "../../src/InstantVault.sol";
import {Reading} from "../../src/RuleModule.sol";
import {MockUSDT, MockSmartAccount} from "../utils/Mocks.sol";

/// @notice Drives the vault through random sequences of every state-changing function, as the operator, the
///         players, the admin, the guardian and outsiders would, on two modules side by side: module 1 (the line
///         game) and module 2, a toy that answers won, lost, tied or void as its evidence reading says. It keeps a
///         shadow ledger worked out independently of the contract, and counts any attack that succeeds.
contract Handler is Test {
    uint256 internal constant CENT = 1e16;
    uint256 internal constant USDT = 1e18;
    uint256 internal constant N = 4;
    uint256 public constant DAILY_LIMIT = 1_500 * USDT;
    uint32 internal constant UPDOWN = 1;
    uint32 internal constant TOY = 2;
    uint32 internal constant LATE = 20;
    bytes32 internal constant TOY_STATE = bytes32(uint256(7));
    int64 internal constant SETTLE_AT = 630; // every Up/Down trade opens at clock 600 for 30 seconds

    InstantVault public vault;
    MockUSDT public usdt;
    address public admin;
    address public operator;
    address public guardian;
    address public feeRecipient;
    address public houseSink = makeAddr("houseSink");
    uint256 internal oracleKey;

    address[N] public actors;
    uint256[N] internal sessionKeys;
    address[N] internal sessions;

    // Shadow ledger, in wei.
    mapping(address => uint256) public shadowBalance;
    mapping(address => uint256) public shadowOpen;
    mapping(address => uint256) public shadowLiability;
    mapping(address => uint256) public ghostOut; // sent to the actor by withdraw or exit
    uint256 public ghostHouseOut;
    uint256 public ghostFeesOut;
    uint256 public ghostDonated;
    uint256 public shadowFees;
    uint256 public attacksSucceeded;

    /// An open trade as the handler tracks it: the vault's record, and module 1's entry line.
    struct Open {
        bytes32 id;
        InstantVault.TradeRecord rec;
        int64 entryLine;
    }

    Open[] internal opens;
    // The last trade opened and the last trade settled, kept for replay attempts.
    InstantVault.Fill internal lastItem;
    InstantVault.SignedReading internal lastEntry;
    bool internal haveLast;
    Open internal lastSettled;
    bool internal haveSettled;
    mapping(bytes32 => uint64) internal nextSeq;
    uint256 internal nonce;
    mapping(string => uint256) public trades;

    constructor(
        InstantVault vault_,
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
            // Half the players are smart players, half ordinary wallets.
            address wallet = i % 2 == 0 ? owner : address(new MockSmartAccount(owner));
            actors[i] = wallet;
            (sessions[i], sessionKeys[i]) = makeAddrAndKey(string.concat("session", vm.toString(i)));
            usdt.mint(wallet, 1_000_000 * USDT);
            vm.prank(wallet);
            usdt.approve(address(vault), type(uint256).max);

            InstantVault.Permission memory p = InstantVault.Permission({
                wallet: wallet,
                sessionKey: sessions[i],
                balanceCap: 100_000 * USDT,
                perTradeMax: 1_000 * USDT,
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
        returns (InstantVault.SignedReading memory)
    {
        Reading memory r = Reading({marketId: m, seq: s, clock: clock, line: data});
        return InstantVault.SignedReading({reading: r, signature: _sign(oracleKey, vault.hashReading(r))});
    }

    function _line(int64 line) internal pure returns (bytes32) {
        return bytes32(uint256(int256(line)));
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

    function _updownState(int64 line, uint64 s) internal pure returns (bytes32) {
        return bytes32(
            uint256(uint64(line)) | (uint256(s) << 64) | (uint256(uint64(SETTLE_AT)) << 128) | (uint256(LATE) << 192)
        );
    }

    /// The engine's rule, worked out here and not by the contract: fee down to the cent, payout on the rest.
    function _amounts(InstantVault.TradeRecord memory c)
        internal
        pure
        returns (uint256 fee, uint256 pay, uint256 liab)
    {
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
    /// 2 tied, 3 void). Module 1: a reading pair straddling 630, the second `late` seconds past it. Toy: one
    /// reading naming the outcome.
    function _evidence(Open memory o, int64 line, uint256 late, uint256 toyOutcome)
        internal
        returns (InstantVault.SignedReading[] memory rs, uint256[] memory idx, uint256 expect)
    {
        bytes32 m = o.rec.marketId;
        uint64 s = nextSeq[m];
        if (o.rec.module == TOY) {
            nextSeq[m] = s + 1;
            rs = new InstantVault.SignedReading[](1);
            rs[0] = _signed(m, s, 0, bytes32(toyOutcome & 3));
            return (rs, _idx(0), toyOutcome & 3);
        }
        nextSeq[m] = s + 2;
        rs = new InstantVault.SignedReading[](2);
        rs[0] = _signed(m, s, SETTLE_AT - 1, _line(o.entryLine));
        rs[1] = _signed(m, s + 1, SETTLE_AT + int64(uint64(late)), _line(line));
        idx = _idx(0, 1);
        if (late > LATE) expect = 3;
        else if (line == o.entryLine) expect = 2;
        else expect = ((line > o.entryLine) == (o.rec.side == 0)) ? 0 : 1;
    }

    /// Moves the shadow ledger for a trade that came out `expect`.
    function _book(Open memory o, uint256 expect) internal {
        (uint256 fee, uint256 pay, uint256 liab) = _amounts(o.rec);
        address a = o.rec.wallet;
        shadowOpen[a] -= uint256(o.rec.stakeUnits) * CENT;
        shadowLiability[a] -= liab * CENT;
        if (expect == 0) {
            shadowBalance[a] += pay * CENT;
            shadowFees += fee * CENT;
        } else if (expect == 1) {
            shadowFees += fee * CENT;
        } else {
            shadowBalance[a] += uint256(o.rec.stakeUnits) * CENT;
        }
    }

    // ------------------------------------------------------------------------------------------ actions

    function deposit(uint256 who, uint256 amount) external {
        if (_paused()) return;
        uint256 i = who % N;
        address a = actors[i];
        uint256 held = vault.balanceOf(a) + shadowOpen[a];
        uint256 cap = 100_000 * USDT;
        if (held >= cap) return;
        amount = _bound(amount, 1, cap - held);
        vm.prank(operator);
        vault.deposit(a, sessions[i], amount);
        shadowBalance[a] += amount;
        trades["deposit"]++;
    }

    function open(
        uint256 who,
        uint8 sideSeed,
        uint256 stakeSeed,
        uint256 priceSeed,
        uint256 feeSeed,
        int64 line,
        uint8 kind
    ) external {
        if (_paused()) return;
        uint256 i = who % N;
        address a = actors[i];
        // Spread evenly up to the per-trade maximum (1,000 USDT); the fuzzer alone favours tiny stakes.
        uint256 stakeCents = stakeSeed % 100_000 + 1;
        if (shadowBalance[a] < stakeCents * CENT) {
            // The operator tops the balance up first, as the engine does when it runs low.
            uint256 top = stakeCents * CENT - shadowBalance[a];
            if (shadowBalance[a] + shadowOpen[a] + top > 100_000 * USDT) return;
            vm.prank(operator);
            vault.deposit(a, sessions[i], top);
            shadowBalance[a] += top;
        }
        (,, uint16 ceiling,) = vault.state();
        bool toy = kind % 3 == 2;
        bytes32 m = toy ? keccak256("toy") : (kind % 3 == 1 ? keccak256("m1") : keccak256("m0"));
        uint64 s = nextSeq[m]++;
        int64 entryLine = int64(_bound(line, -50_000, 50_000));
        (,,, uint32 epoch,,,) = vault.players(a);
        InstantVault.TradeRecord memory rec = InstantVault.TradeRecord({
            wallet: a,
            module: toy ? TOY : UPDOWN,
            marketId: m,
            side: toy ? sideSeed % 4 : sideSeed % 2,
            stakeUnits: uint64(stakeCents),
            priceX100: uint16(_bound(priceSeed, 101, 500)),
            feeBps: uint16(_bound(feeSeed, 0, ceiling)),
            epoch: epoch,
            state: toy ? TOY_STATE : _updownState(entryLine, s)
        });
        _openTrade(i, rec, s, entryLine);
    }

    function _order(InstantVault.TradeRecord memory rec, uint64 s) internal returns (InstantVault.Order memory) {
        return InstantVault.Order({
            wallet: rec.wallet,
            module: rec.module,
            marketId: rec.marketId,
            side: rec.side,
            stake: uint256(rec.stakeUnits) * CENT,
            minPriceX100: 101,
            maxFeeBps: 500,
            terms: rec.module == TOY ? bytes("") : abi.encode(uint32(30), s, uint32(3), LATE),
            nonce: ++nonce,
            deadline: uint64(vm.getBlockTimestamp() + 60)
        });
    }

    function _openTrade(uint256 i, InstantVault.TradeRecord memory rec, uint64 s, int64 entryLine) internal {
        (,, uint256 liab) = _amounts(rec);
        (uint256 free,) = vault.house();
        if (free < liab * CENT) return;

        InstantVault.Order memory it = _order(rec, s);
        InstantVault.Fill[] memory items = new InstantVault.Fill[](1);
        items[0] = InstantVault.Fill({
            order: it,
            signature: _sign(sessionKeys[i], vault.hashOrder(it)),
            priceX100: rec.priceX100,
            feeBps: rec.feeBps,
            entry: _idx(0)
        });
        InstantVault.SignedReading[] memory rs = new InstantVault.SignedReading[](1);
        rs[0] = _signed(rec.marketId, s, 600, _line(entryLine));
        vm.prank(operator);
        vault.openTrades(items, rs);
        bytes32 id = vault.hashOrder(it);
        if (vault.trades(id) == bytes32(0)) {
            // Rejected (the daily loss limit, here): nothing of it may have been taken.
            trades["openRejected"]++;
            return;
        }
        if (vault.trades(id) != keccak256(abi.encode(rec))) attacksSucceeded++; // stored something unexpected
        lastItem = items[0];
        lastEntry = rs[0];
        haveLast = true;

        address a = rec.wallet;
        opens.push(Open({id: id, rec: rec, entryLine: entryLine}));
        shadowBalance[a] -= uint256(rec.stakeUnits) * CENT;
        shadowOpen[a] += uint256(rec.stakeUnits) * CENT;
        shadowLiability[a] += liab * CENT;
        trades[rec.module == TOY ? "openToy" : "open"]++;
    }

    function settle(uint256 side, int64 line, uint256 late, uint256 toyOutcome) external {
        if (opens.length == 0) return;
        uint256 k = side % opens.length;
        Open memory o = opens[k];
        line = int64(_bound(line, -50_000, 50_000));
        (InstantVault.SignedReading[] memory rs, uint256[] memory idx, uint256 expect) =
            _evidence(o, line, _bound(late, 0, 25), toyOutcome);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: o.id, trade: o.rec, evidence: idx});
        vm.prank(operator);
        vault.settleTrades(items, rs);
        _book(o, expect);
        lastSettled = o;
        haveSettled = true;
        _remove(k);
        trades[expect == 3 ? "settleVoid" : "settle"]++;
    }

    // ------------------------------------------------------------------------------------ replays and griefing

    /// The operator resends a batch that already landed. Nothing may move.
    function replayOpen() external {
        if (!haveLast || _paused()) return;
        address a = lastItem.order.wallet;
        uint256 balanceBefore = vault.balanceOf(a);
        (uint256 freeBefore,) = vault.house();
        InstantVault.Fill[] memory items = new InstantVault.Fill[](1);
        items[0] = lastItem;
        InstantVault.SignedReading[] memory rs = new InstantVault.SignedReading[](1);
        rs[0] = lastEntry;
        vm.prank(operator);
        vault.openTrades(items, rs);
        (uint256 freeAfter,) = vault.house();
        if (vault.balanceOf(a) != balanceBefore || freeAfter != freeBefore) attacksSucceeded++;
        trades["replayOpen"]++;
    }

    /// The operator resends a settle that already landed, with a different result. Nothing may move.
    function replaySettle(int64 line, uint256 toyOutcome) external {
        if (!haveSettled) return;
        Open memory o = lastSettled;
        address a = o.rec.wallet;
        uint256 balanceBefore = vault.balanceOf(a);
        (uint128 feesBefore,,,) = vault.state();
        (InstantVault.SignedReading[] memory rs, uint256[] memory idx,) =
            _evidence(o, int64(_bound(line, -50_000, 50_000)), 0, toyOutcome);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: o.id, trade: o.rec, evidence: idx});
        vm.prank(operator);
        vault.settleTrades(items, rs); // must not revert: skipped
        (uint128 feesAfter,,,) = vault.state();
        if (vault.balanceOf(a) != balanceBefore || feesAfter != feesBefore) attacksSucceeded++;
        trades["replaySettle"]++;
    }

    /// A player empties their balance just before a batch with someone else's order lands. The other order must
    /// still open, and the griefer's must be rejected without taking anything.
    function griefBatch(uint256 griefer, uint256 stakeSeed) external {
        if (_paused()) return;
        uint256 gi = griefer % N;
        uint256 vi = (gi + 1) % N;
        address g = actors[gi];
        address v = actors[vi];
        uint256 stakeCents = _bound(stakeSeed, 1, 1_000);
        // The victim needs balance for the trade, and room under the cap and the daily limit.
        if (shadowBalance[v] < stakeCents * CENT) return;
        (, uint48 vOpen,,,, uint32 vDay, int64 vLoss) = vault.players(v);
        int256 lossToday = vDay == vault.today() && vLoss > 0 ? int256(vLoss) : int256(0);
        if (lossToday + int256(uint256(vOpen) + stakeCents) > int256(DAILY_LIMIT / CENT)) return;
        (uint256 free,) = vault.house();
        if (free < stakeCents * CENT * 4) return;

        bytes32 m = keccak256("m0");
        uint64 s = nextSeq[m]++;
        (,,, uint32 epoch,,,) = vault.players(v);
        InstantVault.TradeRecord memory rec = InstantVault.TradeRecord({
            wallet: v,
            module: UPDOWN,
            marketId: m,
            side: 0,
            stakeUnits: uint64(stakeCents),
            priceX100: 190,
            feeBps: 0,
            epoch: epoch,
            state: _updownState(0, s)
        });
        InstantVault.TradeRecord memory gRec = InstantVault.TradeRecord({
            wallet: g,
            module: UPDOWN,
            marketId: m,
            side: 0,
            stakeUnits: uint64(_min(stakeCents + shadowBalance[g] / CENT + 1, 100_000)),
            priceX100: 190,
            feeBps: 0,
            epoch: 0,
            state: 0
        });
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _griefItem(gi, _order(gRec, s));
        items[1] = _griefItem(vi, _order(rec, s));
        InstantVault.SignedReading[] memory rs = new InstantVault.SignedReading[](1);
        rs[0] = _signed(m, s, 600, _line(0));

        if (shadowBalance[g] != 0) {
            vm.prank(g);
            vault.withdraw(g, type(uint256).max);
            ghostOut[g] += shadowBalance[g];
            shadowBalance[g] = 0;
        }
        vm.prank(operator);
        vault.openTrades(items, rs);
        if (vault.trades(vault.hashOrder(items[0].order)) != bytes32(0)) attacksSucceeded++;
        bytes32 vid = vault.hashOrder(items[1].order);
        if (vault.trades(vid) == bytes32(0)) {
            attacksSucceeded++; // the griefer stopped someone else's order
            return;
        }
        (,, uint256 liab) = _amounts(rec);
        opens.push(Open({id: vid, rec: rec, entryLine: 0}));
        shadowBalance[v] -= stakeCents * CENT;
        shadowOpen[v] += stakeCents * CENT;
        shadowLiability[v] += liab * CENT;
        trades["griefBatch"]++;
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _griefItem(uint256 i, InstantVault.Order memory it) internal view returns (InstantVault.Fill memory) {
        return InstantVault.Fill({
            order: it,
            signature: _sign(sessionKeys[i], vault.hashOrder(it)),
            priceX100: 190,
            feeBps: 0,
            entry: _idx(0)
        });
    }

    function voidTrade(uint256 side, uint256 reasonSeed) external {
        if (opens.length == 0) return;
        uint256 k = side % opens.length;
        Open memory o = opens[k];
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: o.id, trade: o.rec, reason: bytes32(reasonSeed | 1)});
        vm.prank(operator);
        vault.voidTrades(items);
        _book(o, 3);
        _remove(k);
        trades["void"]++;
    }

    function withdraw(uint256 who, uint256 amount, bool byOperator) external {
        address a = actors[who % N];
        if (shadowBalance[a] == 0) return;
        amount = _bound(amount, 1, shadowBalance[a]);
        vm.prank(byOperator ? operator : a);
        vault.withdraw(a, amount);
        shadowBalance[a] -= amount;
        ghostOut[a] += amount;
        trades["withdraw"]++;
    }

    function exit(uint256 who) external {
        address a = actors[who % N];
        uint256 amount = shadowBalance[a] + shadowOpen[a];
        if (amount == 0) return;
        _warp(vault.silenceSeconds());
        vm.prank(a);
        vault.exit();
        ghostOut[a] += amount;
        shadowBalance[a] = 0;
        shadowOpen[a] = 0;
        shadowLiability[a] = 0;
        for (uint256 k = opens.length; k > 0; --k) {
            if (opens[k - 1].rec.wallet == a) _remove(k - 1);
        }
        trades["exit"]++;
    }

    function fundHouse(uint256 amount) external {
        amount = _bound(amount, 1, 10_000 * USDT);
        usdt.mint(admin, amount);
        vm.prank(admin);
        vault.fundHouse(amount);
        trades["fundHouse"]++;
    }

    function withdrawHouse(uint256 amount) external {
        (uint256 free,) = vault.house();
        // Keep 20,000 USDT so the house can still take large trades; otherwise only tiny ones would open.
        if (free <= 20_000 * USDT) return;
        amount = _bound(amount, 1, free - 20_000 * USDT);
        vm.prank(admin);
        vault.withdrawHouse(houseSink, amount);
        ghostHouseOut += amount;
        trades["withdrawHouse"]++;
    }

    function withdrawFees(address anyone) external {
        uint256 f = shadowFees;
        vm.prank(anyone);
        vault.withdrawFees();
        ghostFeesOut += f;
        shadowFees = 0;
        trades["withdrawFees"]++;
    }

    function setFeeBps(uint256 bps) external {
        uint16 v = uint16(_bound(bps, 0, vault.feeLimitBps()));
        vm.prank(admin);
        vault.setFeeBps(v);
        trades["setFeeBps"]++;
    }

    function pauseOrUnpause(uint256 seed) external {
        bool p = seed % 4 == 0; // pause now and then, unpause more often
        vm.prank(p ? guardian : admin);
        if (p) vault.pause();
        else vault.unpause();
        trades["pause"]++;
    }

    function warp(uint256 secs) external {
        _warp(_bound(secs, 1, 3 days));
        trades["warp"]++;
    }

    /// Someone sends the token straight to the vault: it belongs to nobody and must not break accounting.
    function donate(uint256 amount) external {
        amount = _bound(amount, 1, 1_000 * USDT);
        usdt.mint(address(this), amount);
        usdt.transfer(address(vault), amount);
        ghostDonated += amount;
        trades["donate"]++;
    }

    // ------------------------------------------------------------------------------------------ attacks

    /// Anyone but the owner or the operator tries to move a player's balance. Must always fail.
    function attackWithdraw(uint256 attackerSeed, uint256 victim, uint256 amount) external {
        address v = actors[victim % N];
        address[4] memory who = [admin, guardian, feeRecipient, actors[(victim % N + 1) % N]];
        address attacker = who[attackerSeed % 4];
        vm.prank(attacker);
        try vault.withdraw(v, _bound(amount, 0, shadowBalance[v])) {
            attacksSucceeded++;
        } catch {}
        trades["attackWithdraw"]++;
    }

    /// The admin tries to take more than the free house pool (locked money, balances or fees). Must fail.
    function attackWithdrawHouse(uint256 extra) external {
        (uint256 free,) = vault.house();
        vm.prank(admin);
        try vault.withdrawHouse(admin, free + _bound(extra, 1, 1_000_000 * USDT)) {
            attacksSucceeded++;
        } catch {}
        trades["attackWithdrawHouse"]++;
    }

    /// The operator settles an open trade with its record altered in the house's favour, or under the other
    /// module (which would decide it by different rules). Must fail.
    function attackForgedSettle(uint256 side, uint256 field, uint256 toyOutcome) external {
        if (opens.length == 0) return;
        Open memory o = opens[side % opens.length];
        Open memory forged = Open({id: o.id, rec: o.rec, entryLine: o.entryLine});
        InstantVault.TradeRecord memory r = InstantVault.TradeRecord({
            wallet: o.rec.wallet,
            module: o.rec.module,
            marketId: o.rec.marketId,
            side: o.rec.side,
            stakeUnits: o.rec.stakeUnits,
            priceX100: o.rec.priceX100,
            feeBps: o.rec.feeBps,
            epoch: o.rec.epoch,
            state: o.rec.state
        });
        uint256 f = field % 5;
        if (f == 0) r.priceX100 = r.priceX100 == 101 ? 102 : 101;
        else if (f == 1) r.side = r.side ^ 1;
        else if (f == 2) r.state = bytes32(uint256(r.state) ^ 1);
        else if (f == 3) r.wallet = admin;
        else r.module = r.module == UPDOWN ? TOY : UPDOWN;
        forged.rec = r;
        (InstantVault.SignedReading[] memory rs, uint256[] memory idx,) = _evidence(forged, 1, 0, toyOutcome);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: o.id, trade: r, evidence: idx});
        vm.prank(operator);
        try vault.settleTrades(items, rs) {
            attacksSucceeded++;
        } catch {}
        trades["attackForgedSettle"]++;
    }
}
