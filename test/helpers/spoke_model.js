// Hub-only harness for redeem funding flows: MockOrchestrator + mocked spoke answers, plus a small JS spoke model
// (payout pool, adapter free, deposit hold, landing delay, transit delay) driven by the hub's own RouteSent / approval events.
// The model checks, every round, that the hub never approves or moves more than a pool holds and never pulls more than an adapter has.
const { expect } = require("chai");
const { ethers } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { deployHubValuation, createProductV3, asCurator, ackDeployed, b32 } = require("./diamond");

const abi = ethers.AbiCoder.defaultAbiCoder();
const PAYLOAD = "tuple(uint8,uint64,bytes32,uint256,uint8,bytes32,bytes32,uint256,uint256,bytes32[],uint256[],bytes,uint32,uint32)";
const VALS = "tuple(uint64,bytes32,uint256,uint64,uint256,tuple(bytes32,uint256,uint256,uint256,bool)[])[]";
const Z32 = "0x" + "00".repeat(32);
const a20 = (b) => ethers.getAddress(ethers.dataSlice(b, 12));
const rid = (s) => ethers.id(s);
const WAD = 10n ** 18n;

// opts: { chains: [{ id, w, vaultOnly? }], bridge: 0|1|2, min: bigint (CCCP minimum on every chain), coverageOff: bool }
async function setup(opts) {
  const signers = await ethers.getSigners();
  const owner = signers[0];
  const users = signers.slice(1, 9).map((s) => s.address);
  const orch = await (await ethers.getContractFactory("MockOrchestrator")).deploy();
  const inv = await (await ethers.getContractFactory("MockInvestmentsV2")).deploy();
  const ts = await (await ethers.getContractFactory("MockTrancheSystemU")).deploy();
  const { val } = await deployHubValuation(owner);
  await val.init(await orch.getAddress(), await inv.getAddress(), await ts.getAddress(), ethers.Wallet.createRandom().address, 4, 0);
  const rnd = () => ethers.Wallet.createRandom().address;
  const ids = opts.chains.map((c) => c.id);
  for (const c of ids) await val.setSpokeChain(c, true, b32(rnd()), b32(rnd()), ethers.id("v" + c), ethers.id("s" + c), ethers.id("m" + c), 0n);
  for (const c of ids) await val.setSpokeBridges(c, 7);
  const PID = await createProductV3(val, owner, { bridge: opts.bridge ?? 1, chains: opts.chains.map((c) => ({ chainId: c.id, weightBps: c.w, adapters: [], adapterWeights: [] })) });
  const orchAddr = await orch.getAddress();
  await helpers.impersonateAccount(orchAddr);
  await helpers.setBalance(orchAddr, ethers.parseEther("1"));
  const orchSigner = await ethers.getSigner(orchAddr);
  for (const c of ids) await ackDeployed(val, orchSigner, PID, c);
  if (opts.min) for (const c of ids) await orch.setMin(c, opts.min);
  const cur = await asCurator(val, PID, owner);
  await val.setProtocolParams(1, 0);
  if (opts.coverageOff) await cur.setRiskParams(PID, 0, 0, 0);
  const vault = {};
  for (const c of ids) vault[c] = [a20(await val.vaultOf(PID, c, 0)), a20(await val.vaultOf(PID, c, 1))]; // [SR, JR]

  const enc = (p) => abi.encode([PAYLOAD], [[
    p.kind, PID, p.requestId ?? Z32, p.settlementId ?? 0n, 0,
    b32(p.account ?? ethers.ZeroAddress), b32(p.vault ?? ethers.ZeroAddress), p.amount ?? 0n, p.aux ?? 0n,
    [], p.nums ?? [], p.data ?? "0x", p.chunkIndex ?? 0, p.chunkCount ?? 0,
  ]]);
  const asOrch = () => val.connect(orchSigner);
  const depCum = {};
  const chainOf = {}; // requestId → chain
  const dep = (chain, t, who, amount, id) => {
    depCum[chain] = (depCum[chain] ?? 0n) + amount; chainOf[rid(id)] = chain;
    return asOrch().onDepositReq(chain, enc({ kind: 1, requestId: rid(id), account: who, vault: vault[chain][t], amount }));
  };
  const red = (chain, t, who, shares, id) => {
    chainOf[rid(id)] = chain;
    return asOrch().onRedeemReq(chain, enc({ kind: 2, requestId: rid(id), account: who, vault: vault[chain][t], amount: shares }));
  };
  const att = async () => ethers.toBeHex((await val.spokeSync(PID, ids[0]))[3], 32);
  const nav = async (chain, sid, chainNav, aux = 0n, free = 0n) =>
    asOrch().onNavResponse(chain, enc({ kind: 4, requestId: await att(), settlementId: sid, amount: chainNav, aux,
      nums: [0n, 0n, depCum[chain] ?? 0n, free], data: abi.encode([VALS], [[]]), chunkIndex: 0, chunkCount: 1 }));
  const progress = async () => (await val.settlementProgress(PID)).map(Number);
  const ev = async (name, sid) => (await val.queryFilter(val.filters[name](PID, sid))).map((e) => e.args);
  const carried = async (sid) => (await ev("RedeemCarried", sid)).map((x) => x.requestId);
  const pulls = async (sid) => (await ev("BatchRouted", sid)).map((x) => [x[2], x[4]]).filter((x) => x[1] !== 0n);
  const moves = async (sid) => (await ev("PayoutMoveOrdered", sid)).map((x) => [x.fromChain, x.toChain, x.amount]);
  const approved = async (sid) => { const o = []; for (const e of await ev("RedeemsApproved", sid)) for (const it of e[2]) o.push(it[0]); return o; };
  const prov = async () => Promise.all(ids.map((c) => val.provOf(PID, c)));
  const owe = (f, t) => val.oweOf(PID, f, t);
  const counts = async () => (await val.pendingCounts(PID)).map(Number);
  // reports = { [chain]: [nav, payoutAvail, free] } — missing chain = zeros
  const settle = async (sid, reports, chunks = 50) => {
    await val.trySettle(PID);
    for (const c of ids) await nav(c, sid, ...(reports[c] ?? [0n, 0n, 0n]));
    await val.continueFinalize(PID, chunks);
    expect((await progress())[0]).to.equal(0);
  };
  const navRound = async (sid, reports) => {
    await helpers.time.increase(2);
    await val.tryUpdateNAV(PID);
    for (const c of ids) await nav(c, sid, ...(reports[c] ?? [0n, 0n, 0n]));
    expect((await progress())[0]).to.equal(0);
  };
  return { owner, users, orch, val, PID, ids, cur, vault, dep, red, nav, settle, navRound, ev, carried, pulls, moves, approved, prov, owe, counts, depCum, chainOf, progress, opts };
}

// Spoke model. Honest spokes: every ordered pull lands in full after `lag(chain, sid)` rounds, every move arrives after `transit` rounds.
// pool = payoutAvail, free = adapter withdrawable, hold = approved deposit cash waiting for the close ROUTE.
class Model {
  constructor(h, { lag = () => 1, transit = () => 1, spokeMin = 0n } = {}) {
    this.h = h; this.lag = lag; this.transit = transit; this.spokeMin = spokeMin;
    this.pool = {}; this.free = {}; this.hold = {}; this.landing = []; this.moving = [];
    for (const c of h.ids) { this.pool[c] = 0n; this.free[c] = 0n; this.hold[c] = 0n; }
    this.total = 0n;          // product assets at price 1.0 = approved deposits − approved redeem payouts (+ gain)
    this.unapproved = 0n;     // deposit cash not approved yet (sits in spoke NAV, hub subtracts it)
    this.block = 0; this.sid = 0n;
    this.viol = [];           // invariant violations (strings)
    this.pulled = 0n; this.paid = 0n; this.dust = 0;
    this.paidAt = {};         // requestId → sid
  }
  inFlight(c) { return this.landing.filter((x) => x.chain === c).reduce((s, x) => s + x.amt, 0n); }
  inTransit(c) { return this.moving.filter((x) => x.chain === c).reduce((s, x) => s + x.amt, 0n); }
  arrive(sid) {
    for (const q of [this.landing, this.moving]) for (let i = q.length - 1; i >= 0; i--) if (q[i].at <= sid) { this.pool[q[i].chain] += q[i].amt; q.splice(i, 1); }
  }
  reports() { // nav all on chain 0 (hub subtracts unapproved deposits by its own cumulative counters)
    const r = {};
    this.h.ids.forEach((c, i) => { r[c] = [i === 0 ? this.total + this.unapproved : 0n, this.pool[c], this.free[c]]; });
    return r;
  }
  async deposit(chain, t, who, amount, id) { this.unapproved += amount; return this.h.dep(chain, t, who, amount, id); }
  // run one round. kind = "settle" | "nav". mid = async fn called while COLLECTING (requests that arrive mid-round)
  async round(kind = "settle", mid) {
    const { h } = this; const sid = ++this.sid;
    this.arrive(sid);
    if (kind === "settle") await h.val.trySettle(h.PID); else { await helpers.time.increase(2); await h.val.tryUpdateNAV(h.PID); }
    if (mid) await mid();
    const rep = this.reports(); // the spoke reports at respond time — a deposit that arrived mid-round is in its NAV and its cumulative counter
    for (const c of h.ids) await h.nav(c, sid, ...rep[c]);
    if (kind === "settle") await h.val.continueFinalize(h.PID, 100);
    expect((await h.progress())[0], "round closed").to.equal(0);
    await this.apply(sid);
    return sid;
  }
  async apply(sid) {
    const { h } = this; const val = h.val;
    const from = this.block + 1; this.block = await ethers.provider.getBlockNumber();
    for (const e of await val.queryFilter(val.filters.DepositsApproved(h.PID, sid), from)) for (const it of e.args[2]) {
      const c = h.chainOf[it[0]]; this.hold[c] += it[1]; this.total += it[1]; this.unapproved -= it[1];
    }
    for (const e of await val.queryFilter(val.filters.RedeemsApproved(h.PID, sid), from)) for (const it of e.args[2]) {
      const c = h.chainOf[it[0]]; this.pool[c] -= it[2]; this.total -= it[2]; this.paid += it[2]; this.paidAt[it[0]] = sid;
      if (this.pool[c] < 0n) this.viol.push(`sid ${sid}: chain ${c} approved more than its pool holds (pool ${this.pool[c]})`);
    }
    for (const e of await val.queryFilter(val.filters.RouteSent(h.PID), from)) {
      const c = e.args[1]; const [p] = abi.decode([PAYLOAD], e.args[3]);
      const bucket = Number(p[8]); const legs = p[10]; const bridge = Number(p[4]);
      const byDest = new Map();
      for (let i = 0; i + 2 < legs.length; i += 3) {
        const [to, want, tb] = [legs[i], legs[i + 1], Number(legs[i + 2])];
        if (bucket === 3) { // adapter → this chain's payout pool
          if (this.free[c] < want) this.viol.push(`sid ${sid}: chain ${c} pull ${want} > free ${this.free[c]}`);
          this.free[c] -= want; this.pulled += want;
          this.landing.push({ at: sid + BigInt(this.lag(c, sid, want)), chain: c, amt: want });
          continue;
        }
        const src = bucket === 1 ? this.hold : this.pool;
        if (src[c] < want) this.viol.push(`sid ${sid}: chain ${c} ROUTE takes ${want} from bucket ${bucket} holding ${src[c]}`);
        const amt = want < src[c] ? want : src[c];
        src[c] -= amt;
        if (to === c) { (tb === 2 ? this.pool : this.free)[c] += amt; continue; }
        if (bridge === 0) this.viol.push(`sid ${sid}: cross-chain leg ${c}→${to} on a product without a bridge`);
        const d = byDest.get(to) ?? { total: 0n, pay: 0n }; d.total += amt; if (tb === 2) d.pay += amt; byDest.set(to, d);
      }
      for (const [to, d] of byDest) { // one transfer per destination (spoke merges legs)
        if (bridge === 2 && d.total < this.spokeMin) { // CCCP below the minimum: kept at the source, same buckets
          this.pool[c] += d.pay; this.free[c] += d.total - d.pay;
          if (d.pay > 0n) this.viol.push(`sid ${sid}: payout move ${c}→${to} of ${d.pay} is below the CCCP minimum and stayed at the source`);
          continue;
        }
        if (d.pay > 0n && d.pay < 10n) this.dust++;
        if (d.pay > 0n) this.moving.push({ at: sid + BigInt(this.transit(c, to, sid)), chain: to, amt: d.pay });
        this.free[to] += d.total - d.pay;
      }
    }
  }
  // ledger vs cash: Σ provOf must not exceed pool + landing + transit (honest spokes). Returns [ledger, cash].
  async ledger() {
    const p = await this.h.prov();
    const led = p.reduce((s, x) => s + x, 0n);
    let cash = 0n; for (const c of this.h.ids) cash += this.pool[c] + this.inFlight(c) + this.inTransit(c);
    return [led, cash, p];
  }
}

module.exports = { setup, Model, rid, WAD, abi, PAYLOAD };
