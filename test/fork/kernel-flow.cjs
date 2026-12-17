// Mainnet-copy check of InstantVault v1 (one pool per event) against a real Kernel 0.3.1 account using Predict's
// ECDSA validator and real BSC USDT, with the modules the deploy script deploys. Runs against anvil forked from BSC
// mainnet on 127.0.0.1:8556. Uses only anvil's public test keys.
const { createRequire } = require("node:module");
const req = createRequire(require("node:path").resolve(process.env.CRISP_TRADING_DIR || require("node:path").join(__dirname, "../../../crisp-trading"), "package.json"));
const viem = req("viem");
const { privateKeyToAccount } = req("viem/accounts");
const { createKernelAccount, constants } = req("@zerodev/sdk");
const { signerToEcdsaValidator } = req("@zerodev/ecdsa-validator");
const { getEntryPoint, KERNEL_V3_1 } = constants;

const RPC = "http://127.0.0.1:8556";
const VAULT = process.argv[2];
const USDT = "0x55d398326f99059fF775485246999027B3197955";
const PREDICT_VALIDATOR = "0x845ADb2C711129d4f3966735eD98a9F09fC4cE57";
const bsc = viem.defineChain({ id: 56, name: "bsc-fork", nativeCurrency: { name: "BNB", symbol: "BNB", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } });
const pub = viem.createPublicClient({ chain: bsc, transport: viem.http(RPC) });
const keys = {
  admin: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80", // anvil key 0
  operator: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d", // anvil key 1
  oracle: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a", // anvil key 2
  owner: "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a", // anvil key 4: the Kernel owner (Privy's role)
  session: "0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba", // anvil key 5: the per-user session key
  allocator: "0x4bbbf85ce3377467afe5d46f804f221813b2bb87f24d81f60f1fcdbf7cbf4356", // anvil key 7
};
const acct = Object.fromEntries(Object.entries(keys).map(([k, v]) => [k, privateKeyToAccount(v)]));
const wallet = a => viem.createWalletClient({ account: a, chain: bsc, transport: viem.http(RPC) });
const RECORD = "(address wallet,address sessionKey,uint32 module,bytes32 eventId,bytes32 marketId,uint8 side,uint64 stakeUnits,uint16 priceX100,uint16 feeBps,uint32 epoch,bytes32 state)";
const ORDER = "(address wallet,uint32 module,bytes32 eventId,bytes32 marketId,uint8 side,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline)";
const SIGNED_READING = "(bytes32 eventId,(bytes32 marketId,uint64 seq,int64 clock,bytes32 line) reading,bytes signature)";
const abi = viem.parseAbi([
  "function authorise((address wallet,address sessionKey,uint256 balanceCap,uint256 perTradeMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce) p, bytes signature)",
  "function deposit(address wallet,address sessionKey,uint256 amount)",
  "function withdraw(address wallet,uint256 amount)",
  "function exit()",
  "function requestWithdrawal()",
  "function revoke(address sessionKey)",
  "function fundHouse(uint256 amount)",
  "function withdrawHouse(address to,uint256 amount)",
  "function setFeeBps(uint16 bps)",
  "function openPool(bytes32 eventId,uint256 amount)",
  "function fundPool(bytes32 eventId,uint256 amount)",
  "function sweepPool(bytes32 eventId,uint256 amount)",
  "function closePool(bytes32 eventId)",
  "function withdrawFees()",
  `function releaseStale((bytes32 id,${RECORD} trade)[] items)`,
  "function players(address) view returns (uint96 balance,uint48 openStakeUnits,uint48 openLiabilityUnits,uint32 epoch,uint32 lastOpenAt,uint32 day,int64 dayLossUnits,uint32 withdrawableAt)",
  "function treasury() view returns (uint128)",
  "function pools(bytes32) view returns (uint64 freeUnits,uint64 lockedUnits,uint64 feeUnits,uint32 openTrades,bool open)",
  "function state() view returns (uint128 fees,uint40 lastOperatorAt,uint16 feeBps,bool paused)",
  "function modules(uint32) view returns (address impl,bool open,uint16 maxPriceX100,bytes32 codehash)",
  "function permissions(address,address) view returns (uint96 balanceCap,uint32 validUntil,uint64 perTradeMaxUnits,uint64 dailyLossUnits)",
  `event TradeOpened(bytes32 indexed id,address indexed wallet,bytes32 indexed eventId,address sessionKey,${RECORD} trade)`,
  "event OrderRejected(bytes32 indexed id,address indexed wallet,bytes32 indexed eventId,uint256 index,uint8 why,uint16 code)",
  "event TradeSettled(bytes32 indexed id,address indexed wallet,bytes32 indexed eventId,uint32 refundPpm,uint32 sharePpm,bytes32 reason,uint256 returned,uint256 fee)",
  "event TradeVoided(bytes32 indexed id,address indexed wallet,bytes32 indexed eventId,bytes32 reason,uint256 returned)",
  "event StaleReleased(bytes32 indexed id,address indexed wallet,bytes32 indexed eventId,uint256 released)",
  `function openTrades((${ORDER} order,bytes signature,uint16 priceX100,uint16 feeBps,uint256[] entry,bytes witness)[] fills,${SIGNED_READING}[] readings)`,
  `function settleTrades((bytes32 id,${RECORD} trade,uint256[] evidence,bytes witness)[] items,${SIGNED_READING}[] readings)`,
  `function voidTrades((bytes32 id,${RECORD} trade,bytes32 reason)[] items)`,
]);
const erc20 = viem.parseAbi(["function balanceOf(address) view returns (uint256)", "function approve(address,uint256) returns (bool)", "function transfer(address,uint256) returns (bool)"]);
const domain = { name: "InstantVault", version: "1", chainId: 56, verifyingContract: VAULT };
const types = {
  Permission: [{ name: "wallet", type: "address" }, { name: "sessionKey", type: "address" }, { name: "balanceCap", type: "uint256" }, { name: "perTradeMax", type: "uint256" }, { name: "dailyLossLimit", type: "uint256" }, { name: "validUntil", type: "uint64" }, { name: "nonce", type: "uint64" }],
  Order: [{ name: "wallet", type: "address" }, { name: "module", type: "uint32" }, { name: "eventId", type: "bytes32" }, { name: "marketId", type: "bytes32" }, { name: "side", type: "uint8" }, { name: "stake", type: "uint256" }, { name: "minPriceX100", type: "uint16" }, { name: "maxFeeBps", type: "uint16" }, { name: "terms", type: "bytes" }, { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint64" }],
  EventReading: [{ name: "eventId", type: "bytes32" }, { name: "reading", type: "Reading" }],
  Reading: [{ name: "marketId", type: "bytes32" }, { name: "seq", type: "uint64" }, { name: "clock", type: "int64" }, { name: "line", type: "bytes32" }],
};
const rpc = (method, params) => pub.request({ method, params });
const send = async (who, fn, args, to = VAULT, a = abi) => {
  const hash = await wallet(acct[who] ?? who).writeContract({ address: to, abi: a, functionName: fn, args, account: acct[who] ?? who });
  const r = await pub.waitForTransactionReceipt({ hash });
  if (r.status !== "success") {
    const vaultErrors = viem.parseAbi(["error PermissionExpired()", "error OverBalanceCap()", "error TransferFailed()", "error IsPaused()", "error AmountTooLarge()", "error NotOperator()", "error NotAllocator()", "error PoolBusy()", "error PoolNotOpen()", "error InsufficientPool()", "error InsufficientHouse()", "error NotWholeUnits()"]);
    try { await pub.simulateContract({ address: to, abi: [...a, ...vaultErrors], functionName: fn, args, account: acct[who] ?? who }); } catch (e) { throw new Error(`${fn} reverted: ${e.shortMessage ?? e.message}`); }
    throw new Error(`${fn} reverted (simulation passes now; block ${r.blockNumber})`);
  }
  return r;
};
const fails0 = viem.parseAbi(["error PoolBusy()", "error InsufficientPool()", "error NotAllocator()", "error WithdrawalNotReady(uint256 at)"]);
const refuses = async (who, fn, args, pattern) => {
  try { await pub.simulateContract({ address: VAULT, abi: [...abi, ...fails0], functionName: fn, args, account: acct[who] ?? who }); return false; } catch (e) { return pattern.test([e.cause?.data?.errorName, e.shortMessage, e.message].join(" ")); }
};
const reasonOf = e => viem.hexToString(e.args.reason, { size: 32 }).replace(/\0+$/, "");
const events = r => viem.parseEventLogs({ abi, logs: r.logs }).map(e => `${e.eventName}${(e.eventName === "TradeVoided" || e.eventName === "TradeSettled") && reasonOf(e) ? ` ${reasonOf(e)}` : ""}`);
const usd = v => (Number(v) / 1e18).toFixed(2);
const CENT = 10n ** 16n;
let fails = 0;
const check = (name, ok, extra = "") => { console.log(`  ${ok ? "ok  " : "FAIL"}  ${name}${extra ? ` (${extra})` : ""}`); if (!ok) fails++; };

async function setUsdt(holder, amount) {
  // Finds the balance mapping's slot by trying the first few and reading balanceOf back.
  for (let slot = 0; slot < 10; slot++) {
    const key = viem.keccak256(viem.encodeAbiParameters([{ type: "address" }, { type: "uint256" }], [holder, BigInt(slot)]));
    const before = await rpc("eth_getStorageAt", [USDT, key, "latest"]);
    await rpc("anvil_setStorageAt", [USDT, key, viem.pad(viem.toHex(amount), { size: 32 })]);
    if ((await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [holder] })) === amount) return slot;
    await rpc("anvil_setStorageAt", [USDT, key, before]);
  }
  throw new Error("USDT balance slot not found");
}

const pool = async e => pub.readContract({ address: VAULT, abi, functionName: "pools", args: [e] });

(async () => {
  const now = Number((await pub.getBlock()).timestamp);
  const [impl, open1, ceiling1] = await pub.readContract({ address: VAULT, abi, functionName: "modules", args: [1] });
  const caps = viem.parseAbi(["function maxLateCap() view returns (uint32)", "function maxEntryLagCap() view returns (uint32)"]);
  const [lateCap, lagCap] = await Promise.all(["maxLateCap", "maxEntryLagCap"].map(f => pub.readContract({ address: impl, abi: caps, functionName: f })));
  check("module 1 is v1's own UpDownModule: open, price ceiling 10.00x, caps 20 s late and 3 readings", open1 && ceiling1 === 1000 && lateCap === 20 && lagCap === 3, `${impl} ${open1} ${ceiling1} ${lateCap} ${lagCap}`);

  console.log("Kernel account");
  const entryPoint = getEntryPoint("0.7");
  const validator = await signerToEcdsaValidator(pub, { signer: acct.owner, entryPoint, kernelVersion: KERNEL_V3_1, validatorAddress: PREDICT_VALIDATOR });
  const kernel = await createKernelAccount(pub, { plugins: { sudo: validator }, entryPoint, kernelVersion: KERNEL_V3_1, index: 0n });
  const { factory, factoryData } = await kernel.getFactoryArgs();
  const dep = await wallet(acct.admin).sendTransaction({ to: factory, data: factoryData });
  await pub.waitForTransactionReceipt({ hash: dep });
  const code = await pub.getCode({ address: kernel.address });
  check("Kernel 0.3.1 account deployed with Predict's validator", !!code && code.length > 2, kernel.address);

  // Admin funds the treasury and sets the 1% fee; the allocator opens one pool per race.
  await setUsdt(acct.admin.address, 10_000n * 10n ** 18n);
  await send("admin", "approve", [VAULT, viem.maxUint256], USDT, erc20);
  await send("admin", "fundHouse", [2_000n * 10n ** 18n]);
  await send("admin", "setFeeBps", [100]);
  const raceA = viem.pad(viem.toHex(41n), { size: 32 }); // the engine's event rows, as on chain
  const raceB = viem.pad(viem.toHex(42n), { size: 32 });
  const raceC = viem.pad(viem.toHex(43n), { size: 32 }); // never opened
  await send("allocator", "openPool", [raceA, 500n * 10n ** 18n]);
  await send("allocator", "openPool", [raceB, 300n * 10n ** 18n]);
  const t0 = await pub.readContract({ address: VAULT, abi, functionName: "treasury" });
  const [aFree0] = await pool(raceA), [bFree0] = await pool(raceB);
  check("treasury funded with real USDT; two race pools opened from it", t0 === 1_200n * 10n ** 18n && aFree0 === 50_000n && bFree0 === 30_000n, `treasury $${usd(t0)}, A $${Number(aFree0) / 100}, B $${Number(bFree0) / 100}`);
  check("only the allocator moves pool money", await refuses("admin", "fundPool", [raceA, 1n * 10n ** 18n], /NotAllocator/));

  console.log("Permission signed by the Kernel account (ERC-1271)");
  const balanceCap = 2n ** 96n - 1n, perTradeMax = 5n * 10n ** 18n, dailyLossLimit = (2n ** 63n - 1n) * 10n ** 16n;
  const permission = { wallet: kernel.address, sessionKey: acct.session.address, balanceCap, perTradeMax, dailyLossLimit, validUntil: BigInt(now + 90 * 86400), nonce: 1n };
  const sig = await kernel.signTypedData({ domain, types: { Permission: types.Permission }, primaryType: "Permission", message: permission });
  const r1 = await send("operator", "authorise", [permission, sig]);
  check("vault accepts the Kernel's signature", r1.status === "success", `${(sig.length - 2) / 2} bytes`);
  const stored = await pub.readContract({ address: VAULT, abi, functionName: "permissions", args: [kernel.address, acct.session.address] });
  check("stored: no balance cap, $5 per trade, no daily loss limit", stored[0] === balanceCap && stored[2] === 500n && stored[3] === 2n ** 63n - 1n);
  // A signature from someone other than the owner must fail.
  const forged = await createKernelAccount(pub, { plugins: { sudo: await signerToEcdsaValidator(pub, { signer: acct.session, entryPoint, kernelVersion: KERNEL_V3_1, validatorAddress: PREDICT_VALIDATOR }) }, entryPoint, kernelVersion: KERNEL_V3_1, index: 0n, address: kernel.address });
  const badSig = await forged.signTypedData({ domain, types: { Permission: types.Permission }, primaryType: "Permission", message: { ...permission, nonce: 2n } });
  let refused = false;
  try { await pub.simulateContract({ address: VAULT, abi, functionName: "authorise", args: [{ ...permission, nonce: 2n }, badSig], account: acct.operator }); } catch (e) { refused = /BadSignature|0x5cd5d233|revert/i.test(String(e.shortMessage ?? e.message)); }
  check("a signature by anyone but the Kernel's owner is refused", refused);

  console.log("Deposit from the Kernel account");
  await setUsdt(kernel.address, 50n * 10n ** 18n);
  // In production this approve is a ZeroDev-sponsored user operation from crisp-trading; here the account is impersonated.
  await rpc("anvil_impersonateAccount", [kernel.address]);
  await rpc("anvil_setBalance", [kernel.address, viem.toHex(10n ** 18n)]);
  const kernelSigner = { address: kernel.address, type: "json-rpc" };
  await send(kernelSigner, "approve", [VAULT, viem.maxUint256], USDT, erc20);
  await send("operator", "deposit", [kernel.address, acct.session.address, 30n * 10n ** 18n]);
  let a = await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] });
  check("$30 moved into the vault", a[0] === 30n * 10n ** 18n);

  console.log("Trades on two F1 races at once, each on its own pool");
  const marketA = viem.keccak256(viem.toHex("f1_abu-dhabi-2026_1_44_1"));
  const marketB = viem.keccak256(viem.toHex("f1_qatar-2026_16_81_1"));
  const word = v => viem.pad(viem.toHex(BigInt.asUintN(256, BigInt(v))), { size: 32 });
  const reading = (marketId, seq, clock, l) => ({ marketId, seq: BigInt(seq), clock: BigInt(clock), line: word(l) });
  const signReading = async (eventId, r) => ({ eventId, reading: r, signature: await acct.oracle.signTypedData({ domain, types: { EventReading: types.EventReading, Reading: types.Reading }, primaryType: "EventReading", message: { eventId, reading: r } }) });
  const terms = q => viem.encodeAbiParameters([{ type: "uint32" }, { type: "uint64" }, { type: "uint32" }, { type: "uint32" }], [15, BigInt(q), 3, 3]); // F1: 15 s, lag 3, 3 s late
  const order = (eventId, marketId, side, stake, nonce, q = 1) => ({ wallet: kernel.address, module: 1, eventId, marketId, side, stake, minPriceX100: 150, maxFeeBps: 100, terms: terms(q), nonce: BigInt(nonce), deadline: BigInt(now + 3600) });
  const fill = async (o, price, entry = 0) => ({ order: o, signature: await acct.session.signTypedData({ domain, types: { Order: types.Order }, primaryType: "Order", message: o }), priceX100: price, feeBps: 100, entry: [BigInt(entry)], witness: "0x" });
  const sendV = async (fn, args) => { const hash = await wallet(acct.operator).writeContract({ address: VAULT, abi, functionName: fn, args }); const r = await pub.waitForTransactionReceipt({ hash }); if (r.status !== "success") throw new Error(`${fn} reverted`); return r; };

  // One batch: an A trade on A's reading, a B trade on B's reading, and three orders the vault must refuse.
  const entryA = await signReading(raceA, reading(marketA, 2, 1000, 1500));
  const entryB = await signReading(raceB, reading(marketB, 2, 1000, 800));
  const upA = await fill(order(raceA, marketA, 0, 5n * 10n ** 18n, 1), 190, 0);
  const downB = await fill(order(raceB, marketB, 1, 4n * 10n ** 18n, 2), 210, 1);
  const tooBig = await fill(order(raceA, marketA, 1, 6n * 10n ** 18n, 3), 190, 0);
  const noPool = await fill(order(raceC, marketA, 0, 1n * 10n ** 18n, 4), 190, 0);
  const otherEvent = await fill(order(raceA, marketB, 0, 1n * 10n ** 18n, 5), 190, 1); // B's reading on an A order
  const r2 = await sendV("openTrades", [[upA, downB, tooBig, noPool, otherEvent], [entryA, entryB]]);
  const ev2 = viem.parseEventLogs({ abi, logs: r2.logs });
  const opened = ev2.filter(e => e.eventName === "TradeOpened");
  const why = Object.fromEntries(ev2.filter(e => e.eventName === "OrderRejected").map(e => [Number(e.args.index), e.args.why]));
  check("two trades open in one batch, one per race", opened.length === 2 && opened[0].args.eventId === raceA && opened[1].args.eventId === raceB, `gas ${r2.gasUsed}`);
  check("refused on their own: over $5 (4), no pool for the race (24 PoolClosed), another race's reading (15 WrongMarket)", why[2] === 4 && why[3] === 24 && why[4] === 15, JSON.stringify(why));
  const [aFree1, aLocked1] = await pool(raceA), [bFree1, bLocked1] = await pool(raceB);
  check("each race locks its own trade's liability: A 4.45, B 4.35", aLocked1 === 445n && bLocked1 === 435n && aFree1 === aFree0 - 445n && bFree1 === bFree0 - 435n, `A ${aLocked1}c, B ${bLocked1}c`);

  // Settle both in one batch: A's Up wins, B's Down loses.
  const cA = opened[0].args, cB = opened[1].args;
  const ev = [
    await signReading(raceA, reading(marketA, 5, 1014, 1800)), await signReading(raceA, reading(marketA, 6, 1016, 2100)),
    await signReading(raceB, reading(marketB, 5, 1014, 900)), await signReading(raceB, reading(marketB, 6, 1016, 950)),
  ];
  const before = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[0];
  const r3 = await sendV("settleTrades", [[{ id: cA.id, trade: cA.trade, evidence: [0n, 1n], witness: "0x" }, { id: cB.id, trade: cB.trade, evidence: [2n, 3n], witness: "0x" }], ev]);
  const after = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[0];
  check("A's win pays $9.40 from A's pool; B's loss stays in B's pool", events(r3).filter(x => x === "TradeSettled").length === 2 && after - before === 940n * CENT, `balance $${usd(before)} -> $${usd(after)}`);
  const [aFree2, aLocked2, aFees2] = await pool(raceA), [bFree2, bLocked2, bFees2] = await pool(raceB);
  check("A paid out of A only, B gained in B only, fees per pool", aFree2 === aFree0 - 445n && bFree2 === bFree0 + 396n && aLocked2 + bLocked2 === 0n && aFees2 === 5n && bFees2 === 4n, `A free ${aFree2}c fees ${aFees2}c, B free ${bFree2}c fees ${bFees2}c`);

  // A void with the engine's reason, and a late settle reading (proven late_tick void), both in race B.
  const entry2 = await signReading(raceB, reading(marketB, 10, 2000, -500));
  const v1 = await fill(order(raceB, marketB, 1, 3n * 10n ** 18n, 6, 9), 210);
  const c2 = viem.parseEventLogs({ abi, logs: (await sendV("openTrades", [[v1], [entry2]])).logs }).find(e => e.eventName === "TradeOpened").args;
  const r5 = await sendV("voidTrades", [[{ id: c2.id, trade: c2.trade, reason: viem.stringToHex("pit_after", { size: 32 }) }]]);
  check("a void carries the engine's reason", events(r5).includes("TradeVoided pit_after"));
  const entry3 = await signReading(raceB, reading(marketB, 20, 3000, 700));
  const v2 = await fill(order(raceB, marketB, 0, 2n * 10n ** 18n, 7, 19), 175);
  const c3 = viem.parseEventLogs({ abi, logs: (await sendV("openTrades", [[v2], [entry3]])).logs }).find(e => e.eventName === "TradeOpened").args;
  const l1 = await signReading(raceB, reading(marketB, 21, 3010, 700)), l2 = await signReading(raceB, reading(marketB, 22, 3020, 900)); // 5 s past 3015 > 3 s
  const r7 = await sendV("settleTrades", [[{ id: c3.id, trade: c3.trade, evidence: [0n, 1n], witness: "0x" }], [l1, l2]]);
  check("a late settle reading is a proven late_tick refund (stake and fee back)", events(r7).includes("TradeSettled late_tick"));

  console.log("Pool moves");
  await send("allocator", "fundPool", [raceB, 100n * 10n ** 18n]);
  await send("allocator", "sweepPool", [raceA, 100n * 10n ** 18n]);
  const [aFree3,, aFees3] = await pool(raceA);
  const [fees3] = await pub.readContract({ address: VAULT, abi, functionName: "state" });
  check("top up B, sweep $100 of A's free money; A's fees move to the fee balance", aFree3 === aFree2 - 10_000n && aFees3 === 0n && fees3 === 5n * CENT, `A free ${aFree3}c, fee balance $${usd(fees3)}`);

  console.log("The wallet's own withdrawal waits 10 minutes (the wallet delay)");
  await send(kernelSigner, "requestWithdrawal", []);
  const requested = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[7];
  const tooSoon = await refuses(kernel.address, "withdraw", [kernel.address, 10n ** 18n], /WithdrawalNotReady/);
  await rpc("evm_increaseTime", [601]);
  await rpc("evm_mine", []);
  const usdtBefore = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  await send(kernelSigner, "withdraw", [kernel.address, 10n ** 18n]);
  const usdtAfter = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  const cleared = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[7];
  check("the Kernel account asks, is refused before the wait, and is paid $1 after it; the request is used up", requested > 0 && tooSoon && usdtAfter - usdtBefore === 10n ** 18n && cleared === 0, `requested ${requested}, refused early ${tooSoon}, paid $${usd(usdtAfter - usdtBefore)}`);

  console.log("The operator goes silent with a trade open in race A: exit, then release");
  const entry4 = await signReading(raceA, reading(marketA, 30, 4000, 100));
  const v3 = await fill(order(raceA, marketA, 0, 2n * 10n ** 18n, 8, 29), 190);
  const c4 = viem.parseEventLogs({ abi, logs: (await sendV("openTrades", [[v3], [entry4]])).logs }).find(e => e.eventName === "TradeOpened").args;
  await rpc("evm_increaseTime", [6 * 3600]);
  await rpc("evm_mine", []);
  a = await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] });
  const wBefore = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  await send(kernelSigner, "exit", []);
  const wAfter = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  check("exit pays the Kernel account its balance and the open stake at once", wAfter - wBefore === a[0] + 2n * 10n ** 18n, `$${usd(wAfter - wBefore)}`);
  const [, aLocked4, , aTrades4] = await pool(raceA);
  check("the handed-back trade keeps its lock in race A until released; A cannot close", aLocked4 === 178n && aTrades4 === 1 && (await refuses("allocator", "closePool", [raceA], /PoolBusy/)));
  const r8 = await send("admin", "releaseStale", [[{ id: c4.id, trade: c4.trade }]]);
  check("anyone releases it back into A's pool", events(r8).includes("StaleReleased"));

  console.log("The wallet revokes its session key: it ends 10 minutes later");
  await send(kernelSigner, "revoke", [acct.session.address]);
  const nowS = Number((await pub.getBlock()).timestamp);
  const [, until] = await pub.readContract({ address: VAULT, abi, functionName: "permissions", args: [kernel.address, acct.session.address] });
  check("the session key's permission now ends within the wallet delay", until > nowS && until <= nowS + 600, `ends ${until - nowS} s from now`);

  console.log("Close both pools, sweep fees, empty the vault");
  await send("allocator", "closePool", [raceA]);
  await send("allocator", "closePool", [raceB]);
  await send("admin", "withdrawFees", []);
  const t = await pub.readContract({ address: VAULT, abi, functionName: "treasury" });
  await send("admin", "withdrawHouse", [acct.admin.address, t]);
  const vaultBal = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [VAULT] });
  const [, , , , aOpen] = await pool(raceA), [, , , , bOpen] = await pool(raceB);
  check("both pools closed back into the treasury; the vault ends empty", !aOpen && !bOpen && vaultBal === 0n, `treasury $${usd(t)} withdrawn, vault $${usd(vaultBal)}`);
  console.log(fails ? `${fails} FAILED` : "all passed");
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error(e.shortMessage ?? e.message ?? e); process.exit(1); });
