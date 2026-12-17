// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, IRuleModule} from "./RuleModule.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @title InstantVault v1: one pool per event
/// @notice Custody and settlement for Crisp's Instant Markets on BSC. It holds, in one token (BSC USDT), each player's
///         balance, a treasury, one pool per event (a race, a match, a game) and accrued fees. Every trade draws on its
///         own event's pool and on nothing else, so an event can lose at most what its pool holds; all of an event's
///         markets share that pool. The allocator moves free money between the treasury and the pools. The operator
///         posts fills and settles in batches; every payout follows from readings signed by the oracle, each naming
///         its event, and orders signed by the players' session keys. The vault knows no market type: a rule module
///         named in each order says whether it may open a trade and how the trade came out, and the vault does all the
///         arithmetic. Modules are added behind the key-change delay and are never replaced. There is no upgrade path.
/// @dev    Amounts in signed messages and in storage are token base units (wei), except where a name ends in
///         `Units`: a trade's stake, fee, payout and liability, and a pool's books, are counted in whole `unit`s (one
///         cent of 18-decimal USDT by default), which is where the engine's "rounded down to a whole coin" lands
///         on-chain.
contract InstantVault {
    // ------------------------------------------------------------------------------------------------------ types

    /// @notice A standing permission, signed by the wallet: lets `sessionKey` sign orders for `wallet`.
    /// @dev    `balanceCap`, `perTradeMax` and `dailyLossLimit` are token base units.
    struct Permission {
        address wallet;
        address sessionKey;
        uint256 balanceCap;
        uint256 perTradeMax;
        uint256 dailyLossLimit;
        uint64 validUntil;
        uint64 nonce;
    }

    /// @notice An order, signed by a session key. `module` is the rule the player accepts; `side` and `terms` mean
    ///         what that module says (module 1: 0 Up, 1 Down; terms its timing). `eventId` names the event whose pool
    ///         backs the trade. `stake` is token base units and must be a whole number of `unit`s. `maxFeeBps` is the
    ///         most the player agreed to be charged. The EIP-712 digest of the order is the trade's id, so the vault
    ///         fills it once.
    struct Order {
        address wallet;
        uint32 module;
        bytes32 eventId;
        bytes32 marketId;
        uint8 side;
        uint256 stake;
        uint16 minPriceX100;
        uint16 maxFeeBps;
        bytes terms;
        uint256 nonce;
        uint64 deadline;
    }

    /// @notice A reading as the oracle signs it: the module-facing `Reading` and the event it is a reading of.
    struct SignedReading {
        bytes32 eventId;
        Reading reading;
        bytes signature;
    }

    /// @notice One order in an `openTrades` batch, as the house fills it. `priceX100` and `feeBps` are the
    ///         operator's for this trade; `entry` indexes the batch's readings the order's module opens it on;
    ///         `witness` is extra data for the module, as its terms say (at most `MAX_WITNESS_BYTES`).
    struct Fill {
        Order order;
        bytes signature;
        uint16 priceX100;
        uint16 feeBps;
        uint256[] entry;
        bytes witness;
    }

    /// @notice What the vault keeps of an open trade. Only its hash is stored; settle and void hand it back.
    ///         `eventId` is the pool the trade draws on. `state` is what the trade's module returned when it opened,
    ///         for it to decide the trade later.
    struct TradeRecord {
        address wallet;
        address sessionKey; // the key that signed the order: a module may check a message signed with it
        uint32 module;
        bytes32 eventId;
        bytes32 marketId;
        uint8 side;
        uint64 stakeUnits;
        uint16 priceX100;
        uint16 feeBps;
        uint32 epoch;
        bytes32 state;
    }

    /// @notice One trade in a `settleTrades` batch: `evidence` indexes the batch's readings the trade's module
    ///         decides it on.
    struct SettleItem {
        bytes32 id;
        TradeRecord trade;
        uint256[] evidence;
        bytes witness;
    }

    /// @notice One trade in a `voidTrades` batch. `reason` is any non-zero tag for why (`"match_gone"`, `"pit_after"`);
    ///         every void returns the whole stake, so the reason is only a record.
    struct VoidItem {
        bytes32 id;
        TradeRecord trade;
        bytes32 reason;
    }

    /// @notice One trade named to `releaseStale`.
    struct TradeRef {
        bytes32 id;
        TradeRecord trade;
    }

    /// @notice A rule module as registered: its address, whether it opens new trades, the highest price (x100) a
    ///         trade of it may fill at, and the code hash it was added with. A module is never replaced or removed, and
    ///         its price ceiling never changes. The first three share one slot.
    struct Module {
        address impl;
        bool open;
        uint16 maxPriceX100;
        bytes32 codehash;
    }

    /// @notice A module the admin has proposed, the earliest time it can be added, and its price ceiling.
    struct PendingModule {
        address impl;
        uint64 eta;
        uint16 maxPriceX100;
        bytes32 codehash;
    }

    /// @notice A module registered at deploy, with its price ceiling (x100).
    struct ModuleInit {
        address impl;
        uint16 maxPriceX100;
    }

    /// @notice Why one item of a batch was refused. In `openTrades` the item is rejected (`OrderRejected`) and the
    ///         rest of the batch opens. In `settleTrades` and `voidTrades` a trade that is already final or belongs to
    ///         an exited epoch is skipped (`TradeSkipped`; an exited one also has its lock returned to its pool); any
    ///         other refusal reverts the batch with the item's index. New values are only ever appended: the engine
    ///         maps them by number, and the Solana vault uses the same numbers.
    ///         `ModuleRefused` and `NotDecided` carry the module's own code beside them.
    enum Refusal {
        Expired,
        BadStake,
        Duplicate,
        NoPermission,
        OverPerTradeMax,
        PriceBelowMin,
        PriceOutOfRange,
        FeeTooHigh,
        BalanceShort,
        DailyLossLimit,
        HouseShort, // the order's event pool cannot cover the trade's worst case
        UnknownModule,
        ModuleClosed,
        ModuleCodeChanged,
        BadReadingIndex,
        WrongMarket, // a reading of another market, or of another event
        ModuleRefused,
        ModuleFailed,
        UnknownTrade,
        StaleTrade,
        AlreadyFinal,
        NotDecided,
        BadVoidReason,
        NoTradeSlot, // the Solana vault's own (no free trade slot); never used here, kept so the numbers match
        PoolClosed, // the order's event has no open pool
        WitnessTooLong // the operator's extra data for the module is longer than `MAX_WITNESS_BYTES`
    }

    struct Config {
        address token;
        address admin;
        address operator;
        address oracle;
        address guardian;
        address allocator;
        address feeRecipient;
        /// Smallest amount a trade is counted in (token base units). Stakes are whole units; fee and payout round
        /// to it. Suggested: 1e16, one cent of 18-decimal USDT.
        uint256 unit;
        /// Fixed fee limit in basis points; `setFeeBps` can never exceed it. Suggested: 500 (5%).
        uint16 feeLimitBps;
        /// Fee rounding: false rounds the fee down to the unit (suggested), true rounds it up.
        bool feeRoundsUp;
        /// Seconds the operator must be silent before `exit` opens.
        uint32 silenceSeconds;
        /// Seconds added to block time before dividing into days, to place the daily loss limit's day boundary.
        /// 0 is midnight UTC; 28800 is midnight in Kuala Lumpur (UTC+8).
        uint32 dayOffsetSeconds;
        /// Seconds between the admin proposing a new operator, oracle, guardian or allocator key, or a new module,
        /// and the change being possible. Must be above 0. Recommended: 24 hours.
        uint32 keyChangeDelay;
        /// Gas a module call may use. Suggested: 200,000. At least `MIN_MODULE_GAS`.
        uint32 moduleGasLimit;
        /// Seconds a wallet's own `withdraw` waits after its `requestWithdrawal`, and a wallet's `revoke` waits before
        /// the key stops. Must be above 0, and above the longest an order may wait to be filled (the operator's order
        /// lifetime plus how late it may learn of the wallet's request), so no wallet action can undo an order that
        /// was already accepted. Recommended: 10 minutes.
        uint32 walletDelaySeconds;
    }

    /// @notice The keys the admin can replace, each only after `keyChangeDelay`. New roles are only ever appended.
    enum Role {
        Operator,
        Oracle,
        Guardian,
        Allocator
    }

    // -------------------------------------------------------------------------------------------- constants

    /// @notice A price must pay more than the stake back.
    uint16 public constant MIN_PRICE_X100 = 101;
    /// @notice The least gas a module call may be given.
    uint32 public constant MIN_MODULE_GAS = 50_000;
    /// @notice The most readings one trade may name for its module.
    uint256 public constant MAX_READINGS_PER_TRADE = 16;
    /// @notice The most extra data (`witness`) the operator may hand a module for one trade.
    uint256 public constant MAX_WITNESS_BYTES = 1024;
    /// @notice A whole, in parts per million: what a module's refund and paid shares are counted against.
    uint32 public constant SHARE_ONE = 1_000_000;

    uint16 internal constant BPS = 10_000;
    bytes32 internal constant DONE = bytes32(uint256(1));
    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    uint256 internal constant HALF_ORDER = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    bytes32 public constant PERMISSION_TYPEHASH = keccak256(
        "Permission(address wallet,address sessionKey,uint256 balanceCap,uint256 perTradeMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce)"
    );
    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "Order(address wallet,uint32 module,bytes32 eventId,bytes32 marketId,uint8 side,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline)"
    );
    /// @notice The module-facing reading, as it sits inside what the oracle signs.
    bytes32 public constant READING_TYPEHASH =
        keccak256("Reading(bytes32 marketId,uint64 seq,int64 clock,bytes32 line)");
    /// @notice What the oracle signs: a reading and the event it is a reading of.
    bytes32 public constant EVENT_READING_TYPEHASH = keccak256(
        "EventReading(bytes32 eventId,Reading reading)Reading(bytes32 marketId,uint64 seq,int64 clock,bytes32 line)"
    );
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant NAME_HASH = keccak256("InstantVault");
    bytes32 internal constant VERSION_HASH = keccak256("1");

    // ------------------------------------------------------------------------------------------- immutables

    IERC20 public immutable token;
    uint256 public immutable unit;
    uint16 public immutable feeLimitBps;
    bool public immutable feeRoundsUp;
    uint32 public immutable silenceSeconds;
    uint32 public immutable dayOffsetSeconds;
    uint32 public immutable keyChangeDelay;
    uint32 public immutable moduleGasLimit;
    uint32 public immutable walletDelaySeconds;

    uint256 internal immutable _chainId;
    bytes32 internal immutable _domainSeparator;

    // --------------------------------------------------------------------------------------------- storage

    struct StoredPermission {
        uint96 balanceCap; // wei
        uint32 validUntil; // 0 = none
        uint64 perTradeMaxUnits;
        uint64 dailyLossUnits;
    }

    /// @dev The first five fields share one slot, so an open writes one slot and only reads the second.
    struct Player {
        uint96 balance; // wei, free to stake or withdraw
        uint48 openStakeUnits; // whole stakes (fee included) of open trades
        uint48 openLiabilityUnits; // pool money locked against this player's open trades
        uint32 epoch; // bumped by exit; trades from an older epoch are stale
        uint32 lastOpenAt;
        uint32 day; // the day `dayLossUnits` counts
        int64 dayLossUnits; // net: stakes lost less profit on wins, settled that day
        uint32 withdrawableAt; // 0: no request; else when the wallet's own `withdraw` opens (`requestWithdrawal`)
    }

    /// @notice One event's pool, in units. Its free money backs new trades of the event; its locked money is the worst
    ///         case of the event's open trades; its fees wait to move to the fee balance. A pool that is not open holds
    ///         nothing. One slot, so a batch writes each pool it touches once at the cold price.
    struct Pool {
        uint64 freeUnits;
        uint64 lockedUnits; // includes trades handed back by an exit until they are released
        uint64 feeUnits;
        uint32 openTrades; // the same: stale trades count until released
        bool open;
    }

    struct State {
        uint128 fees;
        uint40 lastOperatorAt;
        uint16 feeBps;
        bool paused;
    }

    /// @notice A key change the admin has proposed: the new key and the earliest time it can take effect.
    struct PendingKey {
        address key;
        uint64 eta;
    }

    address public operator;
    address public oracle;
    address public guardian;
    address public allocator;
    mapping(Role role => PendingKey) public pendingKeys;

    address public admin;
    address public pendingAdmin;
    address public feeRecipient;
    /// @notice Free money that backs no event (wei): the admin funds and withdraws it, the allocator moves it to and
    ///         from pools.
    uint128 public treasury;
    State public state;

    mapping(address wallet => Player) public players;
    mapping(address wallet => mapping(address sessionKey => StoredPermission)) public permissions;
    mapping(address wallet => mapping(address sessionKey => uint64)) public permissionNonce;
    /// @notice Trade id (order digest) => hash of its record while open (or stale), `DONE` once final.
    mapping(bytes32 id => bytes32) public trades;
    mapping(bytes32 eventId => Pool) public pools;
    mapping(uint32 id => Module) public modules;
    mapping(uint32 id => PendingModule) public pendingModules;

    // ---------------------------------------------------------------------------------------------- events

    event Authorised(address indexed wallet, address indexed sessionKey, Permission permission);
    /// @notice The key signs nothing after `until` (its permission's end, brought forward to `walletDelaySeconds` from
    ///         now if it was later). 0 means the key had no permission.
    event Revoked(address indexed wallet, address indexed sessionKey, uint256 until);
    event Deposited(address indexed wallet, uint256 amount, uint256 balance);
    event Withdrawn(address indexed wallet, address indexed by, uint256 amount);
    /// @notice The wallet asked to withdraw itself: its own `withdraw` opens at `at`. `at` 0: it took the request back.
    event WithdrawalRequested(address indexed wallet, uint256 at);
    event Exited(address indexed wallet, uint256 amount, uint256 refundedStake, uint32 newEpoch);
    event TradeOpened(
        bytes32 indexed id, address indexed wallet, bytes32 indexed eventId, address sessionKey, TradeRecord trade
    );
    event TradeSettled(
        bytes32 indexed id,
        address indexed wallet,
        bytes32 indexed eventId,
        uint32 refundPpm,
        uint32 sharePpm,
        bytes32 reason,
        uint256 returned,
        uint256 fee
    );
    /// @notice A trade returned whole: by the operator (`voidTrades`) or because its module proved it could not be
    ///         fairly decided (`settleTrades`).
    event TradeVoided(
        bytes32 indexed id, address indexed wallet, bytes32 indexed eventId, bytes32 reason, uint256 returned
    );
    /// @notice An item of an `openTrades` batch that did not open. Nothing of it was taken; the engine returns the
    ///         stake as `chain_rejected`. `code` is the module's refusal code when `why` is `ModuleRefused`.
    event OrderRejected(
        bytes32 indexed id, address indexed wallet, bytes32 indexed eventId, uint256 index, Refusal why, uint16 code
    );
    /// @notice An item of a `settleTrades`, `voidTrades` or `releaseStale` batch that was already final (a retried
    ///         batch), or of a settle or void batch that its wallet's exit had handed back (`StaleTrade`, whose lock
    ///         then goes back to its pool: `StaleReleased`). Nothing else changed.
    event TradeSkipped(bytes32 indexed id, uint256 index, Refusal why);
    /// @notice A trade its player's exit handed back has had its lock (`released`, wei) returned to its event's pool.
    event StaleReleased(bytes32 indexed id, address indexed wallet, bytes32 indexed eventId, uint256 released);
    /// @notice Money into the treasury.
    event HouseFunded(address indexed from, uint256 amount);
    /// @notice Money out of the treasury.
    event HouseWithdrawn(address indexed to, uint256 amount);
    event PoolOpened(bytes32 indexed eventId, address indexed by, uint256 amount);
    event PoolFunded(bytes32 indexed eventId, address indexed by, uint256 amount);
    /// @notice `amount` of the pool's free money back to the treasury, and its `fees` to the fee balance.
    event PoolSwept(bytes32 indexed eventId, address indexed by, uint256 amount, uint256 fees);
    /// @notice The pool's free money (`amount`) back to the treasury and its `fees` to the fee balance; it is closed.
    event PoolClosed(bytes32 indexed eventId, address indexed by, uint256 amount, uint256 fees);
    event FeeBpsSet(uint16 feeBps);
    event FeeRecipientSet(address indexed feeRecipient);
    event FeesWithdrawn(address indexed to, uint256 amount);
    event AdminProposed(address indexed pendingAdmin);
    event AdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    event Paused(address indexed by);
    event Unpaused(address indexed by);
    event KeyChangeProposed(Role indexed role, address current, address proposed, uint64 eta);
    event KeyChangeCancelled(Role indexed role, address proposed);
    event KeyChanged(Role indexed role, address previous, address current);
    event ModuleProposed(uint32 indexed id, address impl, bytes32 codehash, uint64 eta, uint16 maxPriceX100);
    event ModuleProposalCancelled(uint32 indexed id);
    event ModuleAdded(uint32 indexed id, address impl, bytes32 codehash, uint16 maxPriceX100);
    event ModuleClosed(uint32 indexed id, address indexed by);
    event ModuleReopened(uint32 indexed id);

    // ---------------------------------------------------------------------------------------------- errors

    error NotOperator();
    error NotAdmin();
    error NotGuardian();
    error NotAllocator();
    error NotPendingAdmin();
    error NotAllowed();
    error IsPaused();
    error ZeroAddress();
    error BadConfig();
    error BadSignature();
    error PermissionExpired();
    error StaleNonce();
    error AmountTooLarge();
    error OverBalanceCap();
    error InsufficientBalance();
    error InsufficientHouse();
    error InsufficientPool();
    error FeeAboveLimit();
    error OperatorActive();
    error NothingToExit();
    error BadReading(uint256 index);
    error SettleRefused(uint256 index, Refusal why, uint16 code);
    error VoidRefused(uint256 index, Refusal why);
    error NotStale(uint256 index);
    error TransferFailed();
    error Overflow();
    error RolesMustDiffer();
    error NoPendingKey();
    error KeyChangeNotReady(uint64 eta);
    error BadModule();
    error ModuleExists();
    error UnknownModuleId();
    error NoPendingModule();
    error ModuleNotReady(uint64 eta);
    error ModuleNotOpen();
    error ModuleNotClosed();
    error NotEnoughGas();
    error BadEventId();
    error PoolNotOpen();
    error PoolAlreadyOpen();
    error PoolBusy();
    error NotWholeUnits();
    error WithdrawalNotReady(uint256 at);

    // ------------------------------------------------------------------------------------------- modifiers

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
        state.lastOperatorAt = uint40(block.timestamp);
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    modifier onlyAllocator() {
        if (msg.sender != allocator) revert NotAllocator();
        _;
    }

    modifier whenNotPaused() {
        if (state.paused) revert IsPaused();
        _;
    }

    // ------------------------------------------------------------------------------------------ constructor

    /// @param initialModules Registered at deploy, as ids 1, 2, ..., each with its price ceiling: as public as the vault
    ///        itself, so no delay.
    constructor(Config memory c, ModuleInit[] memory initialModules) {
        if (
            c.token == address(0) || c.admin == address(0) || c.operator == address(0) || c.oracle == address(0)
                || c.guardian == address(0) || c.allocator == address(0) || c.feeRecipient == address(0)
        ) revert ZeroAddress();
        if (c.token.code.length == 0) revert BadConfig();
        if (c.unit == 0 || c.feeLimitBps > BPS || c.silenceSeconds == 0 || c.dayOffsetSeconds >= 1 days) {
            revert BadConfig();
        }
        if (
            c.keyChangeDelay == 0 || c.moduleGasLimit < MIN_MODULE_GAS
                || c.walletDelaySeconds == 0
        ) {
            revert BadConfig();
        }
        if (c.operator == c.oracle || c.allocator == c.operator || c.allocator == c.oracle) revert RolesMustDiffer();

        token = IERC20(c.token);
        admin = c.admin;
        operator = c.operator;
        oracle = c.oracle;
        guardian = c.guardian;
        allocator = c.allocator;
        feeRecipient = c.feeRecipient;
        unit = c.unit;
        feeLimitBps = c.feeLimitBps;
        feeRoundsUp = c.feeRoundsUp;
        silenceSeconds = c.silenceSeconds;
        dayOffsetSeconds = c.dayOffsetSeconds;
        keyChangeDelay = c.keyChangeDelay;
        moduleGasLimit = c.moduleGasLimit;
        walletDelaySeconds = c.walletDelaySeconds;
        for (uint256 i; i < initialModules.length; ++i) {
            ModuleInit memory m = initialModules[i];
            if (m.impl.code.length == 0 || m.maxPriceX100 < MIN_PRICE_X100) revert BadModule();
            uint32 id = uint32(i + 1);
            modules[id] = Module({impl: m.impl, open: true, maxPriceX100: m.maxPriceX100, codehash: m.impl.codehash});
            emit ModuleAdded(id, m.impl, m.impl.codehash, m.maxPriceX100);
        }

        _chainId = block.chainid;
        _domainSeparator = _buildDomainSeparator();
        state.lastOperatorAt = uint40(block.timestamp);
    }

    // ============================================================================================ operator

    /// @notice Records a standing permission signed by `p.wallet` (ERC-1271 for a smart account, ECDSA for a
    ///         plain wallet). A newer nonce for the same session key replaces the older permission.
    function authorise(Permission calldata p, bytes calldata signature) external onlyOperator {
        if (p.wallet == address(0) || p.sessionKey == address(0)) revert ZeroAddress();
        if (p.validUntil < block.timestamp) revert PermissionExpired();
        if (p.nonce <= permissionNonce[p.wallet][p.sessionKey]) revert StaleNonce();
        if (p.balanceCap > type(uint96).max || p.validUntil > type(uint32).max) revert AmountTooLarge();
        uint256 perTrade = p.perTradeMax / unit;
        uint256 daily = p.dailyLossLimit / unit;
        if (perTrade > type(uint64).max || daily > uint256(uint64(type(int64).max))) revert AmountTooLarge();

        bytes32 digest = _hashTypedData(keccak256(abi.encode(PERMISSION_TYPEHASH, p)));
        if (!_isValidWalletSignature(p.wallet, digest, signature)) revert BadSignature();

        permissionNonce[p.wallet][p.sessionKey] = p.nonce;
        permissions[p.wallet][p.sessionKey] = StoredPermission({
            balanceCap: uint96(p.balanceCap),
            validUntil: uint32(p.validUntil),
            perTradeMaxUnits: uint64(perTrade),
            dailyLossUnits: uint64(daily)
        });
        emit Authorised(p.wallet, p.sessionKey, p);
    }

    /// @notice Pulls `amount` of the token from `wallet` into its player's balance. The balance plus the player's
    ///         open stakes may not pass the balance cap of a live permission for `sessionKey`.
    function deposit(address wallet, address sessionKey, uint256 amount) external onlyOperator whenNotPaused {
        StoredPermission memory p = permissions[wallet][sessionKey];
        if (p.validUntil < block.timestamp) revert PermissionExpired();
        Player storage a = players[wallet];
        uint256 held = uint256(a.balance) + uint256(a.openStakeUnits) * unit + amount;
        if (held > p.balanceCap) revert OverBalanceCap();
        a.balance = _u96(uint256(a.balance) + amount);
        emit Deposited(wallet, amount, a.balance);
        _pull(wallet, amount);
    }

    /// @notice Fills a batch of orders, each opening a trade on its event's pool. Every reading is checked against
    ///         the oracle first (a bad one reverts the batch). Each order must be signed by a live session key of its
    ///         wallet; an order that fails any check is rejected on its own (`OrderRejected`) and the rest open, so one
    ///         player changing their own state (a withdrawal, a revoke) cannot stop everyone else's trades, and a
    ///         retried batch does not reopen.
    function openTrades(Fill[] calldata fills, SignedReading[] calldata readings) external onlyOperator whenNotPaused {
        _verifyReadings(readings);
        uint256 day = _today();
        uint16 ceiling = state.feeBps;
        for (uint256 i; i < fills.length; ++i) {
            (bytes32 id, Refusal why, uint16 code, bool ok) = _open(fills[i], readings, day, ceiling);
            if (!ok) {
                Order calldata ord = fills[i].order;
                emit OrderRejected(id, ord.wallet, ord.eventId, i, why, code);
            }
        }
    }

    /// @notice Settles a batch of trades. Each trade's module decides it from the evidence readings the item names;
    ///         the vault moves the money, in the trade's own pool. A trade the module proves cannot be fairly decided
    ///         is returned whole. A trade already final, or of an exited epoch, is skipped (an exited one has its lock
    ///         returned to its pool); anything else that does not decide reverts.
    function settleTrades(SettleItem[] calldata items, SignedReading[] calldata readings) external onlyOperator {
        _verifyReadings(readings);
        uint256 day = _today();
        for (uint256 i; i < items.length; ++i) {
            _settle(i, items[i], readings, day);
        }
    }

    /// @notice Voids a batch of trades: each stake is returned whole, fee included, and its pool's lock released.
    function voidTrades(VoidItem[] calldata items) external onlyOperator {
        for (uint256 i; i < items.length; ++i) {
            VoidItem calldata v = items[i];
            if (v.reason == bytes32(0)) revert VoidRefused(i, Refusal.BadVoidReason);
            TradeRecord calldata c = v.trade;
            (bool live, bool skip, Refusal why) = _checkLive(v.id, c);
            if (skip) {
                if (why == Refusal.StaleTrade) _releaseStale(v.id, c);
                emit TradeSkipped(v.id, i, why);
                continue;
            }
            if (!live) revert VoidRefused(i, why);
            (,, uint256 liab) = _amounts(c.stakeUnits, c.feeBps, c.priceX100);
            _endInPool(c.eventId, liab, liab, 0);
            Player storage a = players[c.wallet];
            a.openStakeUnits = uint48(uint256(a.openStakeUnits) - c.stakeUnits);
            a.openLiabilityUnits = uint48(uint256(a.openLiabilityUnits) - liab);
            uint256 back = uint256(c.stakeUnits) * unit;
            a.balance = _u96(uint256(a.balance) + back);
            trades[v.id] = DONE;
            emit TradeVoided(v.id, c.wallet, c.eventId, v.reason, back);
        }
    }

    // ======================================================================================== operator or user

    /// @notice Sends `amount` of the free balance of `wallet`'s player (open stakes are not in it) to `wallet` and
    ///         nowhere else. `type(uint256).max` sends all of it. Works while paused.
    ///         The operator withdraws at once. The wallet itself withdraws only once a `requestWithdrawal` has waited
    ///         `walletDelaySeconds`, and each request serves one withdrawal; amount 0 takes the request back at any
    ///         time. The wait is what keeps a wallet from emptying its balance between an order being accepted and
    ///         landing, which would cancel the order for free after its first seconds had gone against it.
    function withdraw(address wallet, uint256 amount) external {
        Player storage a = players[wallet];
        if (msg.sender == operator) {
            state.lastOperatorAt = uint40(block.timestamp);
        } else if (msg.sender == wallet) {
            uint32 at = a.withdrawableAt;
            a.withdrawableAt = 0;
            if (amount == 0) {
                emit WithdrawalRequested(wallet, 0);
                return;
            }
            if (at == 0 || block.timestamp < at) revert WithdrawalNotReady(at);
        } else {
            revert NotAllowed();
        }
        if (amount == type(uint256).max) amount = a.balance;
        if (amount > a.balance) revert InsufficientBalance();
        a.balance = uint96(uint256(a.balance) - amount);
        emit Withdrawn(wallet, msg.sender, amount);
        _send(wallet, amount);
    }

    // ================================================================================================= user

    /// @notice Starts the wallet's own wait to withdraw: its `withdraw` opens `walletDelaySeconds` from now. Nothing
    ///         moves and nothing is set aside, so every order already accepted still lands. A new request starts the
    ///         wait again. Only the wallet sets or clears its request. Works while paused.
    function requestWithdrawal() external {
        uint32 at = uint32(block.timestamp + walletDelaySeconds);
        players[msg.sender].withdrawableAt = at;
        emit WithdrawalRequested(msg.sender, at);
    }

    /// @notice The player's way out. Opens once the operator has been silent for `silenceSeconds`, or once the
    ///         caller's newest open trade has waited that long. Every open trade is handed back (its stake returned,
    ///         fee included) and the whole balance goes to the caller. Each handed-back trade keeps its lock in its
    ///         event's pool until it is released (`releaseStale`, or a settle or void that names it), so the exit
    ///         itself costs the same whatever the caller holds open.
    function exit() external {
        Player storage a = players[msg.sender];
        bool operatorSilent = block.timestamp >= uint256(state.lastOperatorAt) + silenceSeconds;
        bool tradeStuck = a.openStakeUnits != 0 && block.timestamp >= uint256(a.lastOpenAt) + silenceSeconds;
        if (!operatorSilent && !tradeStuck) revert OperatorActive();

        uint256 refund = uint256(a.openStakeUnits) * unit;
        uint256 amount = uint256(a.balance) + refund;
        if (amount == 0) revert NothingToExit();

        a.balance = 0;
        a.openStakeUnits = 0;
        a.openLiabilityUnits = 0;
        a.epoch += 1;
        a.withdrawableAt = 0;
        emit Exited(msg.sender, amount, refund, a.epoch);
        _send(msg.sender, amount);
    }

    /// @notice A wallet revokes one of its own session keys: the key's permission ends `walletDelaySeconds` from now
    ///         (or when it was due to end, if sooner), so orders it signed that were already accepted still land.
    ///         Only the operator submits orders, so the key is dead as soon as the operator stops taking its orders,
    ///         which it does when it sees `Revoked`. Trades already open stand.
    function revoke(address sessionKey) external {
        StoredPermission storage p = permissions[msg.sender][sessionKey];
        uint32 until = uint32(block.timestamp + walletDelaySeconds);
        if (p.validUntil > until) p.validUntil = until;
        emit Revoked(msg.sender, sessionKey, p.validUntil);
    }

    // ============================================================================================= anyone

    /// @notice Returns to each trade's own pool the lock of trades their players' exits handed back. Anyone may call
    ///         it, also while paused: it only moves a pool's money from locked to free, exactly as the trade's own
    ///         settle or void would have. An already-final trade is skipped; a live trade, or a record that does not
    ///         match, reverts.
    function releaseStale(TradeRef[] calldata items) external {
        for (uint256 i; i < items.length; ++i) {
            TradeRef calldata t = items[i];
            (, bool skip, Refusal why) = _checkLive(t.id, t.trade);
            if (!skip) revert NotStale(i);
            if (why == Refusal.StaleTrade) _releaseStale(t.id, t.trade);
            else emit TradeSkipped(t.id, i, why);
        }
    }

    /// @notice Pays the whole fee balance to `feeRecipient`. Takes no destination; works while paused.
    function withdrawFees() external {
        uint256 amount = state.fees;
        if (amount == 0) return;
        state.fees = 0;
        address to = feeRecipient;
        emit FeesWithdrawn(to, amount);
        _send(to, amount);
    }

    // ============================================================================================ allocator

    /// @notice Opens the pool of `eventId`, funded with `amount` from the treasury (wei, whole units, may be 0). The
    ///         event's trades can then lose at most what its pool holds. A closed pool may be opened again. Works
    ///         while paused, as does every pool move.
    function openPool(bytes32 eventId, uint256 amount) external onlyAllocator {
        if (eventId == bytes32(0)) revert BadEventId();
        if (pools[eventId].open) revert PoolAlreadyOpen();
        pools[eventId] = Pool({freeUnits: _fromTreasury(amount), lockedUnits: 0, feeUnits: 0, openTrades: 0, open: true});
        emit PoolOpened(eventId, msg.sender, amount);
    }

    /// @notice Tops up an open pool with `amount` from the treasury (wei, whole units).
    function fundPool(bytes32 eventId, uint256 amount) external onlyAllocator {
        Pool storage pool = pools[eventId];
        if (!pool.open) revert PoolNotOpen();
        pool.freeUnits = _u64(uint256(pool.freeUnits) + _fromTreasury(amount));
        emit PoolFunded(eventId, msg.sender, amount);
    }

    /// @notice Moves `amount` of an open pool's free money back to the treasury (wei, whole units;
    ///         `type(uint256).max` moves all of it, 0 none), and all its accrued fees to the fee balance. Locked money
    ///         never moves.
    function sweepPool(bytes32 eventId, uint256 amount) external onlyAllocator {
        Pool memory pool = pools[eventId];
        if (!pool.open) revert PoolNotOpen();
        uint256 units;
        if (amount == type(uint256).max) {
            units = pool.freeUnits;
            amount = units * unit;
        } else {
            if (amount % unit != 0) revert NotWholeUnits();
            units = amount / unit;
            if (units > pool.freeUnits) revert InsufficientPool();
        }
        uint256 fees = uint256(pool.feeUnits) * unit;
        pool.freeUnits -= uint64(units);
        pool.feeUnits = 0;
        pools[eventId] = pool;
        treasury = _u128(uint256(treasury) + amount);
        if (fees != 0) state.fees = _u128(uint256(state.fees) + fees);
        emit PoolSwept(eventId, msg.sender, amount, fees);
    }

    /// @notice Closes an open pool that has no open trade (handed-back ones included) and nothing locked: its free
    ///         money goes back to the treasury and its fees to the fee balance.
    function closePool(bytes32 eventId) external onlyAllocator {
        Pool memory pool = pools[eventId];
        if (!pool.open) revert PoolNotOpen();
        if (pool.openTrades != 0 || pool.lockedUnits != 0) revert PoolBusy();
        uint256 amount = uint256(pool.freeUnits) * unit;
        uint256 fees = uint256(pool.feeUnits) * unit;
        delete pools[eventId];
        treasury = _u128(uint256(treasury) + amount);
        if (fees != 0) state.fees = _u128(uint256(state.fees) + fees);
        emit PoolClosed(eventId, msg.sender, amount, fees);
    }

    // ================================================================================================ admin

    /// @notice Pulls `amount` from the admin into the treasury.
    function fundHouse(uint256 amount) external onlyAdmin {
        treasury = _u128(uint256(treasury) + amount);
        emit HouseFunded(msg.sender, amount);
        _pull(msg.sender, amount);
    }

    /// @notice Withdraws treasury money only: never a pool's, a player's or the fees.
    function withdrawHouse(address to, uint256 amount) external onlyAdmin {
        if (to == address(0)) revert ZeroAddress();
        if (amount > treasury) revert InsufficientHouse();
        treasury = uint128(uint256(treasury) - amount);
        emit HouseWithdrawn(to, amount);
        _send(to, amount);
    }

    /// @notice Sets the fee ceiling for trades opened from now on. Never above the fixed limit.
    function setFeeBps(uint16 bps) external onlyAdmin {
        if (bps > feeLimitBps) revert FeeAboveLimit();
        state.feeBps = bps;
        emit FeeBpsSet(bps);
    }

    function setFeeRecipient(address to) external onlyAdmin {
        if (to == address(0)) revert ZeroAddress();
        feeRecipient = to;
        emit FeeRecipientSet(to);
    }

    /// @notice Proposes a new admin; `address(0)` cancels a proposal. The role moves only on `acceptAdmin`.
    function transferAdmin(address to) external onlyAdmin {
        pendingAdmin = to;
        emit AdminProposed(to);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin || msg.sender == address(0)) revert NotPendingAdmin();
        emit AdminTransferred(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    /// @notice Lifts a pause. Admin only, so a hot guardian key can stop the vault but not restart it.
    function unpause() external onlyAdmin {
        state.paused = false;
        emit Unpaused(msg.sender);
    }

    // ======================================================================================== key rotation

    /// @notice Proposes a new key for one role. It can take effect `keyChangeDelay` seconds from now, so anyone
    ///         watching the vault sees it coming. A new proposal for the same role replaces the old one and
    ///         restarts the delay. The operator, the oracle and the allocator must always be three different keys.
    function proposeKey(Role role, address key) external onlyAdmin {
        if (key == address(0)) revert ZeroAddress();
        _checkRolesDiffer(role, key);
        uint64 eta = uint64(block.timestamp) + keyChangeDelay;
        pendingKeys[role] = PendingKey({key: key, eta: eta});
        emit KeyChangeProposed(role, _keyOf(role), key, eta);
    }

    /// @notice Withdraws a proposed key change before it takes effect.
    function cancelKey(Role role) external onlyAdmin {
        address proposed = pendingKeys[role].key;
        if (proposed == address(0)) revert NoPendingKey();
        delete pendingKeys[role];
        emit KeyChangeCancelled(role, proposed);
    }

    /// @notice Puts a proposed key in place once its delay has passed. Trades already open are unaffected; from
    ///         now on only the new key acts for the role (for the oracle: only its readings are accepted).
    function executeKey(Role role) external onlyAdmin {
        PendingKey memory p = pendingKeys[role];
        if (p.key == address(0)) revert NoPendingKey();
        if (block.timestamp < p.eta) revert KeyChangeNotReady(p.eta);
        _checkRolesDiffer(role, p.key);
        delete pendingKeys[role];
        address previous = _keyOf(role);
        if (role == Role.Operator) operator = p.key;
        else if (role == Role.Oracle) oracle = p.key;
        else if (role == Role.Guardian) guardian = p.key;
        else allocator = p.key;
        emit KeyChanged(role, previous, p.key);
    }

    function _keyOf(Role role) internal view returns (address) {
        if (role == Role.Operator) return operator;
        if (role == Role.Oracle) return oracle;
        if (role == Role.Guardian) return guardian;
        return allocator;
    }

    /// @dev The operator, the oracle and the allocator are always three different keys; the guardian may be any.
    function _checkRolesDiffer(Role role, address key) internal view {
        if (role == Role.Guardian) return;
        if (
            (role != Role.Operator && key == operator) || (role != Role.Oracle && key == oracle)
                || (role != Role.Allocator && key == allocator)
        ) revert RolesMustDiffer();
    }

    // ============================================================================================== modules

    /// @notice Proposes a new rule module under an unused id, with the highest price (x100) its trades may fill at.
    ///         It can be added `keyChangeDelay` seconds from now, with the code and ceiling it has now, so anyone
    ///         watching the vault sees it coming.
    function proposeModule(uint32 id, address impl, uint16 maxPriceX100) external onlyAdmin {
        if (id == 0 || modules[id].impl != address(0)) revert ModuleExists();
        if (impl.code.length == 0 || maxPriceX100 < MIN_PRICE_X100) revert BadModule();
        uint64 eta = uint64(block.timestamp) + keyChangeDelay;
        bytes32 codehash = impl.codehash;
        pendingModules[id] = PendingModule({impl: impl, eta: eta, maxPriceX100: maxPriceX100, codehash: codehash});
        emit ModuleProposed(id, impl, codehash, eta, maxPriceX100);
    }

    function cancelModule(uint32 id) external onlyAdmin {
        if (pendingModules[id].impl == address(0)) revert NoPendingModule();
        delete pendingModules[id];
        emit ModuleProposalCancelled(id);
    }

    /// @notice Adds a proposed module once its delay has passed, if its code is still what was proposed.
    function addModule(uint32 id) external onlyAdmin {
        PendingModule memory p = pendingModules[id];
        if (p.impl == address(0)) revert NoPendingModule();
        if (block.timestamp < p.eta) revert ModuleNotReady(p.eta);
        if (p.impl.codehash != p.codehash) revert BadModule();
        delete pendingModules[id];
        modules[id] = Module({impl: p.impl, open: true, maxPriceX100: p.maxPriceX100, codehash: p.codehash});
        emit ModuleAdded(id, p.impl, p.codehash, p.maxPriceX100);
    }

    /// @notice Stops a module opening new trades. Its open trades still settle, void and exit. Admin or guardian.
    function closeModule(uint32 id) external {
        if (msg.sender != admin && msg.sender != guardian) revert NotAllowed();
        Module storage m = modules[id];
        if (m.impl == address(0)) revert UnknownModuleId();
        if (!m.open) revert ModuleNotOpen();
        m.open = false;
        emit ModuleClosed(id, msg.sender);
    }

    /// @notice Lets a closed module open new trades again, at once, like `unpause`: its code is the code that was
    ///         announced and added (checked again here), so reopening brings in nothing new. A guardian's close,
    ///         mistaken or by a stolen key, is therefore undone by the admin without waiting.
    function reopenModule(uint32 id) external onlyAdmin {
        Module storage m = modules[id];
        if (m.impl == address(0)) revert UnknownModuleId();
        if (m.open) revert ModuleNotClosed();
        if (m.impl.codehash != m.codehash) revert BadModule();
        m.open = true;
        emit ModuleReopened(id);
    }

    // ============================================================================================= guardian

    /// @notice Stops new deposits and new fills. Settling, voids, withdrawals, exits, releases, pool moves and fee
    ///         sweeps keep working.
    function pause() external {
        if (msg.sender != guardian) revert NotGuardian();
        state.paused = true;
        emit Paused(msg.sender);
    }

    // ================================================================================================ rules

    /// @notice `rules::payout` restated: stake times price, rounded down to a whole unit.
    function payout(uint256 stakeUnits, uint16 priceX100) public pure returns (uint256) {
        return stakeUnits * priceX100 / 100;
    }

    /// @notice What a decided trade moves, in whole units, exactly as `settleTrades` moves it. Integers only, each
    ///         step rounded down, so the engine and the operator can restate it to the unit:
    ///
    ///             fee     = feeOf(stake, feeBps)              net = stake − fee
    ///             pay     = net × price / 100                 (the most it can pay; the pool locked pay − net)
    ///             netBack = net × refundPpm / 1,000,000       feeBack = fee × refundPpm / 1,000,000
    ///             won     = (net − netBack) × price / 100 × sharePpm / 1,000,000
    ///             back    = netBack + feeBack + won           to the player
    ///             feeKept = fee − feeBack                     to the pool's fees
    ///             gain    = pay − netBack − won               to the pool's free money (its lock back, the rest)
    ///
    ///         `back + feeKept + gain` is always the stake plus the lock, and `gain` is never negative, since
    ///         `(net − netBack) × price / 100 + netBack ≤ pay` for any price of at least 1.00x.
    function settled(uint256 stakeUnits, uint16 feeBps, uint16 priceX100, uint32 refundPpm, uint32 sharePpm)
        external
        view
        returns (uint256 back, uint256 feeKept, uint256 gain)
    {
        (back, feeKept, gain,) = _settled(stakeUnits, feeBps, priceX100, refundPpm, sharePpm);
    }

    function _settled(uint256 stakeUnits, uint16 feeBps, uint16 priceX100, uint32 refundPpm, uint32 sharePpm)
        internal
        view
        returns (uint256 back, uint256 feeKept, uint256 gain, uint256 liab)
    {
        uint256 fee;
        uint256 pay;
        (fee, pay, liab) = _amounts(stakeUnits, feeBps, priceX100);
        uint256 net = stakeUnits - fee;
        uint256 netBack = net * refundPpm / SHARE_ONE;
        uint256 feeBack = fee * refundPpm / SHARE_ONE;
        uint256 won = payout(net - netBack, priceX100) * sharePpm / SHARE_ONE;
        back = netBack + feeBack + won;
        feeKept = fee - feeBack;
        gain = pay - netBack - won;
    }

    /// @notice `rules::liability` restated: the most the house can lose on a stake.
    function liability(uint256 stakeUnits, uint16 priceX100) public pure returns (uint256) {
        return payout(stakeUnits, priceX100) - stakeUnits;
    }

    /// @notice The fee on a stake, in units, rounded as configured.
    function feeOf(uint256 stakeUnits, uint16 bps) public view returns (uint256) {
        uint256 n = stakeUnits * bps;
        return feeRoundsUp ? (n + BPS - 1) / BPS : n / BPS;
    }

    /// @notice A trade's fee, its winning payout (on the stake less the fee) and the liability its pool locks.
    function _amounts(uint256 stakeUnits, uint16 bps, uint16 priceX100)
        internal
        view
        returns (uint256 fee, uint256 pay, uint256 liab)
    {
        fee = feeOf(stakeUnits, bps);
        uint256 net = stakeUnits - fee;
        pay = payout(net, priceX100);
        liab = pay - net;
    }

    // ============================================================================================== views

    function domainSeparator() public view returns (bytes32) {
        return block.chainid == _chainId ? _domainSeparator : _buildDomainSeparator();
    }

    function hashPermission(Permission calldata p) external view returns (bytes32) {
        return _hashTypedData(keccak256(abi.encode(PERMISSION_TYPEHASH, p)));
    }

    /// @notice The trade's id: the EIP-712 digest of its order.
    function hashOrder(Order calldata ord) external view returns (bytes32) {
        return _orderDigest(ord);
    }

    /// @notice The digest the oracle signs for a reading of `eventId`.
    function hashReading(bytes32 eventId, Reading calldata r) external view returns (bytes32) {
        return _readingDigest(eventId, r);
    }

    function hashTrade(TradeRecord calldata c) external pure returns (bytes32) {
        return keccak256(abi.encode(c));
    }

    function balanceOf(address wallet) external view returns (uint256) {
        return players[wallet].balance;
    }

    function today() external view returns (uint256) {
        return _today();
    }

    // =========================================================================================== internals

    /// @dev Checks one order and fills it, or returns why not without changing anything. The module is asked last,
    ///      once everything the vault itself checks has passed.
    function _open(Fill calldata f, SignedReading[] calldata readings, uint256 day, uint16 ceiling)
        internal
        returns (bytes32 id, Refusal why, uint16 code, bool ok)
    {
        Order calldata ord = f.order;
        id = _orderDigest(ord);
        if (ord.deadline < block.timestamp) return (id, Refusal.Expired, 0, false);
        if (ord.stake == 0 || ord.stake % unit != 0) return (id, Refusal.BadStake, 0, false);
        if (trades[id] != bytes32(0)) return (id, Refusal.Duplicate, 0, false);
        if (f.witness.length > MAX_WITNESS_BYTES) return (id, Refusal.WitnessTooLong, 0, false);

        address key = _recover(id, f.signature);
        StoredPermission memory p = permissions[ord.wallet][key];
        if (key == address(0) || p.validUntil < block.timestamp) return (id, Refusal.NoPermission, 0, false);

        uint256 stakeUnits = ord.stake / unit;
        if (stakeUnits > p.perTradeMaxUnits) return (id, Refusal.OverPerTradeMax, 0, false);
        if (f.priceX100 < ord.minPriceX100) return (id, Refusal.PriceBelowMin, 0, false);
        Module memory m = modules[ord.module];
        // An unknown module's order is refused as unknown, below, not for its price.
        uint16 priceCap = m.impl == address(0) ? type(uint16).max : m.maxPriceX100;
        if (f.priceX100 < MIN_PRICE_X100 || f.priceX100 > priceCap) {
            return (id, Refusal.PriceOutOfRange, 0, false);
        }
        (uint256 fee,, uint256 liabUnits) = _amounts(stakeUnits, f.feeBps, f.priceX100);
        // The fee actually charged, after rounding, must sit within both limits, not just its rate.
        uint256 maxBps = ceiling < ord.maxFeeBps ? ceiling : ord.maxFeeBps;
        if (f.feeBps > maxBps || fee * BPS > stakeUnits * maxBps) return (id, Refusal.FeeTooHigh, 0, false);

        Player storage a = players[ord.wallet];
        if (a.balance < ord.stake) return (id, Refusal.BalanceShort, 0, false);
        // Today's profit does not buy room past the limit: open stakes may outlive midnight, and tomorrow starts at 0.
        int256 lossSoFar = a.day == day && a.dayLossUnits > 0 ? int256(a.dayLossUnits) : int256(0);
        if (lossSoFar + int256(uint256(a.openStakeUnits) + stakeUnits) > int256(uint256(p.dailyLossUnits))) {
            return (id, Refusal.DailyLossLimit, 0, false);
        }
        Pool memory pool = pools[ord.eventId];
        if (!pool.open) return (id, Refusal.PoolClosed, 0, false);
        if (liabUnits > pool.freeUnits) return (id, Refusal.HouseShort, 0, false);

        (bool allowed, Refusal mwhy, uint16 mcode, bytes32 st) = _moduleOpen(m, f, readings);
        if (!allowed) return (id, mwhy, mcode, false);

        ok = true;
        a.balance = uint96(uint256(a.balance) - ord.stake);
        a.openStakeUnits = _u48(uint256(a.openStakeUnits) + stakeUnits);
        a.openLiabilityUnits = _u48(uint256(a.openLiabilityUnits) + liabUnits);
        a.lastOpenAt = uint32(block.timestamp);

        pool.freeUnits -= uint64(liabUnits);
        pool.lockedUnits = _u64(uint256(pool.lockedUnits) + liabUnits);
        pool.openTrades += 1;
        pools[ord.eventId] = pool;

        TradeRecord memory rec = TradeRecord({
            wallet: ord.wallet,
            sessionKey: key,
            module: ord.module,
            eventId: ord.eventId,
            marketId: ord.marketId,
            side: ord.side,
            stakeUnits: uint64(stakeUnits),
            priceX100: f.priceX100,
            feeBps: f.feeBps,
            epoch: a.epoch,
            state: st
        });
        trades[id] = keccak256(abi.encode(rec));
        emit TradeOpened(id, ord.wallet, ord.eventId, key, rec);
    }

    /// @dev Asks the order's module whether the trade may open: the state to keep if it may, else why not.
    function _moduleOpen(Module memory m, Fill calldata f, SignedReading[] calldata readings)
        internal
        view
        returns (bool allowed, Refusal why, uint16 code, bytes32 st)
    {
        Order calldata ord = f.order;
        if (m.impl == address(0)) return (false, Refusal.UnknownModule, 0, 0);
        if (!m.open) return (false, Refusal.ModuleClosed, 0, 0);
        if (m.impl.codehash != m.codehash) return (false, Refusal.ModuleCodeChanged, 0, 0);
        (bool found, Refusal bad, Reading[] memory got) = _gather(f.entry, readings, ord.eventId, ord.marketId);
        if (!found) return (false, bad, 0, 0);
        (bool ok, bytes32 w0, bytes32 w1,,) = _callModule(
            m.impl,
            abi.encodeCall(IRuleModule.open, (ord.marketId, ord.side, ord.terms, f.priceX100, got, f.witness)),
            2
        );
        if (!ok || uint256(w1) > type(uint16).max) return (false, Refusal.ModuleFailed, 0, 0);
        if (uint256(w1) != 0) return (false, Refusal.ModuleRefused, uint16(uint256(w1)), 0);
        return (true, Refusal.Expired, 0, w0);
    }

    function _settle(uint256 i, SettleItem calldata s, SignedReading[] calldata readings, uint256 day) internal {
        TradeRecord calldata c = s.trade;
        (bool live, bool skip, Refusal why) = _checkLive(s.id, c);
        if (skip) {
            if (why == Refusal.StaleTrade) _releaseStale(s.id, c);
            emit TradeSkipped(s.id, i, why);
            return;
        }
        if (!live) revert SettleRefused(i, why, 0);

        (uint32 refund, uint32 share, bytes32 reason) = _moduleDecide(i, s, readings);
        (uint256 back, uint256 feeUnits, uint256 gain, uint256 liab) =
            _settled(c.stakeUnits, c.feeBps, c.priceX100, refund, share);
        _endInPool(c.eventId, liab, gain, feeUnits);

        Player storage a = players[c.wallet];
        a.openStakeUnits = uint48(uint256(a.openStakeUnits) - c.stakeUnits);
        a.openLiabilityUnits = uint48(uint256(a.openLiabilityUnits) - liab);
        if (back != 0) a.balance = _u96(uint256(a.balance) + back * unit);
        int64 loss = int64(c.stakeUnits) - int64(uint64(back));
        if (a.day != day) {
            a.day = uint32(day);
            a.dayLossUnits = loss;
        } else {
            a.dayLossUnits += loss;
        }
        trades[s.id] = DONE;
        emit TradeSettled(s.id, c.wallet, c.eventId, refund, share, reason, back * unit, feeUnits * unit);
    }

    /// @dev A trade of `eventId` has ended: its lock comes off the pool's locked money, `gain` (the lock back, plus a
    ///      lost stake less its fee) goes to its free money, `fee` to its fees, and the trade no longer counts as open.
    ///      Everything in units. The pool is open: it cannot close while it has an open trade.
    function _endInPool(bytes32 eventId, uint256 liab, uint256 gain, uint256 fee) internal {
        Pool memory pool = pools[eventId];
        pool.lockedUnits -= uint64(liab);
        pool.freeUnits = _u64(uint256(pool.freeUnits) + gain);
        if (fee != 0) pool.feeUnits = _u64(uint256(pool.feeUnits) + fee);
        pool.openTrades -= 1;
        pools[eventId] = pool;
    }

    /// @dev Returns a handed-back trade's lock to its event's pool and makes it final. Its stake went back at the exit.
    function _releaseStale(bytes32 id, TradeRecord calldata c) internal {
        (,, uint256 liab) = _amounts(c.stakeUnits, c.feeBps, c.priceX100);
        _endInPool(c.eventId, liab, liab, 0);
        trades[id] = DONE;
        emit StaleReleased(id, c.wallet, c.eventId, liab * unit);
    }

    /// @dev Asks the trade's module how it came out, or reverts the batch: evidence that does not decide the trade
    ///      is a bad proof. A closed module still decides the trades opened under it. Answers the part of the stake
    ///      refunded and the share of the rest's maximum paid, both checked to be within a whole, and the reason,
    ///      which a refund must have.
    function _moduleDecide(uint256 i, SettleItem calldata s, SignedReading[] calldata readings)
        internal
        view
        returns (uint32 refund, uint32 share, bytes32 reason)
    {
        TradeRecord calldata c = s.trade;
        Module memory m = modules[c.module];
        if (m.impl == address(0)) revert SettleRefused(i, Refusal.UnknownModule, 0);
        if (m.impl.codehash != m.codehash) revert SettleRefused(i, Refusal.ModuleCodeChanged, 0);
        if (s.witness.length > MAX_WITNESS_BYTES) revert SettleRefused(i, Refusal.WitnessTooLong, 0);
        (bool found, Refusal bad, Reading[] memory got) = _gather(s.evidence, readings, c.eventId, c.marketId);
        if (!found) revert SettleRefused(i, bad, 0);
        (bool ok, bytes32 w0, bytes32 w1, bytes32 w2, bytes32 w3) = _callModule(
            m.impl,
            abi.encodeCall(
                IRuleModule.decide, (s.id, c.sessionKey, c.marketId, c.side, c.state, c.priceX100, got, s.witness)
            ),
            4
        );
        if (!ok || uint256(w0) > SHARE_ONE || uint256(w1) > SHARE_ONE || uint256(w3) > type(uint16).max) {
            revert SettleRefused(i, Refusal.ModuleFailed, 0);
        }
        if (uint256(w3) != 0) revert SettleRefused(i, Refusal.NotDecided, uint16(uint256(w3)));
        if (uint256(w0) != 0 && w2 == bytes32(0)) revert SettleRefused(i, Refusal.ModuleFailed, 0);
        return (uint32(uint256(w0)), uint32(uint256(w1)), w2);
    }

    /// @dev The readings a trade names, each checked to be in the batch and a reading of the trade's event and
    ///      market.
    function _gather(uint256[] calldata idx, SignedReading[] calldata readings, bytes32 eventId, bytes32 marketId)
        internal
        pure
        returns (bool found, Refusal bad, Reading[] memory got)
    {
        if (idx.length > MAX_READINGS_PER_TRADE) return (false, Refusal.BadReadingIndex, got);
        got = new Reading[](idx.length);
        for (uint256 k; k < idx.length; ++k) {
            if (idx[k] >= readings.length) return (false, Refusal.BadReadingIndex, got);
            SignedReading calldata r = readings[idx[k]];
            if (r.eventId != eventId || r.reading.marketId != marketId) return (false, Refusal.WrongMarket, got);
            got[k] = r.reading;
        }
        return (true, Refusal.Expired, got);
    }

    /// @dev Calls a module read-only with `moduleGasLimit`, reading back at most four words. Refuses to run with
    ///      less gas than the limit can be forwarded with, so a call is never failed by starving it.
    function _callModule(address impl, bytes memory data, uint256 words)
        internal
        view
        returns (bool ok, bytes32 w0, bytes32 w1, bytes32 w2, bytes32 w3)
    {
        uint256 g = moduleGasLimit;
        if (gasleft() < g + g / 63 + 10_000) revert NotEnoughGas();
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := staticcall(g, impl, add(data, 32), mload(data), out, 128)
            if lt(returndatasize(), mul(words, 32)) { ok := 0 }
            w0 := mload(out)
            w1 := mload(add(out, 32))
            w2 := mload(add(out, 64))
            w3 := mload(add(out, 96))
        }
    }

    function _orderDigest(Order calldata ord) internal view returns (bytes32) {
        return _hashTypedData(
            keccak256(
                abi.encode(
                    ORDER_TYPEHASH,
                    ord.wallet,
                    ord.module,
                    ord.eventId,
                    ord.marketId,
                    ord.side,
                    ord.stake,
                    ord.minPriceX100,
                    ord.maxFeeBps,
                    keccak256(ord.terms),
                    ord.nonce,
                    ord.deadline
                )
            )
        );
    }

    function _readingDigest(bytes32 eventId, Reading calldata r) internal view returns (bytes32) {
        return _hashTypedData(
            keccak256(abi.encode(EVENT_READING_TYPEHASH, eventId, keccak256(abi.encode(READING_TYPEHASH, r))))
        );
    }

    /// @dev Whether `c` is the open trade `id` of its player's current epoch (`live`); whether it is already
    ///      final or from an exited epoch, so a settle or void should pass over it (`skip`); else why it is
    ///      refused. A record that does not match what was opened is never skipped: it reverts.
    function _checkLive(bytes32 id, TradeRecord calldata c) internal view returns (bool live, bool skip, Refusal why) {
        bytes32 stored = trades[id];
        if (stored == DONE) return (false, true, Refusal.AlreadyFinal);
        if (stored != keccak256(abi.encode(c))) return (false, false, Refusal.UnknownTrade);
        if (players[c.wallet].epoch != c.epoch) return (false, true, Refusal.StaleTrade);
        return (true, false, Refusal.UnknownTrade);
    }

    function _verifyReadings(SignedReading[] calldata readings) internal view {
        address o = oracle;
        for (uint256 i; i < readings.length; ++i) {
            bytes32 digest = _readingDigest(readings[i].eventId, readings[i].reading);
            address signer = _recover(digest, readings[i].signature);
            if (signer != o || signer == address(0)) revert BadReading(i);
        }
    }

    /// @dev Takes `amount` (wei, whole units) out of the treasury for a pool, in units.
    function _fromTreasury(uint256 amount) internal returns (uint64) {
        if (amount % unit != 0) revert NotWholeUnits();
        if (amount > treasury) revert InsufficientHouse();
        treasury = uint128(uint256(treasury) - amount);
        return _u64(amount / unit);
    }

    function _today() internal view returns (uint256) {
        return (block.timestamp + dayOffsetSeconds) / 1 days;
    }

    function _hashTypedData(bytes32 structHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
    }

    function _buildDomainSeparator() internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    /// @dev ERC-1271 for a wallet with code (Kernel 0.3.1); if that does not answer yes, a plain ECDSA
    ///      signature by the wallet itself (an ordinary wallet, or a delegated EOA).
    function _isValidWalletSignature(address wallet, bytes32 digest, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        if (wallet.code.length != 0) {
            bytes memory data = abi.encodeCall(IERC1271.isValidSignature, (digest, signature));
            bool ok;
            bytes32 answer;
            // Read at most 32 bytes back, so a wallet cannot make the caller pay to copy a huge answer.
            assembly ("memory-safe") {
                ok := staticcall(gas(), wallet, add(data, 32), mload(data), 0, 32)
                if lt(returndatasize(), 32) { ok := 0 }
                answer := mload(0)
            }
            if (ok && answer == bytes32(ERC1271_MAGIC)) return true;
        }
        address signer = _recover(digest, signature);
        return signer != address(0) && signer == wallet;
    }

    /// @dev 65-byte (r, s, v) ECDSA; returns address(0) for anything malformed or malleable.
    function _recover(bytes32 digest, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_ORDER || (v != 27 && v != 28)) return address(0);
        return ecrecover(digest, v, r, s);
    }

    function _u128(uint256 x) internal pure returns (uint128) {
        if (x > type(uint128).max) revert Overflow();
        return uint128(x);
    }

    function _u96(uint256 x) internal pure returns (uint96) {
        if (x > type(uint96).max) revert Overflow();
        return uint96(x);
    }

    function _u64(uint256 x) internal pure returns (uint64) {
        if (x > type(uint64).max) revert Overflow();
        return uint64(x);
    }

    function _u48(uint256 x) internal pure returns (uint48) {
        if (x > type(uint48).max) revert Overflow();
        return uint48(x);
    }

    function _pull(address from, uint256 amount) internal {
        (bool ok, bytes memory ret) =
            address(token).call(abi.encodeCall(IERC20.transferFrom, (from, address(this), amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _send(address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = address(token).call(abi.encodeCall(IERC20.transfer, (to, amount)));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }
}
