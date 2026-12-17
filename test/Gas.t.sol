// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {console} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";

/// @notice Gas for open and settle per trade in a batch. Run with `--isolate` so each vault call is its own
///         transaction with cold storage, as on chain: `forge test --match-contract Gas --isolate -vv`.
///         Each player has one open trade (the engine's rule), so every trade in a batch touches a cold player.
///         Batches are of one event (one pool), or of two events whose trades alternate (two pools).
contract GasTest is Base {
    uint256 internal constant MAX = 50;
    uint256[MAX] internal keys;
    address[MAX] internal players;

    /// How many events a measured batch spreads over: 1 or 2.
    uint256 internal events = 1;

    function setUp() public override {
        super.setUp();
        vm.prank(allocator);
        vault.openPool(OTHER_EVENT, 50_000 * USDT);
        for (uint256 i; i < MAX; ++i) {
            (address p, uint256 k) = makeAddrAndKey(string.concat("gasPlayer", vm.toString(i)));
            players[i] = p;
            keys[i] = k; // the player's own key doubles as its session key here
            usdt.mint(p, 100 * USDT);
            vm.prank(p);
            usdt.approve(address(vault), type(uint256).max);
            _authorise(_permission(p, p, 1), k);
            _deposit(p, p, 50 * USDT);
        }
    }

    function _batch(uint256 n)
        internal
        returns (InstantVault.Fill[] memory items, InstantVault.SignedReading[] memory rs, Opened[] memory out)
    {
        rs = events == 1
            ? _one(_reading(MARKET, seq, 600, 1_000))
            : _two(_reading(MARKET, seq, 600, 1_000), _readingFor(OTHER_EVENT, MARKET, seq, 600, 1_000));
        items = new InstantVault.Fill[](n);
        out = new Opened[](n);
        for (uint256 i; i < n; ++i) {
            uint256 e = i % events;
            InstantVault.Order memory it = _orderFor(e == 0 ? EVENT : OTHER_EVENT, players[i], uint8(i % 2), 5 * USDT, 30);
            items[i] = _fill(it, keys[i], 190, 100, e);
            out[i] = _opened(vault.hashOrder(it), _record(items[i], rs[e].reading, 0));
        }
    }

    function _calldataGas(bytes memory data) internal pure returns (uint256 g) {
        for (uint256 i; i < data.length; ++i) {
            g += data[i] == 0 ? 4 : 16;
        }
    }

    /// A returning player: one trade already opened and settled, so their player storage is no longer empty.
    function _warmUp(uint256 n) internal {
        (InstantVault.Fill[] memory items, InstantVault.SignedReading[] memory rs, Opened[] memory trades) = _batch(n);
        vm.prank(operator);
        vault.openTrades(items, rs);
        seq += 1;
        (InstantVault.SettleItem[] memory sitems, InstantVault.SignedReading[] memory srs) = _sharedSettle(trades, 1_100);
        seq += 2;
        vm.prank(operator);
        vault.settleTrades(sitems, srs);
    }

    /// Settles every trade on one reading pair per event.
    function _sharedSettle(Opened[] memory trades, int64 line)
        internal
        view
        returns (InstantVault.SettleItem[] memory sitems, InstantVault.SignedReading[] memory srs)
    {
        srs = new InstantVault.SignedReading[](2 * events);
        for (uint256 e; e < events; ++e) {
            bytes32 id = e == 0 ? EVENT : OTHER_EVENT;
            srs[2 * e] = _readingFor(id, MARKET, seq, 629, 1_000);
            srs[2 * e + 1] = _readingFor(id, MARKET, seq + 1, 630, line);
        }
        sitems = new InstantVault.SettleItem[](trades.length);
        for (uint256 i; i < trades.length; ++i) {
            uint256 e = i % events;
            sitems[i] = InstantVault.SettleItem({id: trades[i].id, trade: trades[i].rec, evidence: _idx(2 * e, 2 * e + 1), witness: ""});
        }
    }

    function _measure(uint256 n, bool sharedSettleReading) internal {
        _measure(n, sharedSettleReading, true);
    }

    function _measure(uint256 n, bool sharedSettleReading, bool returning) internal {
        if (returning) _warmUp(n);
        (InstantVault.Fill[] memory items, InstantVault.SignedReading[] memory rs, Opened[] memory trades) = _batch(n);
        bytes memory openData = abi.encodeCall(InstantVault.openTrades, (items, rs));
        vm.prank(operator);
        vault.openTrades(items, rs);
        uint256 openExec = vm.lastCallGas().gasTotalUsed;
        seq += 1;

        InstantVault.SettleItem[] memory sitems = new InstantVault.SettleItem[](n);
        InstantVault.SignedReading[] memory srs;
        // Players' entry readings for the warm-up and the measured batch must not collide.
        if (sharedSettleReading) {
            (sitems, srs) = _sharedSettle(trades, 1_200);
        } else {
            // Worst case: every trade brings its own pair of readings.
            srs = new InstantVault.SignedReading[](2 * n);
            for (uint256 i; i < n; ++i) {
                bytes32 id = trades[i].rec.eventId;
                srs[2 * i] = _readingFor(id, MARKET, seq + uint64(2 * i), 629, 1_000);
                srs[2 * i + 1] = _readingFor(id, MARKET, seq + uint64(2 * i) + 1, 630, 1_200);
                sitems[i] =
                    InstantVault.SettleItem({id: trades[i].id, trade: trades[i].rec, evidence: _idx(2 * i, 2 * i + 1), witness: ""});
            }
        }
        bytes memory settleData = abi.encodeCall(InstantVault.settleTrades, (sitems, srs));
        vm.prank(operator);
        vault.settleTrades(sitems, srs);
        uint256 settleExec = vm.lastCallGas().gasTotalUsed;

        console.log(
            string.concat(
                "batch ",
                vm.toString(n),
                events == 1 ? ", one event" : ", two events",
                returning ? ", returning players, " : ", first-ever trade per player, ",
                sharedSettleReading ? "one shared settle reading pair" : "own settle reading pair per trade"
            )
        );
        console.log("  open   execution total / per trade", openExec, openExec / n);
        console.log("  open   calldata  total / per trade", _calldataGas(openData), _calldataGas(openData) / n);
        console.log("  settle execution total / per trade", settleExec, settleExec / n);
        console.log("  settle calldata  total / per trade", _calldataGas(settleData), _calldataGas(settleData) / n);
    }

    function test_gas_batch1() public {
        _measure(1, true);
    }

    function test_gas_batch10() public {
        _measure(10, true);
    }

    function test_gas_batch50() public {
        _measure(50, true);
    }

    function test_gas_batch10_firstTrade() public {
        _measure(10, true, false);
    }

    function test_gas_batch50_firstTrade() public {
        _measure(50, true, false);
    }

    function test_gas_batch10_ownReadings() public {
        _measure(10, false);
    }

    function test_gas_batch50_ownReadings() public {
        _measure(50, false);
    }

    function test_gas_batch10_twoEvents() public {
        events = 2;
        _measure(10, true);
    }

    function test_gas_batch50_twoEvents() public {
        events = 2;
        _measure(50, true);
    }

    function test_gas_batch2_twoEvents() public {
        events = 2;
        _measure(2, true);
    }
}
