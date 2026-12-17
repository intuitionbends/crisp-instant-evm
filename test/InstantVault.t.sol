// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {InstantVault} from "../src/InstantVault.sol";
import {MockUSDT, NoSigAccount} from "./utils/Mocks.sol";

contract ConstructorTest is Base {
    function test_setsEverything() public view {
        assertEq(address(vault.token()), address(usdt));
        assertEq(vault.admin(), admin);
        assertEq(vault.operator(), operator);
        assertEq(vault.oracle(), oracle);
        assertEq(vault.guardian(), guardian);
        assertEq(vault.allocator(), allocator);
        assertEq(vault.feeRecipient(), feeRecipient);
        assertEq(vault.unit(), CENT);
        assertEq(vault.feeLimitBps(), 500);
        assertEq(vault.silenceSeconds(), 6 hours);
        assertEq(vault.dayOffsetSeconds(), 8 hours);
        (,, uint16 cap,) = vault.modules(UPDOWN);
        assertEq(cap, PRICE_CAP);
        assertEq(vault.moduleGasLimit(), 200_000);
        (address impl, bool open,, bytes32 codehash) = vault.modules(UPDOWN);
        assertEq(impl, address(updown));
        assertEq(codehash, address(updown).codehash);
        assertTrue(open);
        assertEq(updown.maxLateCap(), 120);
        assertEq(updown.maxEntryLagCap(), 10);
        // setUp funded the treasury and opened the default event's pool from it.
        assertEq(_treasury(), TREASURY_START - POOL_START);
        assertEq(_poolFree(), POOL_START);
        assertTrue(_poolOpen(EVENT));
        assertFalse(_poolOpen(OTHER_EVENT));
    }

    function test_freshVaultHoldsNothing() public {
        InstantVault v = _newVault(_config());
        assertEq(v.treasury(), 0);
        (uint64 f, uint64 l, uint64 fe, uint32 n, bool o) = v.pools(EVENT);
        assertEq(uint256(f) + l + fe + n, 0);
        assertFalse(o);
        (uint128 fees,, uint16 bps, bool paused) = v.state();
        assertEq(fees, 0);
        assertEq(bps, 0);
        assertFalse(paused);
    }

    function test_revert_zeroAddresses() public {
        for (uint256 k; k < 7; ++k) {
            InstantVault.Config memory c = _config();
            if (k == 0) c.token = address(0);
            if (k == 1) c.admin = address(0);
            if (k == 2) c.operator = address(0);
            if (k == 3) c.oracle = address(0);
            if (k == 4) c.guardian = address(0);
            if (k == 5) c.feeRecipient = address(0);
            if (k == 6) c.allocator = address(0);
            vm.expectRevert(InstantVault.ZeroAddress.selector);
            _newVault(c);
        }
    }

    /// The operator, the oracle and the allocator must be three different keys; the guardian and the admin may be
    /// any of them.
    function test_revert_rolesMustDiffer() public {
        for (uint256 k; k < 3; ++k) {
            InstantVault.Config memory c = _config();
            if (k == 0) c.oracle = c.operator;
            if (k == 1) c.allocator = c.operator;
            if (k == 2) c.allocator = c.oracle;
            vm.expectRevert(InstantVault.RolesMustDiffer.selector);
            _newVault(c);
        }
        InstantVault.Config memory ok = _config();
        ok.allocator = ok.admin;
        ok.guardian = ok.admin;
        assertEq(_newVault(ok).allocator(), admin);
    }

    function test_revert_badConfig() public {
        for (uint256 k; k < 8; ++k) {
            InstantVault.Config memory c = _config();
            if (k == 7) c.walletDelaySeconds = 0;
            if (k == 6) c.moduleGasLimit = 49_999;
            if (k == 0) c.token = makeAddr("not a contract");
            if (k == 1) c.unit = 0;
            if (k == 2) c.feeLimitBps = 10_001;
            if (k == 3) c.silenceSeconds = 0;
            if (k == 4) c.dayOffsetSeconds = 1 days;
            if (k == 5) c.keyChangeDelay = 0;
            vm.expectRevert(InstantVault.BadConfig.selector);
            _newVault(c);
        }
    }

    function test_domainSeparatorFollowsChainId() public {
        bytes32 here = vault.domainSeparator();
        vm.chainId(97);
        assertTrue(vault.domainSeparator() != here, "a signature for one chain must not verify on another");
    }
}

contract AuthoriseTest is Base {
    function test_eoaWallet() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        _authorise(p, aliceKey);
        (uint96 cap, uint32 until, uint64 perTrade, uint64 daily) = vault.permissions(alice, aliceSession);
        assertEq(cap, 1_000 * USDT);
        assertEq(until, p.validUntil);
        assertEq(perTrade, 100 * USDT / CENT);
        assertEq(daily, 500 * USDT / CENT);
        assertEq(vault.permissionNonce(alice, aliceSession), 1);
    }

    function test_smartAccountErc1271() public {
        _authorise(_permission(bob, bobSession, 1), bobOwnerKey);
        (, uint32 until,,) = vault.permissions(bob, bobSession);
        assertGt(until, 0);
    }

    function test_newerNonceReplaces() public {
        _authorise(_permission(alice, aliceSession, 1), aliceKey);
        InstantVault.Permission memory p = _permission(alice, aliceSession, 5);
        p.balanceCap = 7 * USDT;
        _authorise(p, aliceKey);
        (uint96 cap,,,) = vault.permissions(alice, aliceSession);
        assertEq(cap, 7 * USDT);
    }

    function test_severalSessionKeysPerWallet() public {
        (address second, uint256 secondKey) = makeAddrAndKey("aliceLaptop");
        _authorise(_permission(alice, aliceSession, 1), aliceKey);
        _authorise(_permission(alice, second, 1), aliceKey);
        _deposit(alice, second, 10 * USDT);
        Opened memory c = _openOne(alice, secondKey, 0, 1 * USDT, 190, 0, 0);
        assertTrue(vault.trades(c.id) != bytes32(0));
    }

    function test_revert_notOperator() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.authorise(p, sig);
    }

    function test_revert_zeroAddress() public {
        InstantVault.Permission memory p = _permission(address(0), aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.ZeroAddress.selector);
        vault.authorise(p, sig);

        p = _permission(alice, address(0), 1);
        sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.ZeroAddress.selector);
        vault.authorise(p, sig);
    }

    function test_revert_expired() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        p.validUntil = uint64(block.timestamp - 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.PermissionExpired.selector);
        vault.authorise(p, sig);
    }

    function test_revert_staleNonce_replayAndOlder() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 3);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vault.authorise(p, sig);
        vm.prank(operator);
        vm.expectRevert(InstantVault.StaleNonce.selector);
        vault.authorise(p, sig);

        InstantVault.Permission memory older = _permission(alice, aliceSession, 2);
        bytes memory sig2 = _sign(aliceKey, vault.hashPermission(older));
        vm.prank(operator);
        vm.expectRevert(InstantVault.StaleNonce.selector);
        vault.authorise(older, sig2);
    }

    function test_revert_nonceZeroIsStale() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 0);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.StaleNonce.selector);
        vault.authorise(p, sig);
    }

    function test_revert_amountTooLarge() public {
        for (uint256 k; k < 4; ++k) {
            InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
            if (k == 0) p.balanceCap = uint256(type(uint96).max) + 1;
            if (k == 1) p.validUntil = uint64(type(uint32).max) + 1;
            if (k == 2) p.perTradeMax = (uint256(type(uint64).max) + 1) * CENT;
            if (k == 3) p.dailyLossLimit = (uint256(uint64(type(int64).max)) + 1) * CENT;
            bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
            vm.prank(operator);
            vm.expectRevert(InstantVault.AmountTooLarge.selector);
            vault.authorise(p, sig);
        }
    }

    function test_revert_badSignature() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        // Signed by the session key, not the wallet.
        bytes memory sig = _sign(aliceSessionKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, sig);

        // Smart wallet: a signature by someone other than its owner.
        InstantVault.Permission memory q = _permission(bob, bobSession, 1);
        bytes memory bad = _sign(aliceKey, vault.hashPermission(q));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(q, bad);

        // Wrong length.
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, hex"1234");

        // A field changed after signing.
        bytes memory good = _sign(aliceKey, vault.hashPermission(p));
        p.balanceCap += 1;
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, good);
    }

    function test_revert_highSMalleable() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(aliceKey, vault.hashPermission(p));
        uint256 n = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141;
        bytes memory flipped = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, flipped);
    }

    function test_revert_contractWithoutErc1271() public {
        address wallet = address(new NoSigAccount());
        InstantVault.Permission memory p = _permission(wallet, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.BadSignature.selector);
        vault.authorise(p, sig);
    }

    function test_worksWhilePaused() public {
        vm.prank(guardian);
        vault.pause();
        _authorise(_permission(alice, aliceSession, 1), aliceKey);
    }
}

contract DepositTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
    }

    function test_deposit() public {
        uint256 before = usdt.balanceOf(alice);
        _deposit(alice, aliceSession, 50 * USDT);
        assertEq(_balance(alice), 50 * USDT);
        assertEq(usdt.balanceOf(alice), before - 50 * USDT);
        _deposit(bob, bobSession, 1 * USDT + 3); // any amount, dust included
        assertEq(_balance(bob), 1 * USDT + 3);
    }

    function test_depositUpToCapExactly() public {
        _deposit(alice, aliceSession, 1_000 * USDT);
        vm.prank(operator);
        vm.expectRevert(InstantVault.OverBalanceCap.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function test_revert_capCountsOpenStakes() public {
        _deposit(alice, aliceSession, 1_000 * USDT);
        _openOne(alice, aliceSessionKey, 0, 100 * USDT, 190, 0, 0);
        // balance 900 + open 100 = 1,000: still at the cap.
        vm.prank(operator);
        vm.expectRevert(InstantVault.OverBalanceCap.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function test_revert_notOperator() public {
        vm.prank(alice);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function test_revert_paused() public {
        vm.prank(guardian);
        vault.pause();
        vm.prank(operator);
        vm.expectRevert(InstantVault.IsPaused.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function test_revert_noOrExpiredPermission() public {
        vm.prank(operator);
        vm.expectRevert(InstantVault.PermissionExpired.selector);
        vault.deposit(alice, makeAddr("unknown"), 1);

        vm.warp(block.timestamp + 31 days);
        vm.prank(operator);
        vm.expectRevert(InstantVault.PermissionExpired.selector);
        vault.deposit(alice, aliceSession, 1);
    }

    function test_revert_transferFails() public {
        vm.prank(alice);
        usdt.approve(address(vault), 0);
        vm.prank(operator);
        vm.expectRevert(InstantVault.TransferFailed.selector);
        vault.deposit(alice, aliceSession, 1);

        vm.prank(alice);
        usdt.approve(address(vault), type(uint256).max);
        usdt.setReturnFalse(true);
        vm.prank(operator);
        vm.expectRevert(InstantVault.TransferFailed.selector);
        vault.deposit(alice, aliceSession, 1);
    }
}

contract OpenTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 500 * USDT);
        _deposit(bob, bobSession, 500 * USDT);
    }

    function _expectOpenRefused(
        InstantVault.Fill memory o,
        InstantVault.SignedReading memory r,
        InstantVault.Refusal why
    ) internal {
        _expectOpenRefused(o, r, why, 0);
    }

    function _expectOpenRefused(
        InstantVault.Fill memory o,
        InstantVault.SignedReading memory r,
        InstantVault.Refusal why,
        uint16 code
    ) internal {
        uint256 houseBefore = _poolFree();
        _openExpectRejected(_one(o), _one(r), 0, why, code);
        assertEq(_poolFree(), houseBefore, "house moved");
    }

    function _entry() internal view returns (InstantVault.SignedReading memory) {
        return _reading(MARKET, seq, 600, 1_000);
    }

    function test_openLocksStakeAndLiability() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 1_000);
        // fee 1% of 1,000 cents = 10; net 990; payout 1,881; liability 891 cents.
        assertEq(_balance(alice), 490 * USDT);
        assertEq(_openStake(alice), 10 * USDT);
        assertEq(_poolLocked(), 891 * CENT);
        assertEq(_poolFree(), houseBefore - 891 * CENT);
        assertEq(vault.trades(c.id), vault.hashTrade(c.rec));
        assertEq(c.settleAt, 630);
    }

    function test_batchOfTwoPlayersSharesReading() public {
        InstantVault.SignedReading memory r = _entry();
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_order(alice, 0, 5 * USDT, 30), aliceSessionKey, 190, 0, 0);
        items[1] = _fill(_order(bob, 1, 7 * USDT, 60), bobSessionKey, 210, 50, 0);
        vm.prank(operator);
        vault.openTrades(items, _one(r));
        assertEq(_openStake(alice), 5 * USDT);
        assertEq(_openStake(bob), 7 * USDT);
    }

    function test_entryMayLagQuotedSeqUpToLimit() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        InstantVault.SignedReading memory r = _reading(MARKET, _quotedSeq(it) + 3, 600, 0);
        InstantVault.Fill memory o = _fill(it, aliceSessionKey, 190, 0, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
    }

    function test_revert_notOperator() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _entry();
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.openTrades(_one(o), _one(r));
    }

    function test_revert_paused() public {
        vm.prank(guardian);
        vault.pause();
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _entry();
        vm.prank(operator);
        vm.expectRevert(InstantVault.IsPaused.selector);
        vault.openTrades(_one(o), _one(r));
    }

    function test_revert_badReading() public {
        InstantVault.SignedReading memory r = _entry();
        r.signature = _sign(aliceKey, vault.hashReading(r.eventId, r.reading)); // not the oracle
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        vault.openTrades(_one(o), _one(r));

        // A reading altered after the oracle signed it.
        r = _entry();
        r.reading.line = bytes32(uint256(r.reading.line) ^ 1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        vault.openTrades(_one(o), _one(r));

        // A reading moved to another event after the oracle signed it: the event id is part of what it signs.
        r = _entry();
        r.eventId = OTHER_EVENT;
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 0));
        vault.openTrades(_one(o), _one(r));
    }

    function test_revert_expired() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.deadline = uint64(block.timestamp - 1);
        _expectOpenRefused(_fill(it, aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.Expired);
    }

    function test_revert_badSide() public {
        InstantVault.Order memory it = _order(alice, 2, 1 * USDT, 30);
        _expectOpenRefused(
            _fill(it, aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.ModuleRefused, updown.BAD_SIDE()
        );
    }

    function test_revert_badStake() public {
        _expectOpenRefused(
            _fill(_order(alice, 0, 0, 30), aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.BadStake
        );
        _expectOpenRefused(
            _fill(_order(alice, 0, CENT + 1, 30), aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.BadStake
        );
    }

    function test_revert_badLength() public {
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 0), aliceSessionKey, 190, 0, 0),
            _entry(),
            InstantVault.Refusal.ModuleRefused,
            updown.BAD_TERMS()
        );
    }

    function test_revert_noPermission() public {
        // Signed by a key the wallet never authorised.
        (, uint256 strangerKey) = makeAddrAndKey("stranger");
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), strangerKey, 190, 0, 0), _entry(), InstantVault.Refusal.NoPermission
        );
        // Bob's session signing for Alice.
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), bobSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.NoPermission
        );
        // A malformed signature.
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        o.signature = hex"00";
        _expectOpenRefused(o, _entry(), InstantVault.Refusal.NoPermission);
        // The order altered after signing recovers some other key.
        o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        o.order.stake = 2 * USDT;
        _expectOpenRefused(o, _entry(), InstantVault.Refusal.NoPermission);
    }

    function test_revert_permissionExpiredOrRevoked() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.deadline = uint64(block.timestamp + 40 days);
        vm.warp(block.timestamp + 31 days);
        _expectOpenRefused(_fill(it, aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.NoPermission);

        vm.prank(bob);
        vault.revoke(bobSession);
        InstantVault.Order memory jt = _order(bob, 0, 1 * USDT, 30);
        _expectOpenRefused(_fill(jt, bobSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.NoPermission);
    }

    function test_revert_overPerTradeMax() public {
        _expectOpenRefused(
            _fill(_order(alice, 0, 100 * USDT + CENT, 30), aliceSessionKey, 190, 0, 0),
            _entry(),
            InstantVault.Refusal.OverPerTradeMax
        );
    }

    function test_revert_priceBelowSignedMinimum() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.minPriceX100 = 185;
        _expectOpenRefused(_fill(it, aliceSessionKey, 184, 0, 0), _entry(), InstantVault.Refusal.PriceBelowMin);
    }

    function test_revert_priceOutOfRange() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.minPriceX100 = 0;
        _expectOpenRefused(_fill(it, aliceSessionKey, 100, 0, 0), _entry(), InstantVault.Refusal.PriceOutOfRange);
        _expectOpenRefused(_fill(it, aliceSessionKey, 501, 0, 0), _entry(), InstantVault.Refusal.PriceOutOfRange);
    }

    function test_revert_feeAboveCeilingOrSignedMax() public {
        // Ceiling is 100 bps.
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 101, 0),
            _entry(),
            InstantVault.Refusal.FeeTooHigh
        );
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        it.maxFeeBps = 50;
        _expectOpenRefused(_fill(it, aliceSessionKey, 190, 51, 0), _entry(), InstantVault.Refusal.FeeTooHigh);
    }

    function test_revert_wrongMarket() public {
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _reading(OTHER_MARKET, seq, 600, 0),
            InstantVault.Refusal.WrongMarket
        );
    }

    function test_revert_entryOutOfRange() public {
        InstantVault.Order memory it = _order(alice, 0, 1 * USDT, 30);
        _expectOpenRefused(
            _fill(it, aliceSessionKey, 190, 0, 0),
            _reading(MARKET, _quotedSeq(it) - 1, 600, 0),
            InstantVault.Refusal.ModuleRefused,
            updown.ENTRY_OUT_OF_RANGE()
        );
        _expectOpenRefused(
            _fill(it, aliceSessionKey, 190, 0, 0),
            _reading(MARKET, _quotedSeq(it) + 4, 600, 0),
            InstantVault.Refusal.ModuleRefused,
            updown.ENTRY_OUT_OF_RANGE()
        );
    }

    function test_revert_duplicate() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _entry();
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        _expectOpenRefused(o, r, InstantVault.Refusal.Duplicate);

        // Twice in one batch: the first opens, the second is rejected at index 1.
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_order(bob, 0, 1 * USDT, 30), bobSessionKey, 190, 0, 0);
        items[1] = items[0];
        _openExpectRejected(items, _one(r), 1, InstantVault.Refusal.Duplicate);
        assertEq(_openStake(bob), 1 * USDT, "taken once");
    }

    function test_revert_duplicateAfterSettle() public {
        InstantVault.SignedReading memory r = _entry();
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        seq += 1;
        Opened memory c = _opened(vault.hashOrder(o.order), _record(o, r.reading, 0));
        _settleOne(c, 2_000);
        _expectOpenRefused(o, r, InstantVault.Refusal.Duplicate);
    }

    function test_revert_balanceShort() public {
        vm.prank(operator);
        vault.withdraw(alice, 490 * USDT);
        _expectOpenRefused(
            _fill(_order(alice, 0, 10 * USDT + CENT, 30), aliceSessionKey, 190, 0, 0),
            _entry(),
            InstantVault.Refusal.BalanceShort
        );
    }

    function test_revert_houseShort() public {
        uint256 take = _poolFree() - 89 * CENT;
        vm.prank(allocator);
        vault.sweepPool(EVENT, take);
        // A 1 USDT stake at 1.90 locks 90 cents; only 89 of the event's pool are free (the treasury holds more, and
        // does not count).
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0), _entry(), InstantVault.Refusal.HouseShort
        );
        // 89 cents is enough for a stake whose liability is 89: the pool is checked trade by trade.
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 98 * CENT, 191, 0, 0);
        assertEq(_poolLocked(), 89 * CENT);
        assertEq(_poolFree(), 0);
        assertTrue(vault.trades(c.id) != bytes32(0));
    }

    function test_houseShortRejectsOnlyTheOrderThatDoesNotFit() public {
        uint256 take = _poolFree() - 100 * CENT;
        vm.prank(allocator);
        vault.sweepPool(EVENT, take);
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0); // locks 90
        items[1] = _fill(_order(bob, 0, 1 * USDT, 30), bobSessionKey, 190, 0, 0); // 10 left: rejected
        _openExpectRejected(items, _one(_entry()), 1, InstantVault.Refusal.HouseShort);
        assertEq(_openStake(alice), 1 * USDT);
        assertEq(_openStake(bob), 0);
        assertEq(_poolLocked(), 90 * CENT);
    }

    function test_badItemDoesNotStopTheRest() public {
        InstantVault.Fill[] memory items = new InstantVault.Fill[](2);
        items[0] = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        items[1] = _fill(_order(bob, 0, 1 * USDT, 30), bobSessionKey, 190, 400, 0);
        _openExpectRejected(items, _one(_entry()), 1, InstantVault.Refusal.FeeTooHigh);
        assertEq(_openStake(alice), 1 * USDT, "the good trade opened");
        assertEq(_openStake(bob), 0);
    }

    function test_revert_badReadingIndex() public {
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 1);
        _expectOpenRefused(o, _entry(), InstantVault.Refusal.BadReadingIndex);
    }

    function test_revert_poolClosed() public {
        // An event whose pool was never opened.
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.PoolClosed
        );
        // An event whose pool was opened and closed again.
        _openPool(OTHER_EVENT, 10 * USDT);
        vm.prank(allocator);
        vault.closePool(OTHER_EVENT);
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.PoolClosed
        );
        // The zero event id never has a pool.
        _expectOpenRefused(
            _fill(_orderFor(bytes32(0), alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(bytes32(0), MARKET, seq, 600, 0),
            InstantVault.Refusal.PoolClosed
        );
    }

    function test_revert_readingOfAnotherEvent() public {
        // Same market id, but signed as a reading of another event: not this trade's reading.
        _expectOpenRefused(
            _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.WrongMarket
        );
    }

    /// The vault's checks run in a fixed order, shared with the Solana vault: daily loss, then the pool's existence,
    /// then its room.
    function test_poolChecksComeAfterDailyLossAndBeforeTheModule() public {
        // Closed pool and a bad side: the pool is checked before the module is asked.
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 2, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.PoolClosed
        );
        // Over the balance and into a closed pool: the balance comes first.
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 0, 100 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.PoolClosed
        );
        vm.prank(operator);
        vault.withdraw(alice, 450 * USDT);
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 0, 60 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.BalanceShort
        );
        // An empty open pool and a bad side: room is checked before the module.
        _openPool(OTHER_EVENT, 0);
        _expectOpenRefused(
            _fill(_orderFor(OTHER_EVENT, alice, 2, 1 * USDT, 30), aliceSessionKey, 190, 0, 0),
            _readingFor(OTHER_EVENT, MARKET, seq, 600, 0),
            InstantVault.Refusal.HouseShort
        );
    }
}

contract DailyLossTest is Base {
    function setUp() public override {
        super.setUp();
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        p.dailyLossLimit = 30 * USDT;
        _authorise(p, aliceKey);
        _deposit(alice, aliceSession, 500 * USDT);
    }

    function _try(uint256 stake) internal returns (bool ok) {
        InstantVault.Fill memory o = _fill(_order(alice, 0, stake, 30), aliceSessionKey, 190, 0, 0);
        InstantVault.SignedReading memory r = _reading(MARKET, seq, 600, 0);
        bytes32 id = vault.hashOrder(o.order);
        vm.recordLogs();
        vm.prank(operator);
        vault.openTrades(_one(o), _one(r));
        ok = vault.trades(id) != bytes32(0);
        if (ok) {
            seq += 1;
        } else {
            (bool found,, InstantVault.Refusal why) =
                _eventFor(vm.getRecordedLogs(), InstantVault.OrderRejected.selector, id);
            assertTrue(found);
            assertEq(uint8(why), uint8(InstantVault.Refusal.DailyLossLimit));
        }
    }

    function test_openStakesCountAsAtRisk() public {
        assertTrue(_try(20 * USDT));
        assertFalse(_try(10 * USDT + CENT));
        assertTrue(_try(10 * USDT));
    }

    function test_lossesCountFullStakeFeeIncluded() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 20 * USDT, 190, 100, 0);
        _settleOne(c, -5); // Up loses
        assertEq(_dayLoss(alice), 2_000);
        assertFalse(_try(10 * USDT + CENT));
        assertTrue(_try(10 * USDT));
    }

    function test_winsOffsetLosses() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 20 * USDT, 190, 0, 0);
        _settleOne(c, -5); // lost 20
        Opened memory d = _openOne(alice, aliceSessionKey, 1, 10 * USDT, 190, 0, 0);
        _settleOne(d, -5); // Down wins: +9 profit
        assertEq(_dayLoss(alice), 2_000 - 900);
        assertTrue(_try(19 * USDT));
    }

    /// A day in profit does not raise the limit: open stakes can outlive midnight, where the profit no longer
    /// counts, and losing them then would pass the next day's limit. Found by the deep invariant run.
    function test_profitDoesNotBuyRoomPastTheLimit() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 1, 20 * USDT, 400, 0, 0);
        _settleOne(c, -5); // Down wins: +60 profit
        assertEq(_dayLoss(alice), -6_000);
        assertFalse(_try(30 * USDT + CENT));
        assertTrue(_try(30 * USDT));
    }

    function test_tiesAndVoidsDoNotCount() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 20 * USDT, 190, 100, 7);
        _settleOne(c, 7);
        assertEq(_dayLoss(alice), 0);
        assertTrue(_try(30 * USDT));
    }

    function test_resetsAtDayBoundary() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 0, 0);
        _settleOne(c, -1);
        assertFalse(_try(CENT));
        // Day boundary is midnight UTC+8 (offset 8h).
        uint256 nextDay = ((block.timestamp + 8 hours) / 1 days + 1) * 1 days - 8 hours;
        vm.warp(nextDay - 1);
        assertFalse(_try(CENT));
        vm.warp(nextDay);
        assertEq(vault.today(), (nextDay + 8 hours) / 1 days);
        assertTrue(_try(30 * USDT));
    }
}

contract SettleTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 500 * USDT);
        _deposit(bob, bobSession, 500 * USDT);
    }

    function test_wonPaysNetTimesPriceAndTakesFee() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 1_000);
        _settleOne(c, 1_001);
        // net 990 cents x 1.90 = 1,881 cents back; fee 10 cents; house paid 891.
        assertEq(_balance(alice), 490 * USDT + 1_881 * CENT);
        assertEq(_fees(), 10 * CENT);
        // The fee waits in the event's pool; it moves to the fee balance when the pool is swept or closed.
        assertEq(_poolFees(EVENT), 10 * CENT);
        assertEq(_feeBalance(), 0);
        assertEq(_poolFree(), houseBefore - 891 * CENT);
        assertEq(_poolLocked(), 0);
        assertEq(_poolTrades(EVENT), 0);
        assertEq(_openStake(alice), 0);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }

    function test_lostHouseKeepsNetAndFeeSeparate() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 1_000);
        _settleOne(c, 999);
        assertEq(_balance(alice), 490 * USDT);
        assertEq(_fees(), 10 * CENT);
        assertEq(_poolFree(), houseBefore + 990 * CENT);
        assertEq(_poolLocked(), 0);
    }

    function test_tiedReturnsWholeStakeFeeIncluded() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 1, 10 * USDT, 190, 100, -500);
        _settleOne(c, -500);
        assertEq(_balance(alice), 500 * USDT);
        assertEq(_fees(), 0);
        assertEq(_poolFree(), houseBefore);
    }

    function test_feeRoundsDownToTheCent() public {
        // 99 cents at 1%: 0.99 cents of fee rounds to nothing.
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 99 * CENT, 190, 100, 0);
        _settleOne(c, 1);
        assertEq(_fees(), 0);
        assertEq(_balance(alice), 500 * USDT - 99 * CENT + 188 * CENT); // 99 x 1.90 = 188.1 -> 188
    }

    function test_feeRateFixedAtOpen() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        vm.prank(admin);
        vault.setFeeBps(0);
        _settleOne(c, -1);
        assertEq(_fees(), 10 * CENT, "a trade keeps the rate it opened with");
    }

    function test_settleOnExactBoundaryAndMaxOvershoot() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _settleAt(c, 5, 629, 650); // 20 s past 630: allowed
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }

    function test_prevMayBeTheEntryReading() public {
        InstantVault.SignedReading memory entry = _reading(MARKET, seq, 600, 0);
        InstantVault.Fill memory o = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        vm.prank(operator);
        vault.openTrades(_one(o), _one(entry));
        Opened memory c = _opened(vault.hashOrder(o.order), _record(o, entry.reading, 0));
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 640, 3);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        vm.prank(operator);
        vault.settleTrades(items, _two(entry, q));
        assertEq(_balance(alice), 500 * USDT + 90 * CENT);
    }

    function test_batchSettlesManyOnOneReadingPair() public {
        Opened memory a = _openOne(alice, aliceSessionKey, 0, 2 * USDT, 190, 100, 50);
        seq -= 1; // same entry reading seq for bob, same clock
        Opened memory b = _openOne(bob, bobSessionKey, 1, 3 * USDT, 210, 0, 50);
        InstantVault.SignedReading memory p = _reading(MARKET, seq, 629, 50);
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 631, 80);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](2);
        items[0] = InstantVault.SettleItem({id: a.id, trade: a.rec, evidence: _idx(0, 1), witness: ""});
        items[1] = InstantVault.SettleItem({id: b.id, trade: b.rec, evidence: _idx(0, 1), witness: ""});
        vm.prank(operator);
        vault.settleTrades(items, _two(p, q));
        // Alice Up wins: net 198 x 1.90 = 376 cents. Bob Down loses.
        assertEq(_balance(alice), 498 * USDT + 376 * CENT);
        assertEq(_balance(bob), 497 * USDT);
        assertEq(_fees(), 2 * CENT);
        assertEq(_poolLocked(), 0);
    }

    function test_worksWhilePaused() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.prank(guardian);
        vault.pause();
        _settleOne(c, 1);
    }

    function _expectSettleRefused(
        Opened memory c,
        InstantVault.SignedReading memory p,
        InstantVault.SignedReading memory q,
        InstantVault.Refusal why
    ) internal {
        _expectSettleRefused(c, p, q, why, 0);
    }

    function _expectSettleRefused(
        Opened memory c,
        InstantVault.SignedReading memory p,
        InstantVault.SignedReading memory q,
        InstantVault.Refusal why,
        uint16 code
    ) internal {
        InstantVault.SettleItem[] memory items = _settleItem(c);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, why, code));
        vault.settleTrades(items, _two(p, q));
    }

    function _expectSettleSkipped(
        Opened memory c,
        InstantVault.SignedReading memory p,
        InstantVault.SignedReading memory q,
        InstantVault.Refusal why
    ) internal {
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        uint256 balanceBefore = _balance(c.rec.wallet);
        uint256 freeBefore = _poolFree();
        uint256 feesBefore = _fees();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(c.id, 0, why);
        vm.prank(operator);
        vault.settleTrades(items, _two(p, q));
        assertEq(_balance(c.rec.wallet), balanceBefore);
        assertEq(_poolFree(), freeBefore);
        assertEq(_fees(), feesBefore);
    }

    function test_revert_notOperator() public {
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](0);
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.settleTrades(items, new InstantVault.SignedReading[](0));
    }

    function test_revert_badReading() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SignedReading memory p = _reading(MARKET, seq, 629, 0);
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 630, 9);
        q.reading.line = _line(10);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 1), witness: ""});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.BadReading.selector, 1));
        vault.settleTrades(items, _two(p, q));
    }

    function test_revert_unknownTrade() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SignedReading memory p = _reading(MARKET, seq, 629, 0);
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 630, 9);
        // A record that does not match what was opened (operator claims a better price for the house).
        c.rec.priceX100 = 150;
        _expectSettleRefused(c, p, q, InstantVault.Refusal.UnknownTrade);
        c.rec.priceX100 = 190;
        // A trade that was never opened.
        Opened memory never = c;
        bytes32 realId = c.id;
        never.id = keccak256("never opened");
        _expectSettleRefused(never, p, q, InstantVault.Refusal.UnknownTrade);
        c.id = realId;
    }

    function test_settlingTwiceIsSkipped_retrySafe() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _settleOne(c, 9);
        // A resent batch: already final, so it changes nothing and does not stop the batch.
        _expectSettleSkipped(
            c, _reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, -9), InstantVault.Refusal.AlreadyFinal
        );
    }

    function test_skippedItemDoesNotStopTheRest() public {
        Opened memory a = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        seq -= 1;
        Opened memory b = _openOne(bob, bobSessionKey, 0, 1 * USDT, 190, 0, 0);
        _settleOne(a, 5);
        InstantVault.SignedReading memory p = _reading(MARKET, seq, 629, 0);
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 630, 5);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](2);
        items[0] = InstantVault.SettleItem({id: a.id, trade: a.rec, evidence: _idx(0, 1), witness: ""});
        items[1] = InstantVault.SettleItem({id: b.id, trade: b.rec, evidence: _idx(0, 1), witness: ""});
        vm.prank(operator);
        vault.settleTrades(items, _two(p, q));
        assertEq(vault.trades(b.id), bytes32(uint256(1)), "b settled");
        assertEq(_balance(bob), 500 * USDT + 90 * CENT);
    }

    function test_revert_badReadingIndex() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        InstantVault.SettleItem[] memory items = new InstantVault.SettleItem[](1);
        items[0] = InstantVault.SettleItem({id: c.id, trade: c.rec, evidence: _idx(0, 2), witness: ""});
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 9));
        vm.prank(operator);
        vm.expectRevert(
            abi.encodeWithSelector(InstantVault.SettleRefused.selector, 0, InstantVault.Refusal.BadReadingIndex, 0)
        );
        vault.settleTrades(items, rs);
    }

    /// A trade its player's exit handed back is skipped, as before, and its lock (90 cents) goes back to its pool.
    function test_staleAfterExitIsSkippedAndReleased() public {
        uint256 freeBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        assertEq(_poolLocked(), 90 * CENT, "the exit leaves the lock in the pool");
        assertEq(_poolTrades(EVENT), 1);
        InstantVault.SettleItem[] memory items = _settleItem(c);
        InstantVault.SignedReading[] memory rs = _two(_reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 9));
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.StaleReleased(c.id, alice, EVENT, 90 * CENT);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(c.id, 0, InstantVault.Refusal.StaleTrade);
        vm.prank(operator);
        vault.settleTrades(items, rs);
        assertEq(_poolLocked(), 0);
        assertEq(_poolFree(), freeBefore);
        assertEq(_poolTrades(EVENT), 0);
        assertEq(_balance(alice), 0, "nothing more to the player: the exit refunded the stake");
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
        // Named again: already final.
        _expectSettleSkipped(
            c, _reading(MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 9), InstantVault.Refusal.AlreadyFinal
        );
    }

    function test_revert_evidenceOfAnotherEvent() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _expectSettleRefused(
            c,
            _readingFor(OTHER_EVENT, MARKET, seq, 629, 0),
            _reading(MARKET, seq + 1, 630, 9),
            InstantVault.Refusal.WrongMarket
        );
        _expectSettleRefused(
            c,
            _reading(MARKET, seq, 629, 0),
            _readingFor(OTHER_EVENT, MARKET, seq + 1, 630, 9),
            InstantVault.Refusal.WrongMarket
        );
        // A record claiming the other event is not the trade that opened.
        c.rec.eventId = OTHER_EVENT;
        _expectSettleRefused(
            c,
            _readingFor(OTHER_EVENT, MARKET, seq, 629, 0),
            _readingFor(OTHER_EVENT, MARKET, seq + 1, 630, 9),
            InstantVault.Refusal.UnknownTrade
        );
    }

    function test_revert_wrongMarket() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _expectSettleRefused(
            c, _reading(OTHER_MARKET, seq, 629, 0), _reading(MARKET, seq + 1, 630, 9), InstantVault.Refusal.WrongMarket
        );
        _expectSettleRefused(
            c, _reading(MARKET, seq, 629, 0), _reading(OTHER_MARKET, seq + 1, 630, 9), InstantVault.Refusal.WrongMarket
        );
    }

    function test_revert_notConsecutive() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        // A gap: a reading could lie between them.
        _expectSettleRefused(
            c,
            _reading(MARKET, seq, 629, 0),
            _reading(MARKET, seq + 2, 630, 9),
            InstantVault.Refusal.NotDecided,
            updown.NOT_CONSECUTIVE()
        );
        // Out of order.
        _expectSettleRefused(
            c,
            _reading(MARKET, seq + 1, 629, 0),
            _reading(MARKET, seq, 630, 9),
            InstantVault.Refusal.NotDecided,
            updown.NOT_CONSECUTIVE()
        );
        // Both before the entry reading.
        uint64 e = c.entrySeq;
        _expectSettleRefused(
            c,
            _reading(MARKET, e - 2, 629, 0),
            _reading(MARKET, e - 1, 630, 9),
            InstantVault.Refusal.NotDecided,
            updown.NOT_CONSECUTIVE()
        );
    }

    function test_revert_notFirstAtOrAfter() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        // Not yet due: the "settle" reading is before 630.
        _expectSettleRefused(
            c,
            _reading(MARKET, seq, 628, 0),
            _reading(MARKET, seq + 1, 629, 9),
            InstantVault.Refusal.NotDecided,
            updown.NOT_FIRST_AT_OR_AFTER()
        );
        // Not the first: the previous reading was already at 630.
        _expectSettleRefused(
            c,
            _reading(MARKET, seq, 630, 0),
            _reading(MARKET, seq + 1, 631, 9),
            InstantVault.Refusal.NotDecided,
            updown.NOT_FIRST_AT_OR_AFTER()
        );
    }

    /// A settle reading later than the player signed for: module 1 proves the trade cannot be fairly decided, and
    /// the whole stake comes back, fee included, under the reason `late_tick`.
    function test_lateSettleReadingIsAProvenVoid() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        InstantVault.SignedReading memory p = _reading(MARKET, seq, 629, 0);
        InstantVault.SignedReading memory q = _reading(MARKET, seq + 1, 651, 9);
        InstantVault.SettleItem[] memory items = _settleItem(c);
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.TradeSettled(c.id, alice, EVENT, 1_000_000, 0, "late_tick", 10 * USDT, 0);
        vm.prank(operator);
        vault.settleTrades(items, _two(p, q));
        assertEq(_balance(alice), 500 * USDT);
        assertEq(_fees(), 0);
        assertEq(_poolFree(), houseBefore);
        assertEq(_poolLocked(), 0);
        assertEq(_dayLoss(alice), 0);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }
}

contract VoidTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 500 * USDT);
    }

    function _void(Opened memory c, bytes32 reason) internal {
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: c.id, trade: c.rec, reason: reason});
        vm.prank(operator);
        vault.voidTrades(items);
    }

    function _expectVoidSkipped(Opened memory c, InstantVault.Refusal why) internal {
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: c.id, trade: c.rec, reason: "match_gone"});
        uint256 freeBefore = _poolFree();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(c.id, 0, why);
        vm.prank(operator);
        vault.voidTrades(items);
        assertEq(_poolFree(), freeBefore);
    }

    function _expectVoidRefused(Opened memory c, bytes32 reason, InstantVault.Refusal why) internal {
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: c.id, trade: c.rec, reason: reason});
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.VoidRefused.selector, 0, why));
        vault.voidTrades(items);
    }

    function test_voidRefundsWholeStakeAndReleasesHouse() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 100, 0);
        _void(c, "late_tick");
        assertEq(_balance(alice), 500 * USDT);
        assertEq(_fees(), 0);
        assertEq(_poolFree(), houseBefore);
        assertEq(_poolLocked(), 0);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
    }

    /// Any non-zero reason is accepted: the engine's own reasons, and reasons for games not yet built.
    function test_anyReasonIsAccepted() public {
        bytes32[6] memory reasons =
            [bytes32("match_gone"), "pit_after", "gaps_unsettled", "not_together", "cancelled", "a_future_game_reason"];
        for (uint256 k; k < reasons.length; ++k) {
            Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
            vm.expectEmit(true, true, true, true, address(vault));
            emit InstantVault.TradeVoided(c.id, alice, EVENT, reasons[k], 1 * USDT);
            _void(c, reasons[k]);
        }
    }

    function test_worksWhilePaused() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.prank(guardian);
        vault.pause();
        _void(c, "match_gone");
    }

    function test_revert_notOperator() public {
        vm.expectRevert(InstantVault.NotOperator.selector);
        vault.voidTrades(new InstantVault.VoidItem[](0));
    }

    function test_revert_zeroReason() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        _expectVoidRefused(c, bytes32(0), InstantVault.Refusal.BadVoidReason);
    }

    function test_revert_unknownOrAlreadyFinal() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        c.rec.stakeUnits += 1; // claim a bigger refund
        _expectVoidRefused(c, "match_gone", InstantVault.Refusal.UnknownTrade);
        c.rec.stakeUnits -= 1;
        _void(c, "match_gone");
        // Already final: a retried void is skipped and changes nothing.
        uint256 balanceBefore = _balance(alice);
        _expectVoidSkipped(c, InstantVault.Refusal.AlreadyFinal);
        assertEq(_balance(alice), balanceBefore);
    }

    function test_staleAfterExitIsSkippedAndReleased() public {
        uint256 freeBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        InstantVault.VoidItem[] memory items = new InstantVault.VoidItem[](1);
        items[0] = InstantVault.VoidItem({id: c.id, trade: c.rec, reason: "match_gone"});
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.StaleReleased(c.id, alice, EVENT, 90 * CENT);
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(c.id, 0, InstantVault.Refusal.StaleTrade);
        vm.prank(operator);
        vault.voidTrades(items);
        assertEq(_poolFree(), freeBefore);
        assertEq(_poolLocked(), 0);
        assertEq(_poolTrades(EVENT), 0);
        assertEq(_balance(alice), 0);
        _expectVoidSkipped(c, InstantVault.Refusal.AlreadyFinal);
    }
}

contract WithdrawTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function test_operatorWithdrawsToOwner() public {
        uint256 before = usdt.balanceOf(alice);
        vm.prank(operator);
        vault.withdraw(alice, 40 * USDT);
        assertEq(usdt.balanceOf(alice), before + 40 * USDT);
        assertEq(_balance(alice), 60 * USDT);
    }

    function test_userWithdrawsAll() public {
        uint256 before = usdt.balanceOf(alice);
        _walletWithdraw(alice, type(uint256).max);
        assertEq(usdt.balanceOf(alice), before + 100 * USDT);
        assertEq(_balance(alice), 0);
    }

    /// The wallet's own withdraw opens only once its request has waited the wallet delay, to the second.
    function test_walletWaitsForItsRequest() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.WithdrawalNotReady.selector, 0));
        vault.withdraw(alice, 1);

        uint256 at = block.timestamp + vault.walletDelaySeconds();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.WithdrawalRequested(alice, at);
        vm.prank(alice);
        vault.requestWithdrawal();
        assertEq(_withdrawableAt(alice), at);

        vm.warp(at - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.WithdrawalNotReady.selector, at));
        vault.withdraw(alice, 1);

        vm.warp(at);
        vm.prank(alice);
        vault.withdraw(alice, 1);
        assertEq(_balance(alice), 100 * USDT - 1);
    }

    /// A request moves nothing and sets nothing aside: the balance can still be staked in full.
    function test_requestMovesNothing() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        assertEq(_balance(alice), 100 * USDT);
        assertEq(vault.balanceOf(alice), 100 * USDT);
        _openOne(alice, aliceSessionKey, 0, 100 * USDT, 190, 0, 0);
        assertEq(_openStake(alice), 100 * USDT);
    }

    /// Each request serves one withdrawal; a second needs a new request and a new wait.
    function test_oneRequestOneWithdrawal() public {
        _walletWithdraw(alice, 10 * USDT);
        assertEq(_withdrawableAt(alice), 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.WithdrawalNotReady.selector, 0));
        vault.withdraw(alice, 10 * USDT);
    }

    /// Amount 0 takes the request back, before or after it matures, and moves nothing.
    function test_zeroTakesTheRequestBack() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.WithdrawalRequested(alice, 0);
        vm.prank(alice);
        vault.withdraw(alice, 0);
        assertEq(_withdrawableAt(alice), 0);
        assertEq(_balance(alice), 100 * USDT);

        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        vm.prank(alice);
        vault.withdraw(alice, 0);
        assertEq(_withdrawableAt(alice), 0);
        assertEq(_balance(alice), 100 * USDT);
    }

    function test_newRequestStartsTheWaitAgain() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds() - 1);
        vm.prank(alice);
        vault.requestWithdrawal();
        uint256 at = block.timestamp + vault.walletDelaySeconds();
        assertEq(_withdrawableAt(alice), at);
        vm.warp(at - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.WithdrawalNotReady.selector, at));
        vault.withdraw(alice, 1);
    }

    /// Nothing the operator does sets, clears or delays a wallet's request: it is the wallet's way to its free
    /// balance past an operator that ignores it.
    function test_operatorCannotBlockOrResetARequest() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        uint32 at = _withdrawableAt(alice);
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 10 * USDT, 190, 0, 0);
        _settleOne(c, 1);
        vm.startPrank(operator);
        vault.withdraw(alice, 1 * USDT);
        vault.deposit(alice, aliceSession, 1 * USDT);
        vm.stopPrank();
        _authorise(_permission(alice, makeAddr("tablet"), 1), aliceKey);
        assertEq(_withdrawableAt(alice), at);
        vm.warp(at);
        vm.prank(alice);
        vault.withdraw(alice, type(uint256).max);
        assertEq(_balance(alice), 0);
    }

    function test_openStakeStaysUntilSettled() public {
        _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 0, 0);
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        vm.prank(alice);
        vm.expectRevert(InstantVault.InsufficientBalance.selector);
        vault.withdraw(alice, 70 * USDT + 1);
        vm.prank(alice);
        vault.withdraw(alice, type(uint256).max);
        assertEq(_openStake(alice), 30 * USDT);
        assertEq(_balance(alice), 0);
    }

    function test_worksWhilePaused() public {
        vm.prank(guardian);
        vault.pause();
        _walletWithdraw(alice, 1);
        vm.prank(operator);
        vault.withdraw(alice, 1);
        assertEq(_balance(alice), 100 * USDT - 2);
    }

    function test_revert_notAllowed() public {
        vm.prank(bob);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.withdraw(alice, 1);
        vm.prank(admin);
        vm.expectRevert(InstantVault.NotAllowed.selector);
        vault.withdraw(alice, 1);
    }

    function test_revert_overBalance() public {
        vm.prank(operator);
        vm.expectRevert(InstantVault.InsufficientBalance.selector);
        vault.withdraw(alice, 100 * USDT + 1);
    }

    function test_revert_transferFails() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + vault.walletDelaySeconds());
        usdt.setReturnFalse(true);
        vm.prank(alice);
        vm.expectRevert(InstantVault.TransferFailed.selector);
        vault.withdraw(alice, 1);
        assertGt(_withdrawableAt(alice), 0, "a failed withdrawal keeps the request");
    }

    /// Exit pays everything, so it also clears a request: money deposited later waits for a new one.
    function test_exitClearsTheRequest() public {
        vm.prank(alice);
        vault.requestWithdrawal();
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        assertEq(_withdrawableAt(alice), 0);
    }
}

contract ExitTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function test_revert_operatorActive() public {
        uint256 t = vm.getBlockTimestamp();
        vm.prank(alice);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
        vm.warp(t + 6 hours - 1);
        vm.prank(alice);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
    }

    function test_afterSilenceRefundsOpenStakesAndSendsAll() public {
        uint256 houseBefore = _poolFree();
        _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 100, 0);
        vm.warp(block.timestamp + 6 hours);
        uint256 before = usdt.balanceOf(alice);
        vm.prank(alice);
        vault.exit();
        assertEq(usdt.balanceOf(alice), before + 100 * USDT);
        assertEq(_balance(alice), 0);
        assertEq(_openStake(alice), 0);
        (,, uint48 liab, uint32 epoch,,,,) = vault.players(alice);
        assertEq(liab, 0);
        assertEq(epoch, 1);
        // The handed-back trade keeps its lock (fee 30, net 2,970, liability 2,673 cents) in its pool until released.
        assertEq(_poolLocked(), 2_673 * CENT);
        assertEq(_poolFree(), houseBefore - 2_673 * CENT);
        assertEq(_poolTrades(EVENT), 1);
    }

    /// Anyone can return a handed-back trade's lock to its pool; the player is not paid twice.
    function test_releaseStaleByAnyone() public {
        uint256 houseBefore = _poolFree();
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 100, 0);
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        uint256 aliceTokens = usdt.balanceOf(alice);
        vm.expectEmit(true, true, true, true, address(vault));
        emit InstantVault.StaleReleased(c.id, alice, EVENT, 2_673 * CENT);
        vm.prank(makeAddr("anyone"));
        vault.releaseStale(_ref(c));
        assertEq(_poolLocked(), 0);
        assertEq(_poolFree(), houseBefore);
        assertEq(_poolTrades(EVENT), 0);
        assertEq(usdt.balanceOf(alice), aliceTokens);
        assertEq(vault.trades(c.id), bytes32(uint256(1)));
        // Again: already final, skipped.
        vm.expectEmit(true, false, false, true, address(vault));
        emit InstantVault.TradeSkipped(c.id, 0, InstantVault.Refusal.AlreadyFinal);
        vault.releaseStale(_ref(c));
    }

    function test_revert_releaseStaleOfALiveOrUnknownTrade() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 100, 0);
        vm.expectRevert(abi.encodeWithSelector(InstantVault.NotStale.selector, 0));
        vault.releaseStale(_ref(c));
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        // A record that does not match: a smaller stake would release less than was locked.
        c.rec.stakeUnits -= 1;
        vm.expectRevert(abi.encodeWithSelector(InstantVault.NotStale.selector, 0));
        vault.releaseStale(_ref(c));
    }

    function test_anyOperatorActionResetsSilence() public {
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 5 hours);
        _deposit(bob, bobSession, 1);
        vm.warp(t + 10 hours);
        vm.prank(alice);
        vm.expectRevert(InstantVault.OperatorActive.selector);
        vault.exit();
    }

    function test_stuckTradeOpensExitWhileOperatorBusy() public {
        _openOne(alice, aliceSessionKey, 0, 30 * USDT, 190, 0, 0);
        // The operator keeps posting for others but never settles Alice's trade.
        uint256 t = vm.getBlockTimestamp();
        for (uint256 k; k < 6; ++k) {
            t += 1 hours;
            vm.warp(t);
            _deposit(bob, bobSession, 1);
        }
        uint256 before = usdt.balanceOf(alice);
        vm.prank(alice);
        vault.exit();
        assertEq(usdt.balanceOf(alice), before + 100 * USDT);
    }

    function test_worksWhilePausedAndPlayerCanPlayAgain() public {
        vm.prank(guardian);
        vault.pause();
        vm.warp(block.timestamp + 6 hours);
        vm.prank(alice);
        vault.exit();
        vm.prank(admin);
        vault.unpause();
        _deposit(alice, aliceSession, 10 * USDT);
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        assertEq(c.rec.epoch, 1);
        _settleOne(c, 1);
    }

    function test_revert_nothingToExit() public {
        vm.warp(block.timestamp + 6 hours);
        vm.prank(bob);
        vm.expectRevert(InstantVault.NothingToExit.selector);
        vault.exit();
    }
}

contract RevokeDelayTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 10 * USDT);
    }

    /// A revoke ends the key's permission a wallet delay from now, so orders it signed that were already accepted
    /// still land within that time.
    function test_revokedKeyStillLandsAcceptedOrdersWithinTheDelay() public {
        InstantVault.Fill memory accepted = _fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0);
        uint256 until = block.timestamp + vault.walletDelaySeconds();
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.Revoked(alice, aliceSession, until);
        vm.prank(alice);
        vault.revoke(aliceSession);
        (, uint32 validUntil,,) = vault.permissions(alice, aliceSession);
        assertEq(validUntil, until);

        vm.prank(operator);
        vault.deposit(alice, aliceSession, 1);
        vm.warp(accepted.order.deadline);
        assertTrue(_land(accepted), "the accepted order opened");
    }
}

contract RevokeTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 10 * USDT);
    }

    /// After the delay the key signs nothing: no deposit, no fill. Trades already open stand, and the revoked
    /// permission cannot be replayed (its nonce is spent).
    function test_revokeStopsDepositsAndFillsAfterTheDelayButOpenTradesStand() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 1 * USDT, 190, 0, 0);
        vm.prank(alice);
        vault.revoke(aliceSession);
        vm.warp(block.timestamp + vault.walletDelaySeconds() + 1);
        vm.prank(operator);
        vm.expectRevert(InstantVault.PermissionExpired.selector);
        vault.deposit(alice, aliceSession, 1);
        _openExpectRejected(
            _one(_fill(_order(alice, 0, 1 * USDT, 30), aliceSessionKey, 190, 0, 0)),
            _one(_reading(MARKET, seq, 600, 0)),
            0,
            InstantVault.Refusal.NoPermission
        );
        _settleOne(c, 1);
        InstantVault.Permission memory p = _permission(alice, aliceSession, 1);
        bytes memory sig = _sign(aliceKey, vault.hashPermission(p));
        vm.prank(operator);
        vm.expectRevert(InstantVault.StaleNonce.selector);
        vault.authorise(p, sig);
    }

    /// A revoke only ever brings the end forward; a key with no permission stays without one.
    function test_revokeNeverLengthensAPermission() public {
        InstantVault.Permission memory p = _permission(alice, aliceSession, 2);
        p.validUntil = uint64(block.timestamp + 60);
        _authorise(p, aliceKey);
        vm.prank(alice);
        vault.revoke(aliceSession);
        (, uint32 validUntil,,) = vault.permissions(alice, aliceSession);
        assertEq(validUntil, block.timestamp + 60);

        address never = makeAddr("never authorised");
        vm.expectEmit(true, true, false, true, address(vault));
        emit InstantVault.Revoked(alice, never, 0);
        vm.prank(alice);
        vault.revoke(never);
        (, validUntil,,) = vault.permissions(alice, never);
        assertEq(validUntil, 0);
    }
}

contract AdminTest is Base {
    function test_fundAndWithdrawHouse() public {
        uint256 t = _treasury();
        uint256 pool = _poolFree();
        vm.prank(admin);
        vault.fundHouse(5 * USDT);
        assertEq(_treasury(), t + 5 * USDT);
        address sink = makeAddr("sink");
        vm.prank(admin);
        vault.withdrawHouse(sink, 7 * USDT);
        assertEq(usdt.balanceOf(sink), 7 * USDT);
        assertEq(_treasury(), t - 2 * USDT);
        assertEq(_poolFree(), pool, "the treasury's moves never touch a pool");
    }

    function test_revert_fundHouse() public {
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.fundHouse(1);
        usdt.setReturnFalse(true);
        vm.prank(admin);
        vm.expectRevert(InstantVault.TransferFailed.selector);
        vault.fundHouse(1);
    }

    function test_revert_withdrawHouse() public {
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.withdrawHouse(admin, 1);
        vm.prank(admin);
        vm.expectRevert(InstantVault.ZeroAddress.selector);
        vault.withdrawHouse(address(0), 1);
    }

    /// The admin withdraws treasury money only: never a pool's, free or locked.
    function test_revert_withdrawHouseCannotTouchPools() public {
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
        _openOne(alice, aliceSessionKey, 0, 100 * USDT, 190, 0, 0);
        uint256 t = _treasury();
        uint256 free = _poolFree();
        vm.prank(admin);
        vm.expectRevert(InstantVault.InsufficientHouse.selector);
        vault.withdrawHouse(admin, t + 1);
        vm.prank(admin);
        vault.withdrawHouse(admin, t);
        assertEq(_treasury(), 0);
        assertEq(_poolLocked(), 90 * USDT);
        assertEq(_poolFree(), free);
        vm.prank(admin);
        vm.expectRevert(InstantVault.InsufficientHouse.selector);
        vault.withdrawHouse(admin, 1);
    }

    function test_setFeeBps() public {
        vm.prank(admin);
        vault.setFeeBps(500);
        (,, uint16 bps,) = vault.state();
        assertEq(bps, 500);
        vm.prank(admin);
        vm.expectRevert(InstantVault.FeeAboveLimit.selector);
        vault.setFeeBps(501);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeBps(1);
    }

    function test_setFeeRecipient() public {
        address r = makeAddr("finance");
        vm.prank(admin);
        vault.setFeeRecipient(r);
        assertEq(vault.feeRecipient(), r);
        vm.prank(admin);
        vm.expectRevert(InstantVault.ZeroAddress.selector);
        vault.setFeeRecipient(address(0));
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeRecipient(r);
    }

    function test_twoStepAdmin() public {
        address safe = makeAddr("safe");
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.transferAdmin(safe);

        vm.prank(admin);
        vault.transferAdmin(safe);
        assertEq(vault.admin(), admin, "nothing moves until accepted");

        vm.prank(makeAddr("someone"));
        vm.expectRevert(InstantVault.NotPendingAdmin.selector);
        vault.acceptAdmin();

        vm.prank(safe);
        vault.acceptAdmin();
        assertEq(vault.admin(), safe);
        assertEq(vault.pendingAdmin(), address(0));

        vm.prank(admin);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.setFeeBps(1);
    }

    function test_transferAdminCanBeCancelled() public {
        address safe = makeAddr("safe");
        vm.startPrank(admin);
        vault.transferAdmin(safe);
        vault.transferAdmin(address(0));
        vm.stopPrank();
        vm.prank(safe);
        vm.expectRevert(InstantVault.NotPendingAdmin.selector);
        vault.acceptAdmin();
        // With nothing pending, address(0) cannot accept either.
        vm.prank(address(0));
        vm.expectRevert(InstantVault.NotPendingAdmin.selector);
        vault.acceptAdmin();
    }

    function test_pauseAndUnpause() public {
        vm.expectRevert(InstantVault.NotGuardian.selector);
        vault.pause();
        vm.prank(admin);
        vm.expectRevert(InstantVault.NotGuardian.selector);
        vault.pause();

        vm.prank(guardian);
        vault.pause();
        (,,, bool paused) = vault.state();
        assertTrue(paused);

        vm.prank(guardian);
        vm.expectRevert(InstantVault.NotAdmin.selector);
        vault.unpause();
        vm.prank(admin);
        vault.unpause();
        (,,, paused) = vault.state();
        assertFalse(paused);
    }
}

contract FeesTest is Base {
    function setUp() public override {
        super.setUp();
        _authoriseDefaults();
        _deposit(alice, aliceSession, 100 * USDT);
    }

    function test_anyoneSweepsWholeBalanceToRecipient() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 50 * USDT, 190, 100, 0);
        _settleOne(c, -1);
        // The fee sits in the event's pool until the allocator sweeps or closes it: nothing to pay before.
        vault.withdrawFees();
        assertEq(usdt.balanceOf(feeRecipient), 0);
        _sweepFees(EVENT);
        assertEq(_feeBalance(), 50 * CENT);
        vm.prank(guardian);
        vault.pause();
        vm.prank(makeAddr("anyone"));
        vault.withdrawFees();
        assertEq(usdt.balanceOf(feeRecipient), 50 * CENT);
        assertEq(_fees(), 0);
    }

    function test_zeroBalanceIsANoOp() public {
        vault.withdrawFees();
        assertEq(usdt.balanceOf(feeRecipient), 0);
    }

    function test_revert_transferFails() public {
        Opened memory c = _openOne(alice, aliceSessionKey, 0, 50 * USDT, 190, 100, 0);
        _settleOne(c, -1);
        _sweepFees(EVENT);
        usdt.setReturnFalse(true);
        vm.expectRevert(InstantVault.TransferFailed.selector);
        vault.withdrawFees();
    }
}

/// The fee rounded up instead of down, as the owner may choose.
contract FeeRoundsUpTest is Base {
    function _config() internal view override returns (InstantVault.Config memory c) {
        c = super._config();
        c.feeRoundsUp = true;
    }

    function test_feeRoundsUp() public view {
        assertEq(vault.feeOf(99, 100), 1);
        assertEq(vault.feeOf(100, 100), 1);
        assertEq(vault.feeOf(101, 100), 2);
        assertEq(vault.feeOf(0, 100), 0);
    }
}
