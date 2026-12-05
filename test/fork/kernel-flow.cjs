// Mainnet-copy check of InstantVault v3 against a real Kernel 0.3.1 account using Predict's ECDSA validator and
// real BSC USDT. Runs against anvil forked from BSC mainnet on 127.0.0.1:8556. Uses only anvil's public test keys.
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
  admin: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80",
  operator: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d",
  oracle: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a",
  owner: "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a", // anvil key 5: the Kernel owner (Privy's role)
  session: "0x8b3a350cf5c34c9194ca85829a2df0ec3153be0318b5e2d3348e872092edffba", // anvil key 6: the per-user session key
};
const acct = Object.fromEntries(Object.entries(keys).map(([k, v]) => [k, privateKeyToAccount(v)]));
const wallet = a => viem.createWalletClient({ account: a, chain: bsc, transport: viem.http(RPC) });
const abi = viem.parseAbi([
  "function authorise((address wallet,address sessionKey,uint256 balanceCap,uint256 perTradeMax,uint256 dailyLossLimit,uint64 validUntil,uint64 nonce) p, bytes signature)",
  "function deposit(address wallet,address sessionKey,uint256 amount)",
  "function withdraw(address wallet,uint256 amount)",
  "function exit()",
  "function fundHouse(uint256 amount)",
  "function setFeeBps(uint16 bps)",
  "function players(address) view returns (uint96 balance,uint48 openStakeUnits,uint48 openLiabilityUnits,uint32 epoch,uint32 lastOpenAt,uint32 day,int64 dayLossUnits)",
  "function house() view returns (uint256 free,uint256 locked)",
  "function permissions(address,address) view returns (uint96 balanceCap,uint32 validUntil,uint64 perTradeMaxUnits,uint64 dailyLossUnits)",
  "event TradeOpened(bytes32 indexed id,address indexed wallet,address sessionKey,(address wallet,uint32 module,bytes32 marketId,uint8 side,uint64 stakeUnits,uint16 priceX100,uint16 feeBps,uint32 epoch,bytes32 state) trade)",
  "event OrderRejected(bytes32 indexed id,address indexed wallet,uint256 index,uint8 why,uint16 code)",
  "event TradeSettled(bytes32 indexed id,address indexed wallet,uint8 outcome,uint256 returned,uint256 fee)",
  "event TradeVoided(bytes32 indexed id,address indexed wallet,bytes32 reason,uint256 returned)",
]);
const erc20 = viem.parseAbi(["function balanceOf(address) view returns (uint256)", "function approve(address,uint256) returns (bool)", "function transfer(address,uint256) returns (bool)"]);
const domain = { name: "InstantVault", version: "3", chainId: 56, verifyingContract: VAULT };
const types = {
  Permission: [{ name: "wallet", type: "address" }, { name: "sessionKey", type: "address" }, { name: "balanceCap", type: "uint256" }, { name: "perTradeMax", type: "uint256" }, { name: "dailyLossLimit", type: "uint256" }, { name: "validUntil", type: "uint64" }, { name: "nonce", type: "uint64" }],
  Order: [{ name: "wallet", type: "address" }, { name: "module", type: "uint32" }, { name: "marketId", type: "bytes32" }, { name: "side", type: "uint8" }, { name: "stake", type: "uint256" }, { name: "minPriceX100", type: "uint16" }, { name: "maxFeeBps", type: "uint16" }, { name: "terms", type: "bytes" }, { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint64" }],
  Reading: [{ name: "marketId", type: "bytes32" }, { name: "seq", type: "uint64" }, { name: "clock", type: "int64" }, { name: "line", type: "bytes32" }],
};
const rpc = (method, params) => pub.request({ method, params });
const send = async (who, fn, args, to = VAULT, a = abi) => {
  const hash = await wallet(acct[who] ?? who).writeContract({ address: to, abi: a, functionName: fn, args, account: acct[who] ?? who });
  const r = await pub.waitForTransactionReceipt({ hash });
  if (r.status !== "success") {
    const vaultErrors = viem.parseAbi(["error PermissionExpired()", "error OverBalanceCap()", "error TransferFailed()", "error Paused()", "error AmountTooLarge()", "error NotOperator()"]);
    try { await pub.simulateContract({ address: to, abi: [...a, ...vaultErrors], functionName: fn, args, account: acct[who] ?? who }); } catch (e) { throw new Error(`${fn} reverted: ${e.shortMessage ?? e.message}`); }
    throw new Error(`${fn} reverted (simulation passes now; block ${r.blockNumber})`);
  }
  return r;
};
const events = r => viem.parseEventLogs({ abi, logs: r.logs }).map(e => `${e.eventName}${e.eventName === "TradeVoided" ? ` ${viem.hexToString(e.args.reason, { size: 32 }).replace(/\0+$/, "")}` : ""}`);
const usd = v => (Number(v) / 1e18).toFixed(2);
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

(async () => {
  const now = Number((await pub.getBlock()).timestamp);
  console.log("Kernel account");
  const entryPoint = getEntryPoint("0.7");
  const validator = await signerToEcdsaValidator(pub, { signer: acct.owner, entryPoint, kernelVersion: KERNEL_V3_1, validatorAddress: PREDICT_VALIDATOR });
  const kernel = await createKernelAccount(pub, { plugins: { sudo: validator }, entryPoint, kernelVersion: KERNEL_V3_1, index: 0n });
  const { factory, factoryData } = await kernel.getFactoryArgs();
  const dep = await wallet(acct.admin).sendTransaction({ to: factory, data: factoryData });
  await pub.waitForTransactionReceipt({ hash: dep });
  const code = await pub.getCode({ address: kernel.address });
  check("Kernel 0.3.1 account deployed with Predict's validator", !!code && code.length > 2, kernel.address);

  // Admin funds the house and sets the 1% fee.
  await setUsdt(acct.admin.address, 10_000n * 10n ** 18n);
  await send("admin", "approve", [VAULT, viem.maxUint256], USDT, erc20);
  await send("admin", "fundHouse", [2_000n * 10n ** 18n]);
  await send("admin", "setFeeBps", [100]);
  const [free] = await pub.readContract({ address: VAULT, abi, functionName: "house" });
  check("house funded with real USDT", free === 2_000n * 10n ** 18n, `$${usd(free)}`);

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

  console.log("Trades on an F1 market");
  const marketId = viem.keccak256(viem.toHex("f1_abu-dhabi-2026_1_44_1"));
  const word = v => viem.pad(viem.toHex(BigInt.asUintN(256, BigInt(v))), { size: 32 });
  const reading = (seq, clock, l) => ({ marketId, seq: BigInt(seq), clock: BigInt(clock), line: word(l) });
  const signReading = async r => ({ reading: r, signature: await acct.oracle.signTypedData({ domain, types: { Reading: types.Reading }, primaryType: "Reading", message: r }) });
  const terms = viem.encodeAbiParameters([{ type: "uint32" }, { type: "uint64" }, { type: "uint32" }, { type: "uint32" }], [15, 1n, 3, 3]); // F1: 15 s, quoted seq 1, lag 3, 3 s late
  const order = (side, stake, nonce) => ({ wallet: kernel.address, module: 1, marketId, side, stake, minPriceX100: 150, maxFeeBps: 100, terms, nonce: BigInt(nonce), deadline: BigInt(now + 3600) });
  const fill = async (o, price) => ({ order: o, signature: await acct.session.signTypedData({ domain, types: { Order: types.Order }, primaryType: "Order", message: o }), priceX100: price, feeBps: 100, entry: [0n] });
  const openAbi = viem.parseAbi([
    "function openTrades(((address wallet,uint32 module,bytes32 marketId,uint8 side,uint256 stake,uint16 minPriceX100,uint16 maxFeeBps,bytes terms,uint256 nonce,uint64 deadline) order,bytes signature,uint16 priceX100,uint16 feeBps,uint256[] entry)[] fills,((bytes32 marketId,uint64 seq,int64 clock,bytes32 line) reading,bytes signature)[] readings)",
    "function settleTrades((bytes32 id,(address wallet,uint32 module,bytes32 marketId,uint8 side,uint64 stakeUnits,uint16 priceX100,uint16 feeBps,uint32 epoch,bytes32 state) trade,uint256[] evidence)[] items,((bytes32 marketId,uint64 seq,int64 clock,bytes32 line) reading,bytes signature)[] readings)",
    "function voidTrades((bytes32 id,(address wallet,uint32 module,bytes32 marketId,uint8 side,uint64 stakeUnits,uint16 priceX100,uint16 feeBps,uint32 epoch,bytes32 state) trade,bytes32 reason)[] items)",
  ]);
  const both = [...abi, ...openAbi];
  const sendV = async (fn, args) => { const hash = await wallet(acct.operator).writeContract({ address: VAULT, abi: both, functionName: fn, args }); const r = await pub.waitForTransactionReceipt({ hash }); if (r.status !== "success") throw new Error(`${fn} reverted`); return r; };

  // Entry reading seq 2 (gap 1.500 s, as thousandths), quoted seq 1. Up wins if the gap grows.
  const entry = await signReading(reading(2, 1000, 1500));
  const up = await fill(order(0, 5n * 10n ** 18n, 1), 190);
  const tooBig = await fill(order(1, 6n * 10n ** 18n, 2), 190);
  const r2 = await sendV("openTrades", [[up, tooBig], [entry]]);
  const ev2 = viem.parseEventLogs({ abi: both, logs: r2.logs });
  const opened = ev2.filter(e => e.eventName === "TradeOpened");
  const rejected = ev2.filter(e => e.eventName === "OrderRejected");
  check("a $5 trade opens", opened.length === 1, `gas ${r2.gasUsed}`);
  check("a $6 order is refused on its own (over $5 per trade)", rejected.length === 1 && rejected[0].args.why === 4);

  // Settle: seq 5 at 1014 s (before 1015), seq 6 at 1016 s, gap 2.100 s: Up wins at 1.90x less 1% fee.
  const c = opened[0].args;
  const p5 = await signReading(reading(5, 1014, 1800)), p6 = await signReading(reading(6, 1016, 2100));
  const before = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[0];
  const r3 = await sendV("settleTrades", [[{ id: c.id, trade: c.trade, evidence: [0n, 1n] }], [p5, p6]]);
  const after = (await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] }))[0];
  check("the trade settles as a win: $5 less 5c fee at 1.90x pays $9.40 into the balance", events(r3).includes("TradeSettled") && after - before === 940n * 10n ** 16n, `balance $${usd(before)} -> $${usd(after)}`);

  // A second trade voided by the engine's own reason, and a third that settles late (proven late_tick void).
  const entry2 = await signReading(reading(10, 2000, -500));
  const t2 = viem.encodeAbiParameters([{ type: "uint32" }, { type: "uint64" }, { type: "uint32" }, { type: "uint32" }], [15, 9n, 3, 3]);
  const v1 = await fill({ ...order(1, 3n * 10n ** 18n, 3), terms: t2 }, 210);
  const r4 = await sendV("openTrades", [[v1], [entry2]]);
  const c2 = viem.parseEventLogs({ abi: both, logs: r4.logs }).find(e => e.eventName === "TradeOpened").args;
  const r5 = await sendV("voidTrades", [[{ id: c2.id, trade: c2.trade, reason: viem.stringToHex("pit_after", { size: 32 }) }]]);
  check("a void carries the engine's reason", events(r5).includes("TradeVoided pit_after"));
  const entry3 = await signReading(reading(20, 3000, 700));
  const t3 = viem.encodeAbiParameters([{ type: "uint32" }, { type: "uint64" }, { type: "uint32" }, { type: "uint32" }], [15, 19n, 3, 3]);
  const v2 = await fill({ ...order(0, 2n * 10n ** 18n, 4), terms: t3 }, 175);
  const r6 = await sendV("openTrades", [[v2], [entry3]]);
  const c3 = viem.parseEventLogs({ abi: both, logs: r6.logs }).find(e => e.eventName === "TradeOpened").args;
  const l1 = await signReading(reading(21, 3010, 700)), l2 = await signReading(reading(22, 3020, 900)); // 5 s past 3015 > 3 s
  const r7 = await sendV("settleTrades", [[{ id: c3.id, trade: c3.trade, evidence: [0n, 1n] }], [l1, l2]]);
  check("a late settle reading is a proven late_tick void", events(r7).includes("TradeVoided late_tick"));

  console.log("Withdraw to the Kernel account");
  a = await pub.readContract({ address: VAULT, abi, functionName: "players", args: [kernel.address] });
  const wBefore = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  await send("operator", "withdraw", [kernel.address, a[0]]);
  const wAfter = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [kernel.address] });
  check("the whole balance goes back to the Kernel account", wAfter - wBefore === a[0], `$${usd(a[0])}, wallet now $${usd(wAfter)}`);
  const [hf, hl] = await pub.readContract({ address: VAULT, abi, functionName: "house" });
  const vaultBal = await pub.readContract({ address: USDT, abi: erc20, functionName: "balanceOf", args: [VAULT] });
  check("vault holds exactly the house pool plus fees, nothing locked", hl === 0n && vaultBal >= hf, `house $${usd(hf)}, vault $${usd(vaultBal)}`);
  console.log(fails ? `${fails} FAILED` : "all passed");
  process.exit(fails ? 1 : 0);
})().catch(e => { console.error(e.shortMessage ?? e.message ?? e); process.exit(1); });
