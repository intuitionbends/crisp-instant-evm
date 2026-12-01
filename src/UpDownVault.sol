// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Reading, Outcome, IRuleModule} from "./RuleModule.sol";

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @title UpDownVault
/// @notice Custody and settlement for Crisp's Up/Down games on BSC. It holds three separate balances in one token
///         (BSC USDT): each user's float, the house pool (free and locked), and accrued fees. The operator posts
///         opens and settles in batches; every payout follows from readings signed by the oracle and call intents
///         signed by the user's device keys. The vault knows no game: a rule module named in each intent says
///         whether a call may open and how it came out, and the vault does all the arithmetic. Modules are added
///         behind the key-change delay and are never replaced. There is no upgrade path.
/// @dev    Amounts in signed messages and in storage are token base units (wei), except where a name ends in
///         `Units`: a call's stake, fee, payout and liability are counted in whole `unit`s (one cent of 18-decimal
///         USDT by default), which is where the engine's "rounded down to a whole coin" lands on-chain.
contract UpDownVault {
    // ------------------------------------------------------------------------------------------------------ types

    /// @notice A standing permission, signed by the account: lets `deviceKey` sign call intents for `account`.
    /// @dev    `floatCap`, `perCallMax` and `dailyLossLimit` are token base units.
    struct Permission {
        address account;
        address deviceKey;
        uint256 floatCap;
        uint256 perCallMax;
        uint256 dailyLossLimit;
        uint64 validUntil;
        uint64 nonce;
    }

    /// @notice A call intent, signed by a device key. `module` is the rule the player accepts; `pick` and `terms`
    ///         mean what that module says (module 1: 0 Up, 1 Down; terms its timing). `stake` is token base units
    ///         and must be a whole number of `unit`s. `maxFeeBps` is the most the player agreed to be charged. The
    ///         EIP-712 digest of the intent is the call's id, so the vault takes it once.
    struct CallIntent {
        address account;
        uint32 module;
        bytes32 matchId;
        uint8 pick;
        uint256 stake;
        uint16 minPriceX100;
        uint16 maxFeeBps;
        bytes terms;
        uint256 nonce;
        uint64 deadline;
    }

    struct SignedReading {
        Reading reading;
        bytes signature;
    }

    /// @notice One call in an `openCalls` batch. `priceX100` and `feeBps` are the operator's for this call;
    ///         `entry` indexes the batch's readings the call's module opens it on.
    struct OpenItem {
        CallIntent intent;
        bytes signature;
        uint16 priceX100;
        uint16 feeBps;
        uint256[] entry;
    }

    /// @notice What the vault keeps of an open call. Only its hash is stored; settle and void hand it back.
    ///         `state` is what the call's module returned when it opened, for it to decide the call later.
    struct CallRecord {
        address account;
        uint32 module;
        bytes32 matchId;
        uint8 pick;
        uint64 stakeUnits;
        uint16 priceX100;
        uint16 feeBps;
        uint32 epoch;
        bytes32 state;
    }

    /// @notice One call in a `settleCalls` batch: `evidence` indexes the batch's readings the call's module
    ///         decides it on.
    struct SettleItem {
        bytes32 id;
        CallRecord call;
        uint256[] evidence;
    }

    /// @notice One call in a `voidCalls` batch. `label` is any non-zero tag for why (`"match_gone"`, `"pit_after"`);
    ///         every void returns the whole stake, so the label is only a record.
    struct VoidItem {
        bytes32 id;
        CallRecord call;
        bytes32 label;
    }

    /// @notice A rule module as registered: its address, the code hash it was added with, and whether it takes new
    ///         calls. A module is never replaced or removed.
    struct Module {
        address impl;
        bytes32 codehash;
        bool open;
    }

    /// @notice A module the admin has proposed, and the earliest time it can be added.
    struct PendingModule {
        address impl;
        bytes32 codehash;
        uint64 eta;
    }

    /// @notice Why one item of a batch was refused. In `openCalls` the item is rejected (`CallRejected`) and the
    ///         rest of the batch opens. In `settleCalls` and `voidCalls` a call that is already final or belongs to
    ///         an exited epoch is skipped (`CallSkipped`); any other refusal reverts the batch with the item's index.
    ///         New values are only ever appended.
    ///         `ModuleRefused` and `NotDecided` carry the module's own code beside them.
    enum Refusal {
        Expired,
        BadStake,
        Duplicate,
        NoPermission,
        OverPerCallMax,
        PriceBelowMin,
        PriceOutOfRange,
        FeeTooHigh,
        FloatShort,
        DailyLossLimit,
        HouseShort,
        UnknownModule,
        ModuleClosed,
        ModuleCodeChanged,
        BadReadingIndex,
        WrongMatch,
        ModuleRefused,
        ModuleFailed,
        UnknownCall,
        StaleCall,
        AlreadyFinal,
        NotDecided,
        BadVoidLabel
    }

    struct Config {
        address token;
        address admin;
        address operator;
        address oracle;
        address guardian;
        address feeRecipient;
        /// Smallest amount a call is counted in (token base units). Stakes are whole units; fee and payout round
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
        /// Highest price a call may carry, x100 (1000 = 10.00x).
        uint16 maxPriceX100;
        /// Seconds between the admin proposing a new operator, oracle or guardian key, or a new module, and the
        /// change being possible. Must be above 0. Recommended: 24 hours.
        uint32 keyChangeDelay;
        /// Gas a module call may use. Suggested: 200,000. At least `MIN_MODULE_GAS`.
        uint32 moduleGasLimit;
    }

    /// @notice The keys the admin can replace, each only after `keyChangeDelay`.
    enum Role {
        Operator,
        Oracle,
        Guardian
    }

    // -------------------------------------------------------------------------------------------- constants

    /// @notice A price must pay more than the stake back.
    uint16 public constant MIN_PRICE_X100 = 101;
    /// @notice The least gas a module call may be given.
    uint32 public constant MIN_MODULE_GAS = 50_000;
    /// @notice The most readings one call may name for its module.
    uint256 public constant MAX_READINGS_PER_CALL = 16;

    uint16 internal constant BPS = 10_000;
    bytes32 internal constant DONE = bytes32(uint256(1));
    bytes4 internal constant ERC1271_MAGIC = 0x1626ba7e;
    uint256 internal constant HALF_ORDER = 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    bytes32 public constant PERMISSION_TYPEHASH = keccak256(
        "Permission(address account,address deviceKey,uint256 floatCap,uint256 perCallMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce)"
    );
    bytes32 public constant CALL_INTENT_TYPEHASH = keccak256(
        "CallIntent(address account,uint32 module,bytes32 matchId,uint8 pick,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline)"
    );
    bytes32 public constant READING_TYPEHASH = keccak256("Reading(bytes32 matchId,uint64 seq,int64 clock,bytes32 data)");
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant NAME_HASH = keccak256("UpDownVault");
    bytes32 internal constant VERSION_HASH = keccak256("2");

    // ------------------------------------------------------------------------------------------- immutables

    IERC20 public immutable token;
    uint256 public immutable unit;
    uint16 public immutable feeLimitBps;
    bool public immutable feeRoundsUp;
    uint32 public immutable silenceSeconds;
    uint32 public immutable dayOffsetSeconds;
    uint16 public immutable maxPriceX100;
    uint32 public immutable keyChangeDelay;
    uint32 public immutable moduleGasLimit;

    uint256 internal immutable _chainId;
    bytes32 internal immutable _domainSeparator;

    // --------------------------------------------------------------------------------------------- storage

    struct StoredPermission {
        uint96 floatCap; // wei
        uint32 validUntil; // 0 = none
        uint64 perCallMaxUnits;
        uint64 dailyLossUnits;
    }

    /// @dev The first five fields share one slot, so an open writes one slot and only reads the second.
    struct Account {
        uint96 float; // wei, free to stake or recall
        uint48 openStakeUnits; // whole stakes (fee included) of open calls
        uint48 openLiabilityUnits; // house money locked against this account's open calls
        uint32 epoch; // bumped by exit; calls from an older epoch are gone
        uint32 lastOpenAt;
        uint32 day; // the day `dayLossUnits` counts
        int64 dayLossUnits; // net: stakes lost less profit on wins, settled that day
    }

    struct House {
        uint128 free;
        uint128 locked;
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
    mapping(Role role => PendingKey) public pendingKeys;

    address public admin;
    address public pendingAdmin;
    address public feeRecipient;
    House public house;
    State public state;

    mapping(address account => Account) public accounts;
    mapping(address account => mapping(address deviceKey => StoredPermission)) public permissions;
    mapping(address account => mapping(address deviceKey => uint64)) public permissionNonce;
    /// @notice Call id (intent digest) => hash of its record while open, `DONE` once settled or voided.
    mapping(bytes32 id => bytes32) public calls;
    mapping(uint32 id => Module) public modules;
    mapping(uint32 id => PendingModule) public pendingModules;

    // ---------------------------------------------------------------------------------------------- events

    event Authorised(address indexed account, address indexed deviceKey, Permission permission);
    event Revoked(address indexed account, address indexed deviceKey);
    event Filled(address indexed account, uint256 amount, uint256 float);
    event Recalled(address indexed account, address indexed by, uint256 amount);
    event Exited(address indexed account, uint256 amount, uint256 refundedStake, uint32 newEpoch);
    event CallOpened(bytes32 indexed id, address indexed account, address deviceKey, CallRecord call);
    event CallSettled(bytes32 indexed id, address indexed account, Outcome outcome, uint256 returned, uint256 fee);
    /// @notice A call returned whole: by the operator (`voidCalls`) or because its module proved it could not be
    ///         fairly decided (`settleCalls`).
    event CallVoided(bytes32 indexed id, address indexed account, bytes32 label, uint256 returned);
    /// @notice An item of an `openCalls` batch that did not open. Nothing of it was taken; the engine returns the
    ///         stake as `chain_rejected`. `code` is the module's refusal code when `why` is `ModuleRefused`.
    event CallRejected(bytes32 indexed id, address indexed account, uint256 index, Refusal why, uint16 code);
    /// @notice An item of a `settleCalls` or `voidCalls` batch that was already final (a retried batch) or belonged
    ///         to an epoch its account has exited. Nothing changed.
    event CallSkipped(bytes32 indexed id, uint256 index, Refusal why);
    event HouseFunded(address indexed from, uint256 amount);
    event HouseWithdrawn(address indexed to, uint256 amount);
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
    event ModuleProposed(uint32 indexed id, address impl, bytes32 codehash, uint64 eta);
    event ModuleProposalCancelled(uint32 indexed id);
    event ModuleAdded(uint32 indexed id, address impl, bytes32 codehash);
    event ModuleClosed(uint32 indexed id, address indexed by);
    event ModuleReopened(uint32 indexed id);

    // ---------------------------------------------------------------------------------------------- errors

    error NotOperator();
    error NotAdmin();
    error NotGuardian();
    error NotPendingAdmin();
    error NotAllowed();
    error IsPaused();
    error ZeroAddress();
    error BadConfig();
    error BadSignature();
    error PermissionExpired();
    error StaleNonce();
    error AmountTooLarge();
    error OverFloatCap();
    error InsufficientFloat();
    error InsufficientHouse();
    error FeeAboveLimit();
    error OperatorActive();
    error NothingToExit();
    error BadReading(uint256 index);
    error SettleRefused(uint256 index, Refusal why, uint16 code);
    error VoidRefused(uint256 index, Refusal why);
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

    modifier whenNotPaused() {
        if (state.paused) revert IsPaused();
        _;
    }

    // ------------------------------------------------------------------------------------------ constructor

    /// @param initialModules Registered at deploy, as ids 1, 2, ...: as public as the vault itself, so no delay.
    constructor(Config memory c, address[] memory initialModules) {
        if (
            c.token == address(0) || c.admin == address(0) || c.operator == address(0) || c.oracle == address(0)
                || c.guardian == address(0) || c.feeRecipient == address(0)
        ) revert ZeroAddress();
        if (c.token.code.length == 0) revert BadConfig();
        if (c.unit == 0 || c.feeLimitBps > BPS || c.silenceSeconds == 0 || c.dayOffsetSeconds >= 1 days) {
            revert BadConfig();
        }
        if (c.maxPriceX100 < MIN_PRICE_X100 || c.keyChangeDelay == 0 || c.moduleGasLimit < MIN_MODULE_GAS) {
            revert BadConfig();
        }
        if (c.operator == c.oracle) revert RolesMustDiffer();

        token = IERC20(c.token);
        admin = c.admin;
        operator = c.operator;
        oracle = c.oracle;
        guardian = c.guardian;
        feeRecipient = c.feeRecipient;
        unit = c.unit;
        feeLimitBps = c.feeLimitBps;
        feeRoundsUp = c.feeRoundsUp;
        silenceSeconds = c.silenceSeconds;
        dayOffsetSeconds = c.dayOffsetSeconds;
        maxPriceX100 = c.maxPriceX100;
        keyChangeDelay = c.keyChangeDelay;
        moduleGasLimit = c.moduleGasLimit;
        for (uint256 i; i < initialModules.length; ++i) {
            address impl = initialModules[i];
            if (impl.code.length == 0) revert BadModule();
            uint32 id = uint32(i + 1);
            modules[id] = Module({impl: impl, codehash: impl.codehash, open: true});
            emit ModuleAdded(id, impl, impl.codehash);
        }

        _chainId = block.chainid;
        _domainSeparator = _buildDomainSeparator();
        state.lastOperatorAt = uint40(block.timestamp);
    }

    // ============================================================================================ operator

    /// @notice Records a standing permission signed by `p.account` (ERC-1271 for a smart account, ECDSA for a
    ///         plain wallet). A newer nonce for the same device key replaces the older permission.
    function authorise(Permission calldata p, bytes calldata signature) external onlyOperator {
        if (p.account == address(0) || p.deviceKey == address(0)) revert ZeroAddress();
        if (p.validUntil < block.timestamp) revert PermissionExpired();
        if (p.nonce <= permissionNonce[p.account][p.deviceKey]) revert StaleNonce();
        if (p.floatCap > type(uint96).max || p.validUntil > type(uint32).max) revert AmountTooLarge();
        uint256 perCall = p.perCallMax / unit;
        uint256 daily = p.dailyLossLimit / unit;
        if (perCall > type(uint64).max || daily > uint256(uint64(type(int64).max))) revert AmountTooLarge();

        bytes32 digest = _hashTypedData(keccak256(abi.encode(PERMISSION_TYPEHASH, p)));
        if (!_isValidAccountSignature(p.account, digest, signature)) revert BadSignature();

        permissionNonce[p.account][p.deviceKey] = p.nonce;
        permissions[p.account][p.deviceKey] = StoredPermission({
            floatCap: uint96(p.floatCap),
            validUntil: uint32(p.validUntil),
            perCallMaxUnits: uint64(perCall),
            dailyLossUnits: uint64(daily)
        });
        emit Authorised(p.account, p.deviceKey, p);
    }

    /// @notice Pulls `amount` of the token from `account`'s wallet into its float. The float plus the account's
    ///         open stakes may not pass the float cap of a live permission for `deviceKey`.
    function fill(address account, address deviceKey, uint256 amount) external onlyOperator whenNotPaused {
        StoredPermission memory p = permissions[account][deviceKey];
        if (p.validUntil < block.timestamp) revert PermissionExpired();
        Account storage a = accounts[account];
        uint256 held = uint256(a.float) + uint256(a.openStakeUnits) * unit + amount;
        if (held > p.floatCap) revert OverFloatCap();
        a.float = _u96(uint256(a.float) + amount);
        emit Filled(account, amount, a.float);
        _pull(account, amount);
    }

    /// @notice Opens a batch of calls. Every reading is checked against the oracle first (a bad one reverts the
    ///         batch). Each call's intent must be signed by a live device key of its account; a call that fails any
    ///         check is rejected on its own (`CallRejected`) and the rest open, so one player changing their own
    ///         state (a recall, a revoke) cannot stop everyone else's calls, and a retried batch does not reopen.
    function openCalls(OpenItem[] calldata items, SignedReading[] calldata readings)
        external
        onlyOperator
        whenNotPaused
    {
        _verifyReadings(readings);
        uint256 day = _today();
        uint16 ceiling = state.feeBps;
        House memory h = house;
        uint256 freeUnits = h.free / unit;
        uint256 lockUnits;
        for (uint256 i; i < items.length; ++i) {
            (bytes32 id, Refusal why, uint16 code, bool ok, uint256 liab) =
                _open(items[i], readings, day, ceiling, freeUnits - lockUnits);
            if (ok) {
                lockUnits += liab;
            } else {
                emit CallRejected(id, items[i].intent.account, i, why, code);
            }
        }
        if (lockUnits != 0) {
            uint256 lockWei = lockUnits * unit;
            house = House({free: uint128(h.free - lockWei), locked: _u128(h.locked + lockWei)});
        }
    }

    /// @notice Settles a batch of calls. Each call's module decides it from the evidence readings the item names;
    ///         the vault moves the money. A call the module proves cannot be fairly decided is returned whole. A
    ///         call already final, or of an exited epoch, is skipped; anything else that does not decide reverts.
    function settleCalls(SettleItem[] calldata items, SignedReading[] calldata readings) external onlyOperator {
        _verifyReadings(readings);
        uint256 day = _today();
        uint256 releaseUnits; // locked liability released
        uint256 houseGainUnits; // to the free pool
        uint256 feeUnits;
        for (uint256 i; i < items.length; ++i) {
            (bool done, uint256 rel, uint256 gain, uint256 fee) = _settle(i, items[i], readings, day);
            if (!done) continue;
            releaseUnits += rel;
            houseGainUnits += gain;
            feeUnits += fee;
        }
        House memory h = house;
        house = House({free: _u128(h.free + houseGainUnits * unit), locked: uint128(h.locked - releaseUnits * unit)});
        state.fees = _u128(state.fees + feeUnits * unit);
    }

    /// @notice Voids a batch of calls: each stake is returned whole, fee included, and the house's lock released.
    function voidCalls(VoidItem[] calldata items) external onlyOperator {
        uint256 releaseUnits;
        for (uint256 i; i < items.length; ++i) {
            VoidItem calldata v = items[i];
            if (v.label == bytes32(0)) revert VoidRefused(i, Refusal.BadVoidLabel);
            (bool live, bool skip, Refusal why) = _checkLive(v.id, v.call);
            if (skip) {
                emit CallSkipped(v.id, i, why);
                continue;
            }
            if (!live) revert VoidRefused(i, why);
            (,, uint256 liab) = _amounts(v.call.stakeUnits, v.call.feeBps, v.call.priceX100);
            Account storage a = accounts[v.call.account];
            a.openStakeUnits = uint48(uint256(a.openStakeUnits) - v.call.stakeUnits);
            a.openLiabilityUnits = uint48(uint256(a.openLiabilityUnits) - liab);
            uint256 back = uint256(v.call.stakeUnits) * unit;
            a.float = _u96(uint256(a.float) + back);
            calls[v.id] = DONE;
            releaseUnits += liab;
            emit CallVoided(v.id, v.call.account, v.label, back);
        }
        House memory h = house;
        uint256 rel = releaseUnits * unit;
        house = House({free: _u128(h.free + rel), locked: uint128(h.locked - rel)});
    }

    // ======================================================================================== operator or user

    /// @notice Sends `amount` of `account`'s free float (its float less open stakes) to `account` and nowhere
    ///         else. `type(uint256).max` sends all of it. Works while paused.
    function recall(address account, uint256 amount) external {
        if (msg.sender == operator) {
            state.lastOperatorAt = uint40(block.timestamp);
        } else if (msg.sender != account) {
            revert NotAllowed();
        }
        Account storage a = accounts[account];
        if (amount == type(uint256).max) amount = a.float;
        if (amount > a.float) revert InsufficientFloat();
        a.float = uint96(uint256(a.float) - amount);
        emit Recalled(account, msg.sender, amount);
        _send(account, amount);
    }

    // ================================================================================================= user

    /// @notice The user's way out. Opens once the operator has been silent for `silenceSeconds`, or once the
    ///         caller's newest open call has waited that long. Every open call is cancelled (stake returned,
    ///         fee included; the house's lock released) and the whole float goes to the caller.
    function exit() external {
        Account storage a = accounts[msg.sender];
        bool operatorSilent = block.timestamp >= uint256(state.lastOperatorAt) + silenceSeconds;
        bool callStuck = a.openStakeUnits != 0 && block.timestamp >= uint256(a.lastOpenAt) + silenceSeconds;
        if (!operatorSilent && !callStuck) revert OperatorActive();

        uint256 refund = uint256(a.openStakeUnits) * unit;
        uint256 release = uint256(a.openLiabilityUnits) * unit;
        uint256 amount = uint256(a.float) + refund;
        if (amount == 0) revert NothingToExit();

        a.float = 0;
        a.openStakeUnits = 0;
        a.openLiabilityUnits = 0;
        a.epoch += 1;
        if (release != 0) {
            House memory h = house;
            house = House({free: _u128(h.free + release), locked: uint128(h.locked - release)});
        }
        emit Exited(msg.sender, amount, refund, a.epoch);
        _send(msg.sender, amount);
    }

    /// @notice An account withdraws one of its own device keys. Calls already opened stand.
    function revoke(address deviceKey) external {
        delete permissions[msg.sender][deviceKey];
        emit Revoked(msg.sender, deviceKey);
    }

    // ================================================================================================ admin

    function fundHouse(uint256 amount) external onlyAdmin {
        house.free = _u128(uint256(house.free) + amount);
        emit HouseFunded(msg.sender, amount);
        _pull(msg.sender, amount);
    }

    /// @notice Withdraws unlocked house money only.
    function withdrawHouse(address to, uint256 amount) external onlyAdmin {
        if (to == address(0)) revert ZeroAddress();
        if (amount > house.free) revert InsufficientHouse();
        house.free = uint128(uint256(house.free) - amount);
        emit HouseWithdrawn(to, amount);
        _send(to, amount);
    }

    /// @notice Sets the fee ceiling for calls opened from now on. Never above the fixed limit.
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

    // ============================================================================================= anyone

    /// @notice Pays the whole fee balance to `feeRecipient`. Takes no destination; works while paused.
    function withdrawFees() external {
        uint256 amount = state.fees;
        if (amount == 0) return;
        state.fees = 0;
        address to = feeRecipient;
        emit FeesWithdrawn(to, amount);
        _send(to, amount);
    }

    // ======================================================================================== key rotation

    /// @notice Proposes a new key for one role. It can take effect `keyChangeDelay` seconds from now, so anyone
    ///         watching the vault sees it coming. A new proposal for the same role replaces the old one and
    ///         restarts the delay. The operator and the oracle must always be different keys.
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

    /// @notice Puts a proposed key in place once its delay has passed. Calls already open are unaffected; from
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
        else guardian = p.key;
        emit KeyChanged(role, previous, p.key);
    }

    function _keyOf(Role role) internal view returns (address) {
        if (role == Role.Operator) return operator;
        if (role == Role.Oracle) return oracle;
        return guardian;
    }

    function _checkRolesDiffer(Role role, address key) internal view {
        if ((role == Role.Operator && key == oracle) || (role == Role.Oracle && key == operator)) {
            revert RolesMustDiffer();
        }
    }

    // ============================================================================================== modules

    /// @notice Proposes a new rule module under an unused id. It can be added `keyChangeDelay` seconds from now,
    ///         with the code it has now, so anyone watching the vault sees it coming.
    function proposeModule(uint32 id, address impl) external onlyAdmin {
        if (id == 0 || modules[id].impl != address(0)) revert ModuleExists();
        if (impl.code.length == 0) revert BadModule();
        uint64 eta = uint64(block.timestamp) + keyChangeDelay;
        bytes32 codehash = impl.codehash;
        pendingModules[id] = PendingModule({impl: impl, codehash: codehash, eta: eta});
        emit ModuleProposed(id, impl, codehash, eta);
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
        modules[id] = Module({impl: p.impl, codehash: p.codehash, open: true});
        emit ModuleAdded(id, p.impl, p.codehash);
    }

    /// @notice Stops a module taking new calls. Its open calls still settle, void and exit. Admin or guardian.
    function closeModule(uint32 id) external {
        if (msg.sender != admin && msg.sender != guardian) revert NotAllowed();
        Module storage m = modules[id];
        if (m.impl == address(0)) revert UnknownModuleId();
        if (!m.open) revert ModuleNotOpen();
        m.open = false;
        emit ModuleClosed(id, msg.sender);
    }

    /// @notice Lets a closed module take new calls again, at once, like `unpause`: its code is the code that was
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

    /// @notice Stops new fills and new calls. Settling, voids, recalls, exits and fee sweeps keep working.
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

    /// @notice `rules::returned` restated, on the stake after the fee: the payout on a win, the stake on a level
    ///         result or a void, nothing on a loss.
    function returned(Outcome o, uint256 stakeUnits, uint16 priceX100) public pure returns (uint256) {
        if (o == Outcome.Won) return payout(stakeUnits, priceX100);
        if (o == Outcome.Level || o == Outcome.Void) return stakeUnits;
        return 0;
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

    /// @notice A call's fee, its winning payout (on the stake less the fee) and the house liability it locks.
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

    /// @notice The call's id: the EIP-712 digest of its intent.
    function hashIntent(CallIntent calldata i) external view returns (bytes32) {
        return _intentDigest(i);
    }

    function hashReading(Reading calldata r) external view returns (bytes32) {
        return _hashTypedData(keccak256(abi.encode(READING_TYPEHASH, r)));
    }

    function hashCall(CallRecord calldata c) external pure returns (bytes32) {
        return keccak256(abi.encode(c));
    }

    function floatOf(address account) external view returns (uint256) {
        return accounts[account].float;
    }

    function today() external view returns (uint256) {
        return _today();
    }

    // =========================================================================================== internals

    /// @dev Checks one call and opens it, or returns why not without changing anything. The module is asked last,
    ///      once everything the vault itself checks has passed.
    function _open(
        OpenItem calldata o,
        SignedReading[] calldata readings,
        uint256 day,
        uint16 ceiling,
        uint256 houseFreeUnits
    ) internal returns (bytes32 id, Refusal why, uint16 code, bool ok, uint256 liabUnits) {
        CallIntent calldata it = o.intent;
        id = _intentDigest(it);
        if (it.deadline < block.timestamp) return (id, Refusal.Expired, 0, false, 0);
        if (it.stake == 0 || it.stake % unit != 0) return (id, Refusal.BadStake, 0, false, 0);
        if (calls[id] != bytes32(0)) return (id, Refusal.Duplicate, 0, false, 0);

        address key = _recover(id, o.signature);
        StoredPermission memory p = permissions[it.account][key];
        if (key == address(0) || p.validUntil < block.timestamp) return (id, Refusal.NoPermission, 0, false, 0);

        uint256 stakeUnits = it.stake / unit;
        if (stakeUnits > p.perCallMaxUnits) return (id, Refusal.OverPerCallMax, 0, false, 0);
        if (o.priceX100 < it.minPriceX100) return (id, Refusal.PriceBelowMin, 0, false, 0);
        if (o.priceX100 < MIN_PRICE_X100 || o.priceX100 > maxPriceX100) {
            return (id, Refusal.PriceOutOfRange, 0, false, 0);
        }
        uint256 fee;
        (fee,, liabUnits) = _amounts(stakeUnits, o.feeBps, o.priceX100);
        // The fee actually charged, after rounding, must sit within both limits, not just its rate.
        uint256 maxBps = ceiling < it.maxFeeBps ? ceiling : it.maxFeeBps;
        if (o.feeBps > maxBps || fee * BPS > stakeUnits * maxBps) return (id, Refusal.FeeTooHigh, 0, false, 0);

        Account storage a = accounts[it.account];
        if (a.float < it.stake) return (id, Refusal.FloatShort, 0, false, 0);
        // Today's profit does not buy room past the limit: open stakes may outlive midnight, and tomorrow starts at 0.
        int256 lossSoFar = a.day == day && a.dayLossUnits > 0 ? int256(a.dayLossUnits) : int256(0);
        if (lossSoFar + int256(uint256(a.openStakeUnits) + stakeUnits) > int256(uint256(p.dailyLossUnits))) {
            return (id, Refusal.DailyLossLimit, 0, false, 0);
        }
        if (liabUnits > houseFreeUnits) return (id, Refusal.HouseShort, 0, false, 0);

        (bool allowed, Refusal mwhy, uint16 mcode, bytes32 st) = _moduleOpen(it, o.entry, readings);
        if (!allowed) return (id, mwhy, mcode, false, 0);

        ok = true;
        a.float = uint96(uint256(a.float) - it.stake);
        a.openStakeUnits = _u48(uint256(a.openStakeUnits) + stakeUnits);
        a.openLiabilityUnits = _u48(uint256(a.openLiabilityUnits) + liabUnits);
        a.lastOpenAt = uint32(block.timestamp);

        CallRecord memory rec = CallRecord({
            account: it.account,
            module: it.module,
            matchId: it.matchId,
            pick: it.pick,
            stakeUnits: uint64(stakeUnits),
            priceX100: o.priceX100,
            feeBps: o.feeBps,
            epoch: a.epoch,
            state: st
        });
        calls[id] = keccak256(abi.encode(rec));
        emit CallOpened(id, it.account, key, rec);
    }

    /// @dev Asks the intent's module whether the call may open: the state to keep if it may, else why not.
    function _moduleOpen(CallIntent calldata it, uint256[] calldata entry, SignedReading[] calldata readings)
        internal
        view
        returns (bool allowed, Refusal why, uint16 code, bytes32 st)
    {
        Module memory m = modules[it.module];
        if (m.impl == address(0)) return (false, Refusal.UnknownModule, 0, 0);
        if (!m.open) return (false, Refusal.ModuleClosed, 0, 0);
        if (m.impl.codehash != m.codehash) return (false, Refusal.ModuleCodeChanged, 0, 0);
        (bool found, Refusal bad, Reading[] memory got) = _gather(entry, readings, it.matchId);
        if (!found) return (false, bad, 0, 0);
        (bool ok, bytes32 w0, bytes32 w1,) =
            _callModule(m.impl, abi.encodeCall(IRuleModule.open, (it.matchId, it.pick, it.terms, got)), 2);
        if (!ok || uint256(w1) > type(uint16).max) return (false, Refusal.ModuleFailed, 0, 0);
        if (uint256(w1) != 0) return (false, Refusal.ModuleRefused, uint16(uint256(w1)), 0);
        return (true, Refusal.Expired, 0, w0);
    }

    function _settle(uint256 i, SettleItem calldata s, SignedReading[] calldata readings, uint256 day)
        internal
        returns (bool done, uint256 releaseUnits, uint256 houseGainUnits, uint256 feeUnits)
    {
        CallRecord calldata c = s.call;
        (bool live, bool skip, Refusal why) = _checkLive(s.id, c);
        if (skip) {
            emit CallSkipped(s.id, i, why);
            return (false, 0, 0, 0);
        }
        if (!live) revert SettleRefused(i, why, 0);
        done = true;

        (Outcome o, bytes32 label) = _moduleDecide(i, c, s.evidence, readings);
        (uint256 fee, uint256 pay, uint256 liab) = _amounts(c.stakeUnits, c.feeBps, c.priceX100);
        uint256 back;
        if (o == Outcome.Won) {
            back = pay;
            feeUnits = fee;
        } else if (o == Outcome.Lost) {
            houseGainUnits = liab + (c.stakeUnits - fee);
            feeUnits = fee;
        } else {
            // Level, or a void the module proved: the whole stake comes back, fee included.
            back = c.stakeUnits;
            houseGainUnits = liab;
        }
        releaseUnits = liab;

        Account storage a = accounts[c.account];
        a.openStakeUnits = uint48(uint256(a.openStakeUnits) - c.stakeUnits);
        a.openLiabilityUnits = uint48(uint256(a.openLiabilityUnits) - liab);
        if (back != 0) a.float = _u96(uint256(a.float) + back * unit);
        int64 loss = int64(c.stakeUnits) - int64(uint64(back));
        if (a.day != day) {
            a.day = uint32(day);
            a.dayLossUnits = loss;
        } else {
            a.dayLossUnits += loss;
        }
        calls[s.id] = DONE;
        if (o == Outcome.Void) emit CallVoided(s.id, c.account, label, back * unit);
        else emit CallSettled(s.id, c.account, o, back * unit, feeUnits * unit);
    }

    /// @dev Asks the call's module how it came out, or reverts the batch: evidence that does not decide the call
    ///      is a bad proof. A closed module still decides the calls opened under it.
    function _moduleDecide(
        uint256 i,
        CallRecord calldata c,
        uint256[] calldata evidence,
        SignedReading[] calldata readings
    ) internal view returns (Outcome o, bytes32 label) {
        Module memory m = modules[c.module];
        if (m.impl == address(0)) revert SettleRefused(i, Refusal.UnknownModule, 0);
        if (m.impl.codehash != m.codehash) revert SettleRefused(i, Refusal.ModuleCodeChanged, 0);
        (bool found, Refusal bad, Reading[] memory got) = _gather(evidence, readings, c.matchId);
        if (!found) revert SettleRefused(i, bad, 0);
        (bool ok, bytes32 w0, bytes32 w1, bytes32 w2) =
            _callModule(m.impl, abi.encodeCall(IRuleModule.decide, (c.matchId, c.pick, c.state, got)), 3);
        if (!ok || uint256(w0) > uint256(type(uint8).max) || uint256(w2) > type(uint16).max) {
            revert SettleRefused(i, Refusal.ModuleFailed, 0);
        }
        uint256 raw = uint256(w0);
        if (raw > uint256(uint8(Outcome.Void))) revert SettleRefused(i, Refusal.ModuleFailed, 0);
        o = Outcome(uint8(raw));
        label = w1;
        if (uint256(w2) != 0 || o == Outcome.NotYet) revert SettleRefused(i, Refusal.NotDecided, uint16(uint256(w2)));
        if (o == Outcome.Void && label == bytes32(0)) revert SettleRefused(i, Refusal.ModuleFailed, 0);
    }

    /// @dev The readings a call names, each checked to be in the batch and of the call's market.
    function _gather(uint256[] calldata idx, SignedReading[] calldata readings, bytes32 matchId)
        internal
        pure
        returns (bool found, Refusal bad, Reading[] memory got)
    {
        if (idx.length > MAX_READINGS_PER_CALL) return (false, Refusal.BadReadingIndex, got);
        got = new Reading[](idx.length);
        for (uint256 k; k < idx.length; ++k) {
            if (idx[k] >= readings.length) return (false, Refusal.BadReadingIndex, got);
            Reading calldata r = readings[idx[k]].reading;
            if (r.matchId != matchId) return (false, Refusal.WrongMatch, got);
            got[k] = r;
        }
        return (true, Refusal.Expired, got);
    }

    /// @dev Calls a module read-only with `moduleGasLimit`, reading back at most three words. Refuses to run with
    ///      less gas than the limit can be forwarded with, so a call is never failed by starving it.
    function _callModule(address impl, bytes memory data, uint256 words)
        internal
        view
        returns (bool ok, bytes32 w0, bytes32 w1, bytes32 w2)
    {
        uint256 g = moduleGasLimit;
        if (gasleft() < g + g / 63 + 10_000) revert NotEnoughGas();
        assembly ("memory-safe") {
            let out := mload(0x40)
            ok := staticcall(g, impl, add(data, 32), mload(data), out, 96)
            if lt(returndatasize(), mul(words, 32)) { ok := 0 }
            w0 := mload(out)
            w1 := mload(add(out, 32))
            w2 := mload(add(out, 64))
        }
    }

    function _intentDigest(CallIntent calldata it) internal view returns (bytes32) {
        return _hashTypedData(
            keccak256(
                abi.encode(
                    CALL_INTENT_TYPEHASH,
                    it.account,
                    it.module,
                    it.matchId,
                    it.pick,
                    it.stake,
                    it.minPriceX100,
                    it.maxFeeBps,
                    keccak256(it.terms),
                    it.nonce,
                    it.deadline
                )
            )
        );
    }

    /// @dev Whether `c` is the open call `id` of its account's current epoch (`live`); whether it is already
    ///      final or from an exited epoch, so a settle or void should pass over it (`skip`); else why it is
    ///      refused. A record that does not match what was opened is never skipped: it reverts.
    function _checkLive(bytes32 id, CallRecord calldata c) internal view returns (bool live, bool skip, Refusal why) {
        bytes32 stored = calls[id];
        if (stored == DONE) return (false, true, Refusal.AlreadyFinal);
        if (stored != keccak256(abi.encode(c))) return (false, false, Refusal.UnknownCall);
        if (accounts[c.account].epoch != c.epoch) return (false, true, Refusal.StaleCall);
        return (true, false, Refusal.UnknownCall);
    }

    function _verifyReadings(SignedReading[] calldata readings) internal view {
        address o = oracle;
        for (uint256 i; i < readings.length; ++i) {
            bytes32 digest = _hashTypedData(keccak256(abi.encode(READING_TYPEHASH, readings[i].reading)));
            address signer = _recover(digest, readings[i].signature);
            if (signer != o || signer == address(0)) revert BadReading(i);
        }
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

    /// @dev ERC-1271 for an account with code (Kernel 0.3.1); if that does not answer yes, a plain ECDSA
    ///      signature by the account itself (an ordinary wallet, or a delegated EOA).
    function _isValidAccountSignature(address account, bytes32 digest, bytes calldata signature)
        internal
        view
        returns (bool)
    {
        if (account.code.length != 0) {
            bytes memory data = abi.encodeCall(IERC1271.isValidSignature, (digest, signature));
            bool ok;
            bytes32 answer;
            // Read at most 32 bytes back, so an account cannot make the caller pay to copy a huge answer.
            assembly ("memory-safe") {
                ok := staticcall(gas(), account, add(data, 32), mload(data), 0, 32)
                if lt(returndatasize(), 32) { ok := 0 }
                answer := mload(0)
            }
            if (ok && answer == bytes32(ERC1271_MAGIC)) return true;
        }
        address signer = _recover(digest, signature);
        return signer != address(0) && signer == account;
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
