// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {Reading} from "../src/RuleModule.sol";

interface ITestUSDT {
    function mint(address to, uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

/// @notice End to end on a deployed InstantVault v1 with two events' pools open at once, driven straight at the
///         vault as the admin, the allocator, the operator, the oracle and four test players would:
///
///   1. the admin funds the treasury and sets the 1% fee; the allocator opens pools for events A and B;
///   2. four test players (fresh EOAs) get gas and test USDT and approve the vault; the operator records their
///      permissions and deposits for them;
///   3. one batch fills two trades on A and two on B, each on its own event's reading, beside three orders the vault
///      must refuse on chain: one on an event with no pool (24 PoolClosed), one on A naming B's reading
///      (15 WrongMarket), and one too big for B's pool while A could pay it (10 HouseShort);
///   4. the allocator tops B up and sweeps some of A's free money; one batch settles all four trades (wins and losses
///      in both events); a fifth trade is voided;
///   5. the allocator sweeps A's fees and closes both pools; the operator withdraws every player's balance; the fees
///      are paid out. Then the books must equal the token balance.
///
/// Every role key signs here, so the run needs them all as script wallets: the admin (also the allocator on testnet),
/// the operator and the oracle, by `--keystores` on BSC testnet (the owner types each password), or by
/// `--private-keys` for a rehearsal on a local fork with anvil's public keys. The players' keys are drawn at random
/// in memory for each run and never written anywhere; they only ever hold test USDT and a little gas for `approve`.
///
/// Environment: VAULT, ADMIN, OPERATOR, ORACLE (ALLOCATOR defaults to ADMIN). See script/testnet-e2e.sh.
contract TestnetE2E is Script {
    uint256 internal constant USDT = 1e18;
    uint256 internal constant CENT = 1e16;
    uint256 internal constant PLAYERS = 4;
    /// Event ids well away from the engine's own rows, so a later engine run never meets these pools.
    bytes32 internal constant EVENT_A = bytes32(uint256(900_001));
    bytes32 internal constant EVENT_B = bytes32(uint256(900_002));
    bytes32 internal constant EVENT_C = bytes32(uint256(900_003)); // never opened
    bytes32 internal constant MARKET_A = keccak256("e2e:event-a:market-1");
    bytes32 internal constant MARKET_B = keccak256("e2e:event-b:market-1");

    InstantVault internal vault;
    ITestUSDT internal tusdt;
    address internal admin;
    address internal operator;
    address internal oracle;
    address internal allocator;
    uint256[PLAYERS] internal playerKeys;
    uint256[PLAYERS] internal sessionKeys;
    address[PLAYERS] internal players;
    uint256 internal nonce;
    uint64 internal deadline;

    struct Trade {
        bytes32 id;
        InstantVault.TradeRecord rec;
    }

    function run() external {
        vault = InstantVault(vm.envAddress("VAULT"));
        tusdt = ITestUSDT(address(vault.token()));
        admin = vm.envAddress("ADMIN");
        operator = vm.envAddress("OPERATOR");
        oracle = vm.envAddress("ORACLE");
        allocator = vm.envOr("ALLOCATOR", admin);
        require(block.chainid == 97 || block.chainid == 31_337, "BSC testnet or a local chain only");
        require(vault.admin() == admin && vault.operator() == operator, "roles");
        require(vault.oracle() == oracle && vault.allocator() == allocator, "roles");
        deadline = uint64(block.timestamp + 2 hours);
        for (uint256 i; i < PLAYERS; ++i) {
            // Fresh keys each run, from the run's own randomness: never stored, never printed.
            playerKeys[i] = _key();
            sessionKeys[i] = _key();
            players[i] = vm.addr(playerKeys[i]);
        }

        _setUpTreasuryAndPools();
        _setUpPlayers();
        (Trade[4] memory t) = _fillBatch();
        _poolMovesMidway();
        _settleBatch(t);
        _voidOne();
        _closeOut();
        _checkBooks();
    }

    function _key() internal returns (uint256 k) {
        k = vm.randomUint(1, 115792089237316195423570985008687907852837564279074904382605163141518161494336);
    }

    // ------------------------------------------------------------------------------------------------ steps

    function _setUpTreasuryAndPools() internal {
        console.log("1. Treasury, fee, and two pools");
        vm.startBroadcast(admin);
        uint256 want = 2_000 * USDT;
        if (vault.treasury() < want) {
            uint256 need = want - vault.treasury();
            tusdt.mint(admin, need);
            tusdt.approve(address(vault), need);
            vault.fundHouse(need);
        }
        (,, uint16 bps,) = vault.state();
        if (bps != 100) vault.setFeeBps(100);
        vm.stopBroadcast();
        vm.startBroadcast(allocator);
        vault.openPool(EVENT_A, 1_000 * USDT);
        vault.openPool(EVENT_B, 30 * USDT);
        vm.stopBroadcast();
        _requirePool(EVENT_A, 1_000 * USDT, 0, 0, 0, true);
        _requirePool(EVENT_B, 30 * USDT, 0, 0, 0, true);
    }

    function _setUpPlayers() internal {
        console.log("2. Four test players: gas, test USDT, approval, permission, deposit");
        vm.startBroadcast(admin);
        for (uint256 i; i < PLAYERS; ++i) {
            payable(players[i]).transfer(0.0002 ether); // ~40 approvals' gas at testnet's 0.1 gwei
            tusdt.mint(players[i], 100 * USDT);
        }
        vm.stopBroadcast();
        for (uint256 i; i < PLAYERS; ++i) {
            vm.startBroadcast(playerKeys[i]);
            tusdt.approve(address(vault), type(uint256).max);
            vm.stopBroadcast();
        }
        vm.startBroadcast(operator);
        for (uint256 i; i < PLAYERS; ++i) {
            InstantVault.Permission memory p = InstantVault.Permission({
                wallet: players[i],
                sessionKey: vm.addr(sessionKeys[i]),
                balanceCap: 1_000 * USDT,
                perTradeMax: 50 * USDT,
                dailyLossLimit: 500 * USDT,
                validUntil: uint64(block.timestamp + 30 days),
                nonce: 1
            });
            vault.authorise(p, _sig(playerKeys[i], vault.hashPermission(p)));
            vault.deposit(players[i], vm.addr(sessionKeys[i]), 50 * USDT);
        }
        vm.stopBroadcast();
    }

    /// Two trades on A and two on B, each on its own event's reading, and three orders that must be refused.
    function _fillBatch() internal returns (Trade[4] memory t) {
        console.log("3. One batch: two trades on A, two on B, three refusals");
        InstantVault.SignedReading[] memory rs = new InstantVault.SignedReading[](2);
        rs[0] = _reading(EVENT_A, MARKET_A, 1, 600, 1_000);
        rs[1] = _reading(EVENT_B, MARKET_B, 1, 600, 500);
        InstantVault.Fill[] memory fills = new InstantVault.Fill[](7);
        fills[0] = _fill(0, EVENT_A, MARKET_A, 0, 5 * USDT, 190, 0); // Up on A
        fills[1] = _fill(1, EVENT_A, MARKET_A, 1, 4 * USDT, 210, 0); // Down on A
        fills[2] = _fill(2, EVENT_B, MARKET_B, 0, 3 * USDT, 190, 1); // Up on B
        fills[3] = _fill(3, EVENT_B, MARKET_B, 1, 2 * USDT, 180, 1); // Down on B
        fills[4] = _fill(0, EVENT_C, MARKET_A, 0, 1 * USDT, 190, 0); // no pool for C
        fills[5] = _fill(1, EVENT_A, MARKET_B, 0, 1 * USDT, 190, 1); // an A order on B's reading
        fills[6] = _fill(2, EVENT_B, MARKET_B, 0, 40 * USDT, 190, 1); // locks ~35.64; B has ~25.75 free
        vm.recordLogs();
        vm.startBroadcast(operator);
        vault.openTrades(fills, rs);
        vm.stopBroadcast();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _requireRejected(logs, 4, InstantVault.Refusal.PoolClosed);
        _requireRejected(logs, 5, InstantVault.Refusal.WrongMarket);
        _requireRejected(logs, 6, InstantVault.Refusal.HouseShort);
        for (uint256 k; k < 4; ++k) {
            t[k] = Trade({id: vault.hashOrder(fills[k].order), rec: _record(fills[k], rs[k < 2 ? 0 : 1].reading)});
            require(vault.trades(t[k].id) == keccak256(abi.encode(t[k].rec)), "a trade did not open");
        }
        // A locks 4.45 + 4.35; B locks 2.67 + 1.58: each event its own.
        _requirePool(EVENT_A, 1_000 * USDT - 880 * CENT, 880 * CENT, 0, 2, true);
        _requirePool(EVENT_B, 30 * USDT - 425 * CENT, 425 * CENT, 0, 2, true);
        console.log("   opened on A and B; refused 24 PoolClosed, 15 WrongMarket, 10 HouseShort");
    }

    function _poolMovesMidway() internal {
        console.log("4a. Allocator: top up B by 20, sweep 100 of A's free money");
        vm.startBroadcast(allocator);
        vault.fundPool(EVENT_B, 20 * USDT);
        vault.sweepPool(EVENT_A, 100 * USDT);
        vm.stopBroadcast();
        _requirePool(EVENT_A, 900 * USDT - 880 * CENT, 880 * CENT, 0, 2, true);
        _requirePool(EVENT_B, 50 * USDT - 425 * CENT, 425 * CENT, 0, 2, true);
    }

    /// A's line rises (Up wins, Down loses); B's falls (Up loses, Down wins). One batch, each on its own evidence.
    function _settleBatch(Trade[4] memory t) internal {
        console.log("4b. One batch settles all four");
        InstantVault.SignedReading[] memory ev = new InstantVault.SignedReading[](4);
        ev[0] = _reading(EVENT_A, MARKET_A, 2, 629, 1_000);
        ev[1] = _reading(EVENT_A, MARKET_A, 3, 630, 1_100);
        ev[2] = _reading(EVENT_B, MARKET_B, 2, 629, 500);
        ev[3] = _reading(EVENT_B, MARKET_B, 3, 630, 450);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](4);
        for (uint256 k; k < 4; ++k) {
            items[k] = InstantVault.SettleItem({
                id: t[k].id,
                trade: t[k].rec,
                evidence: k < 2 ? _idx(0, 1) : _idx(2, 3),
                witness: ""
            });
        }
        vm.startBroadcast(operator);
        vault.settleTrades(items, ev);
        vm.stopBroadcast();
        // A: paid 4.45 to its winner, kept 4.35 + 3.96 from its loser; fees 5 + 4 cents.
        _requirePool(EVENT_A, 900 * USDT - 445 * CENT + 396 * CENT, 0, 9 * CENT, 0, true);
        // B: kept 2.67 + 2.97 from its loser, paid 1.58 to its winner; fees 3 + 2 cents.
        _requirePool(EVENT_B, 50 * USDT + 297 * CENT - 158 * CENT, 0, 5 * CENT, 0, true);
        console.log("   A: won and lost in A's pool; B: lost and won in B's pool; fees per pool");
    }

    function _voidOne() internal {
        console.log("4c. A fifth trade on B, voided with the engine's reason");
        InstantVault.SignedReading[] memory rs = new InstantVault.SignedReading[](1);
        rs[0] = _reading(EVENT_B, MARKET_B, 4, 700, 450);
        InstantVault.Fill[] memory fills = new InstantVault.Fill[](1);
        fills[0] = _fill(3, EVENT_B, MARKET_B, 0, 1 * USDT, 190, 0);
        vm.startBroadcast(operator);
        vault.openTrades(fills, rs);
        vm.stopBroadcast();
        InstantVault.VoidItem[] memory v = new InstantVault.VoidItem[](1);
        v[0] = InstantVault.VoidItem({id: vault.hashOrder(fills[0].order), trade: _record(fills[0], rs[0].reading), reason: "e2e_void"});
        vm.startBroadcast(operator);
        vault.voidTrades(v);
        vm.stopBroadcast();
        (, uint64 locked,, uint32 n,) = vault.pools(EVENT_B);
        require(locked == 0 && n == 0, "void released B");
    }

    function _closeOut() internal {
        console.log("5. Sweep A's fees, close both pools, withdraw every player, pay the fees");
        uint256 treasuryBefore = vault.treasury();
        (uint64 aFree,,,,) = vault.pools(EVENT_A);
        (uint64 bFree,,,,) = vault.pools(EVENT_B);
        vm.startBroadcast(allocator);
        vault.sweepPool(EVENT_A, 0);
        vault.closePool(EVENT_A);
        vault.closePool(EVENT_B);
        vm.stopBroadcast();
        require(vault.treasury() == treasuryBefore + (uint256(aFree) + bFree) * CENT, "pools back in the treasury");
        _requirePool(EVENT_A, 0, 0, 0, 0, false);
        _requirePool(EVENT_B, 0, 0, 0, 0, false);
        (uint128 fees,,,) = vault.state();
        require(fees == 14 * CENT, "fees moved to the fee balance");
        vm.startBroadcast(operator);
        for (uint256 i; i < PLAYERS; ++i) {
            vault.withdraw(players[i], type(uint256).max);
        }
        vm.stopBroadcast();
        vm.startBroadcast(admin);
        vault.withdrawFees();
        vm.stopBroadcast();
    }

    function _checkBooks() internal view {
        uint256 books = vault.treasury();
        bytes32[3] memory es = [EVENT_A, EVENT_B, EVENT_C];
        for (uint256 e; e < 3; ++e) {
            (uint64 f, uint64 l, uint64 fe,,) = vault.pools(es[e]);
            books += (uint256(f) + l + fe) * CENT;
        }
        for (uint256 i; i < PLAYERS; ++i) {
            (uint96 b, uint48 s,,,,,,) = vault.players(players[i]);
            books += b + uint256(s) * CENT;
        }
        (uint128 fees,,,) = vault.state();
        books += fees;
        uint256 tokens = tusdt.balanceOf(address(vault));
        console.log("   books (treasury + pools + players + fees):", books);
        console.log("   vault token balance:                     ", tokens);
        require(tokens == books, "the books must equal the token balance");
        console.log("End to end passed.");
    }

    // ---------------------------------------------------------------------------------------------- helpers

    function _sig(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _reading(bytes32 e, bytes32 m, uint64 s, int64 clock, int64 line)
        internal
        view
        returns (InstantVault.SignedReading memory r)
    {
        Reading memory reading = Reading({marketId: m, seq: s, clock: clock, line: bytes32(uint256(int256(line)))});
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(oracle, vault.hashReading(e, reading));
        r = InstantVault.SignedReading({eventId: e, reading: reading, signature: abi.encodePacked(rr, ss, v)});
    }

    function _fill(uint256 p, bytes32 e, bytes32 m, uint8 side, uint256 stake, uint16 price, uint256 entry)
        internal
        returns (InstantVault.Fill memory f)
    {
        f.order = InstantVault.Order({
            wallet: players[p],
            module: 1,
            eventId: e,
            marketId: m,
            side: side,
            stake: stake,
            minPriceX100: 101,
            maxFeeBps: 100,
            terms: abi.encode(uint32(30), uint64(1), uint32(3), uint32(20)), // 30 s, quoted seq 1, lag 3, 20 s late
            nonce: ++nonce,
            deadline: deadline
        });
        f.signature = _sig(sessionKeys[p], vault.hashOrder(f.order));
        f.priceX100 = price;
        f.feeBps = 100;
        f.entry = _idx(entry);
    }

    function _record(InstantVault.Fill memory f, Reading memory entry)
        internal
        view
        returns (InstantVault.TradeRecord memory rec)
    {
        (,,, uint32 epoch,,,,) = vault.players(f.order.wallet);
        rec.wallet = f.order.wallet;
        bytes memory sig = f.signature;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        rec.sessionKey = ecrecover(vault.hashOrder(f.order), v, r, s);
        rec.module = 1;
        rec.eventId = f.order.eventId;
        rec.marketId = f.order.marketId;
        rec.side = f.order.side;
        rec.stakeUnits = uint64(f.order.stake / CENT);
        rec.priceX100 = f.priceX100;
        rec.feeBps = f.feeBps;
        rec.epoch = epoch;
        int64 line = int64(int256(uint256(entry.line)));
        // Module 1's state: entry line, entry seq, settle time (clock + 30), lateness limit 20.
        rec.state = bytes32(
            uint256(uint64(line)) | (uint256(entry.seq) << 64) | (uint256(uint64(entry.clock + 30)) << 128)
                | (uint256(20) << 192)
        );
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

    function _requirePool(bytes32 e, uint256 free, uint256 locked, uint256 fees, uint32 open, bool isOpen)
        internal
        view
    {
        (uint64 f, uint64 l, uint64 fe, uint32 n, bool o) = vault.pools(e);
        require(uint256(f) * CENT == free, "pool free");
        require(uint256(l) * CENT == locked, "pool locked");
        require(uint256(fe) * CENT == fees, "pool fees");
        require(n == open && o == isOpen, "pool trades / open");
    }

    function _requireRejected(Vm.Log[] memory logs, uint256 index, InstantVault.Refusal why) internal pure {
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics[0] != InstantVault.OrderRejected.selector) continue;
            (uint256 i, InstantVault.Refusal w,) = abi.decode(logs[k].data, (uint256, InstantVault.Refusal, uint16));
            if (i == index) {
                require(w == why, "refused for another reason");
                return;
            }
        }
        revert("expected refusal missing");
    }
}
