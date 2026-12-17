// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {InstantVault} from "../../src/InstantVault.sol";
import {Reading, Outcome} from "../../src/RuleModule.sol";
import {UpDownModule} from "../../src/modules/UpDownModule.sol";
import {MockUSDT, MockSmartAccount} from "./Mocks.sol";

/// @notice Shared fixture: a vault on a mock 18-decimal USDT with module 1 (the line game) registered at deploy, a
///         treasury, the default event's pool opened by the allocator, an EOA player and a smart-wallet player, each
///         with a session key, and helpers that sign permissions, orders and readings with Foundry's local keys.
abstract contract Base is Test {
    uint32 internal constant UPDOWN = 1; // module id of the line game
    uint32 internal constant LATE = 20; // the lateness limit players sign for (Dota's)
    uint32 internal constant LAG = 3; // the entry lag players sign for
    uint256 internal constant CENT = 1e16;
    uint256 internal constant USDT = 1e18;
    bytes32 internal constant MARKET = keccak256("dota:8123456789");
    bytes32 internal constant OTHER_MARKET = keccak256("dota:8000000001");
    /// The default event (the engine numbers its events; this is row 1001) and a second one.
    bytes32 internal constant EVENT = bytes32(uint256(1001));
    bytes32 internal constant OTHER_EVENT = bytes32(uint256(1002));
    /// What `setUp` puts in the treasury and, of that, in the default event's pool.
    uint256 internal constant TREASURY_START = 200_000 * USDT;
    uint256 internal constant POOL_START = 100_000 * USDT;

    InstantVault internal vault;
    UpDownModule internal updown;
    MockUSDT internal usdt;

    address internal admin = makeAddr("admin");
    address internal operator = makeAddr("operator");
    address internal guardian = makeAddr("guardian");
    address internal allocator = makeAddr("allocator");
    address internal feeRecipient = makeAddr("feeRecipient");
    uint256 internal oracleKey;
    address internal oracle;

    // An ordinary wallet player.
    uint256 internal aliceKey;
    address internal alice;
    uint256 internal aliceSessionKey;
    address internal aliceSession;

    // A smart-wallet player (ERC-1271), owned by bobOwner.
    uint256 internal bobOwnerKey;
    address internal bobOwner;
    address internal bob;
    uint256 internal bobSessionKey;
    address internal bobSession;

    uint64 internal seq = 100; // next reading sequence number
    uint256 internal orderNonce;

    function _config() internal view virtual returns (InstantVault.Config memory c) {
        c = InstantVault.Config({
            token: address(usdt),
            admin: admin,
            operator: operator,
            oracle: oracle,
            guardian: guardian,
            allocator: allocator,
            feeRecipient: feeRecipient,
            unit: CENT,
            feeLimitBps: 500,
            feeRoundsUp: false,
            silenceSeconds: 6 hours,
            dayOffsetSeconds: 8 hours,
            keyChangeDelay: 24 hours,
            moduleGasLimit: 200_000,
            walletDelaySeconds: 10 minutes
        });
    }

    function _modules() internal virtual returns (address[] memory m) {
        m = new address[](1);
        m[0] = address(updown);
    }

    function _newVault(InstantVault.Config memory c) internal returns (InstantVault) {
        return new InstantVault(c, _inits(_modules()));
    }

    /// The price ceiling (x100) every test module is registered with: 5.00x.
    uint16 internal constant PRICE_CAP = 500;

    /// Modules as the vault registers them at deploy, each with the tests' price ceiling.
    function _inits(address[] memory m) internal pure returns (InstantVault.ModuleInit[] memory inits) {
        inits = new InstantVault.ModuleInit[](m.length);
        for (uint256 i; i < m.length; ++i) {
            inits[i] = InstantVault.ModuleInit({impl: m[i], maxPriceX100: _ceiling(i)});
        }
    }

    /// The price ceiling of the module registered at deploy in position `i` (id `i + 1`).
    function _ceiling(uint256) internal pure virtual returns (uint16) {
        return PRICE_CAP;
    }

    function setUp() public virtual {
        vm.warp(1_795_000_000);
        usdt = new MockUSDT();
        (oracle, oracleKey) = makeAddrAndKey("oracle");
        (alice, aliceKey) = makeAddrAndKey("alice");
        (aliceSession, aliceSessionKey) = makeAddrAndKey("aliceSession");
        (bobOwner, bobOwnerKey) = makeAddrAndKey("bobOwner");
        (bobSession, bobSessionKey) = makeAddrAndKey("bobSession");
        bob = address(new MockSmartAccount(bobOwner));

        updown = new UpDownModule(120, 10);
        vault = _newVault(_config());

        usdt.mint(admin, 1_000_000 * USDT);
        vm.startPrank(admin);
        usdt.approve(address(vault), type(uint256).max);
        vault.fundHouse(TREASURY_START);
        vault.setFeeBps(100);
        vm.stopPrank();
        vm.prank(allocator);
        vault.openPool(EVENT, POOL_START);

        for (uint256 k; k < 2; ++k) {
            address who = k == 0 ? alice : bob;
            usdt.mint(who, 10_000 * USDT);
            vm.prank(who);
            usdt.approve(address(vault), type(uint256).max);
        }
    }

    // ------------------------------------------------------------------------------------------ signing

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _permission(address wallet, address session, uint64 nonce)
        internal
        view
        returns (InstantVault.Permission memory)
    {
        return InstantVault.Permission({
            wallet: wallet,
            sessionKey: session,
            balanceCap: 1_000 * USDT,
            perTradeMax: 100 * USDT,
            dailyLossLimit: 500 * USDT,
            validUntil: uint64(block.timestamp + 30 days),
            nonce: nonce
        });
    }

    function _authorise(InstantVault.Permission memory p, uint256 signerKey) internal {
        bytes memory sig = _sign(signerKey, vault.hashPermission(p));
        vm.prank(operator);
        vault.authorise(p, sig);
    }

    function _authoriseDefaults() internal {
        _authorise(_permission(alice, aliceSession, 1), aliceKey);
        _authorise(_permission(bob, bobSession, 1), bobOwnerKey);
    }

    function _deposit(address wallet, address session, uint256 amount) internal {
        vm.prank(operator);
        vault.deposit(wallet, session, amount);
    }

    function _line(int64 line) internal pure returns (bytes32) {
        return bytes32(uint256(int256(line)));
    }

    /// A reading of `marketId` in the default event, signed by the oracle.
    function _reading(bytes32 marketId, uint64 s, int32 clock, int64 line)
        internal
        view
        returns (InstantVault.SignedReading memory)
    {
        return _readingFor(EVENT, marketId, s, clock, line);
    }

    /// A reading of `marketId` in `eventId`, signed by the oracle.
    function _readingFor(bytes32 eventId, bytes32 marketId, uint64 s, int32 clock, int64 line)
        internal
        view
        returns (InstantVault.SignedReading memory)
    {
        Reading memory r = Reading({marketId: marketId, seq: s, clock: int64(clock), line: _line(line)});
        return InstantVault.SignedReading({
            eventId: eventId,
            reading: r,
            signature: _sign(oracleKey, vault.hashReading(eventId, r))
        });
    }

    /// Module 1's terms, encoded here rather than by calling the module, so building an order makes no call.
    function _terms(uint32 duration, uint64 quotedSeq, uint32 entryLag, uint32 maxLate)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(duration, quotedSeq, entryLag, maxLate);
    }

    /// An order on the default market of the default event.
    function _order(address wallet, uint8 side, uint256 stake, uint32 duration)
        internal
        returns (InstantVault.Order memory)
    {
        return _orderFor(EVENT, wallet, side, stake, duration);
    }

    function _orderFor(bytes32 eventId, address wallet, uint8 side, uint256 stake, uint32 duration)
        internal
        returns (InstantVault.Order memory)
    {
        return InstantVault.Order({
            wallet: wallet,
            module: UPDOWN,
            eventId: eventId,
            marketId: MARKET,
            side: side,
            stake: stake,
            minPriceX100: 101,
            maxFeeBps: 500,
            terms: _terms(duration, seq, LAG, LATE),
            nonce: ++orderNonce,
            deadline: uint64(block.timestamp + 60)
        });
    }

    /// The reading the player saw, read back out of module 1's terms.
    function _quotedSeq(InstantVault.Order memory it) internal pure returns (uint64 quotedSeq) {
        (, quotedSeq,,) = abi.decode(it.terms, (uint32, uint64, uint32, uint32));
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

    function _fill(InstantVault.Order memory it, uint256 sessionKey, uint16 price, uint16 feeBps, uint256 entry)
        internal
        view
        returns (InstantVault.Fill memory)
    {
        return InstantVault.Fill({
            order: it,
            signature: _sign(sessionKey, vault.hashOrder(it)),
            priceX100: price,
            feeBps: feeBps,
            entry: _idx(entry),
            witness: ""
        });
    }

    function _one(InstantVault.Fill memory o) internal pure returns (InstantVault.Fill[] memory a) {
        a = new InstantVault.Fill[](1);
        a[0] = o;
    }

    function _one(InstantVault.SignedReading memory r) internal pure returns (InstantVault.SignedReading[] memory a) {
        a = new InstantVault.SignedReading[](1);
        a[0] = r;
    }

    function _two(InstantVault.SignedReading memory r0, InstantVault.SignedReading memory r1)
        internal
        pure
        returns (InstantVault.SignedReading[] memory a)
    {
        a = new InstantVault.SignedReading[](2);
        a[0] = r0;
        a[1] = r1;
    }

    /// Module 1's state, packed as the module packs it.
    function _state(int64 line, uint64 s, int64 settleAt, uint32 maxLate) internal pure returns (bytes32) {
        return bytes32(
            uint256(uint64(line)) | (uint256(s) << 64) | (uint256(uint64(settleAt)) << 128) | (uint256(maxLate) << 192)
        );
    }

    /// What a module 1 result returns on a stake (after its fee), as `rules::returned`: the whole payout on a win, the
    /// stake on a tie or a void, nothing on a loss.
    function _back(Outcome o, uint256 stakeUnits, uint16 priceX100) internal view returns (uint256) {
        if (o == Outcome.Won) return vault.payout(stakeUnits, priceX100);
        if (o == Outcome.Tied || o == Outcome.Void) return stakeUnits;
        return 0;
    }

    /// The session key that signed a fill's order.
    function _signer(InstantVault.Fill memory o) internal view returns (address) {
        bytes memory sig = o.signature;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        return ecrecover(vault.hashOrder(o.order), v, r, s);
    }

    function _record(InstantVault.Fill memory o, Reading memory entry, uint32 epoch)
        internal
        view
        returns (InstantVault.TradeRecord memory)
    {
        (uint32 duration,,, uint32 maxLate) = abi.decode(o.order.terms, (uint32, uint64, uint32, uint32));
        int64 line = int64(int256(uint256(entry.line)));
        return InstantVault.TradeRecord({
            wallet: o.order.wallet,
            sessionKey: _signer(o),
            module: o.order.module,
            eventId: o.order.eventId,
            marketId: o.order.marketId,
            side: o.order.side,
            stakeUnits: uint64(o.order.stake / CENT),
            priceX100: o.priceX100,
            feeBps: o.feeBps,
            epoch: epoch,
            state: _state(line, entry.seq, entry.clock + int64(uint64(duration)), maxLate)
        });
    }

    /// An open trade: its id and record, and module 1's state read back out of the record.
    struct Opened {
        bytes32 id;
        InstantVault.TradeRecord rec;
        int64 entryLine;
        uint64 entrySeq;
        int64 settleAt;
    }

    function _opened(bytes32 id, InstantVault.TradeRecord memory rec) internal pure returns (Opened memory c) {
        uint256 st = uint256(rec.state);
        c = Opened({
            id: id,
            rec: rec,
            entryLine: int64(uint64(st)),
            entrySeq: uint64(st >> 64),
            settleAt: int64(uint64(st >> 128))
        });
    }

    /// Opens one trade in the default event at entry clock 600 on a fresh reading with `entryLine`; returns its id
    /// and record.
    function _openOne(
        address wallet,
        uint256 sessionKey,
        uint8 side,
        uint256 stake,
        uint16 price,
        uint16 feeBps,
        int64 entryLine
    ) internal returns (Opened memory r) {
        return _openOneIn(EVENT, wallet, sessionKey, side, stake, price, feeBps, entryLine);
    }

    /// The same, in `eventId`.
    function _openOneIn(
        bytes32 eventId,
        address wallet,
        uint256 sessionKey,
        uint8 side,
        uint256 stake,
        uint16 price,
        uint16 feeBps,
        int64 entryLine
    ) internal returns (Opened memory r) {
        InstantVault.SignedReading memory entry = _readingFor(eventId, MARKET, seq, 600, entryLine);
        InstantVault.Fill memory o = _fill(_orderFor(eventId, wallet, side, stake, 30), sessionKey, price, feeBps, 0);
        (,,, uint32 epoch,,,,) = vault.players(wallet);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(entry));
        seq += 1;
        r = _opened(vault.hashOrder(o.order), _record(o, entry.reading, epoch));
    }

    /// Settles `c` on a reading pair straddling its settle time, the settle reading `line`.
    function _settleOne(Opened memory c, int64 line) internal {
        _settleAt(c, line, int32(c.settleAt) - 1, int32(c.settleAt));
    }

    function _settleItem(Opened memory c) internal pure returns (InstantVault.SettleItem[] memory items) {
        items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
    }

    function _settleAt(Opened memory c, int64 line, int32 prevClock, int32 settleClock) internal {
        InstantVault.SignedReading memory p = _readingFor(c.rec.eventId, c.rec.marketId, seq, prevClock, c.entryLine);
        InstantVault.SignedReading memory q = _readingFor(c.rec.eventId, c.rec.marketId, seq + 1, settleClock, line);
        seq += 2;
        InstantVault.SettleItem[] memory items = _settleItem(c);
        vm.prank(operator);
        vault.settleTrades(items, _two(p, q));
    }

    function _ref(Opened memory c) internal pure returns (InstantVault.TradeRef[] memory refs) {
        refs = new InstantVault.TradeRef[](1);
        refs[0] = InstantVault.TradeRef({id: c.id, trade: c.rec});
    }

    // ------------------------------------------------------------------------------------- batch outcomes

    /// Finds the OrderRejected or TradeSkipped event for `id` among recorded logs.
    function _eventFor(Vm.Log[] memory logs, bytes32 topic0, bytes32 id)
        internal
        pure
        returns (bool found, uint256 index, InstantVault.Refusal why)
    {
        (found, index, why,) = _eventWithCode(logs, topic0, id);
    }

    /// The same, with a OrderRejected's module code.
    function _eventWithCode(Vm.Log[] memory logs, bytes32 topic0, bytes32 id)
        internal
        pure
        returns (bool found, uint256 index, InstantVault.Refusal why, uint16 code)
    {
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics.length > 1 && logs[k].topics[0] == topic0 && logs[k].topics[1] == id) {
                if (topic0 == InstantVault.OrderRejected.selector) {
                    (index, why, code) = abi.decode(logs[k].data, (uint256, InstantVault.Refusal, uint16));
                } else {
                    (index, why) = abi.decode(logs[k].data, (uint256, InstantVault.Refusal));
                }
                return (true, index, why, code);
            }
        }
    }

    /// Opens a batch and asserts item `index` (trade `id`) was rejected for `why`, leaving its player and the
    /// pools as they were.
    function _openExpectRejected(
        InstantVault.Fill[] memory items,
        InstantVault.SignedReading[] memory rs,
        uint256 index,
        InstantVault.Refusal why
    ) internal {
        _openExpectRejected(items, rs, index, why, 0);
    }

    /// What a rejected order must not move: its trade slot, its player's balance and open stake, and its pool.
    function _snapshot(bytes32 id, address wallet, bytes32 eventId) internal view returns (bytes32) {
        return keccak256(abi.encode(vault.trades(id), _balance(wallet), _openStake(wallet), _poolWord(eventId)));
    }

    /// The same, for a refusal by the module with its own `code`.
    function _openExpectRejected(
        InstantVault.Fill[] memory items,
        InstantVault.SignedReading[] memory rs,
        uint256 index,
        InstantVault.Refusal why,
        uint16 code
    ) internal {
        InstantVault.Order memory ord = items[index].order;
        bytes32 id = vault.hashOrder(ord);
        bytes32 before = _snapshot(id, ord.wallet, ord.eventId);
        vm.recordLogs();
        vm.prank(operator);
        vault.openTrades(items, rs);
        _assertRejected(vm.getRecordedLogs(), id, ord.eventId, index, why, code);
        if (items.length == 1) {
            assertEq(_snapshot(id, ord.wallet, ord.eventId), before, "the rejected order moved something");
        }
    }

    function _assertRejected(
        Vm.Log[] memory logs,
        bytes32 id,
        bytes32 eventId,
        uint256 index,
        InstantVault.Refusal why,
        uint16 code
    ) internal pure {
        (bool found, uint256 gotIndex, InstantVault.Refusal gotWhy, uint16 gotCode) =
            _eventWithCode(logs, InstantVault.OrderRejected.selector, id);
        assertTrue(found, "no OrderRejected");
        assertEq(gotIndex, index, "index");
        assertEq(uint8(gotWhy), uint8(why), "reason");
        assertEq(gotCode, code, "module code");
        assertEq(_rejectedEvent(logs, id), eventId, "event id in OrderRejected");
    }

    /// The event id an OrderRejected for `id` carries (its third topic).
    function _rejectedEvent(Vm.Log[] memory logs, bytes32 id) internal pure returns (bytes32) {
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics[0] == InstantVault.OrderRejected.selector && logs[k].topics[1] == id) {
                return logs[k].topics[3];
            }
        }
        return bytes32(0);
    }

    // ------------------------------------------------------------------------------------------ views

    /// The operator lands one accepted order on the current reading; true if it opened.
    function _land(InstantVault.Fill memory f) internal returns (bool) {
        InstantVault.SignedReading[] memory rs = _one(_reading(MARKET, seq, 600, 0));
        vm.prank(operator);
        vault.openTrades(_one(f), rs);
        return vault.trades(vault.hashOrder(f.order)) != bytes32(0);
    }

    /// The wallet withdraws itself: it asks, waits the vault's wallet delay, then withdraws.
    function _walletWithdraw(address wallet, uint256 amount) internal {
        vm.prank(wallet);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        vm.prank(wallet);
        vault.withdraw(wallet, amount);
    }

    function _withdrawableAt(address a) internal view returns (uint32 at) {
        (,,,,,,, at) = vault.players(a);
    }

    function _balance(address a) internal view returns (uint256 f) {
        (f,,,,,,,) = vault.players(a);
    }

    function _openStake(address a) internal view returns (uint256 s) {
        (, uint48 u,,,,,,) = vault.players(a);
        s = uint256(u) * CENT;
    }

    /// The default event's pool: free money, in wei.
    function _poolFree() internal view returns (uint256) {
        return _poolFree(EVENT);
    }

    function _poolFree(bytes32 e) internal view returns (uint256) {
        (uint64 f,,,,) = vault.pools(e);
        return uint256(f) * CENT;
    }

    /// The default event's pool: locked money, in wei.
    function _poolLocked() internal view returns (uint256) {
        return _poolLocked(EVENT);
    }

    function _poolLocked(bytes32 e) internal view returns (uint256) {
        (, uint64 l,,,) = vault.pools(e);
        return uint256(l) * CENT;
    }

    function _poolFees(bytes32 e) internal view returns (uint256) {
        (,, uint64 f,,) = vault.pools(e);
        return uint256(f) * CENT;
    }

    function _poolTrades(bytes32 e) internal view returns (uint32 n) {
        (,,, n,) = vault.pools(e);
    }

    function _poolOpen(bytes32 e) internal view returns (bool o) {
        (,,,, o) = vault.pools(e);
    }

    /// The whole pool, as one word, to assert it did not move.
    function _poolWord(bytes32 e) internal view returns (bytes32) {
        (uint64 f, uint64 l, uint64 fe, uint32 n, bool o) = vault.pools(e);
        return keccak256(abi.encode(f, l, fe, n, o));
    }

    /// The fee balance: what `withdrawFees` pays.
    function _feeBalance() internal view returns (uint256 f) {
        (f,,,) = vault.state();
    }

    /// Every fee accrued and not yet withdrawn: the fee balance and what the two test events' pools hold.
    function _fees() internal view returns (uint256) {
        return _feeBalance() + _poolFees(EVENT) + _poolFees(OTHER_EVENT);
    }

    function _treasury() internal view returns (uint256) {
        return vault.treasury();
    }

    /// Opens `e` as the allocator with `amount` from the treasury.
    function _openPool(bytes32 e, uint256 amount) internal {
        vm.prank(allocator);
        vault.openPool(e, amount);
    }

    /// Moves the pool's fees to the fee balance (a sweep of none of its free money).
    function _sweepFees(bytes32 e) internal {
        vm.prank(allocator);
        vault.sweepPool(e, 0);
    }

    function _dayLoss(address a) internal view returns (int64 d) {
        (,,,,,, d) = _playerTail(a);
    }

    function _playerTail(address a) internal view returns (uint96, uint48, uint48, uint32, uint32, uint32, int64) {
        (uint96 f, uint48 s, uint48 l, uint32 e, uint32 lo, uint32 d, int64 dl,) = vault.players(a);
        return (f, s, l, e, lo, d, dl);
    }
}
