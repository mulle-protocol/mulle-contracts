const { expect } = require("chai");
const { ethers, network } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { deployHubValuation, createProductV3, asCurator, ackDeployed, b32 } = require("./helpers/diamond");
const a20 = (b) => ethers.getAddress(ethers.dataSlice(b, 12)); // bytes32 (EVM) -> address

// Hub round capacity: per-chain FINALIZE chunk caps (20, Solana 10), the 600-request round cap, coverage holds marked
// in place (HELD_BIT), and the settle round close split across continueFinalize calls.
// The pallet precompiles and the Orchestrator are mocks; the test impersonates the Orchestrator to deliver requests and
// NAV responses. Amounts are unitless integers (NAV is set so prices stay at 1.0).

const abi = ethers.AbiCoder.defaultAbiCoder();
const PAYLOAD = "tuple(uint8,uint64,bytes32,uint256,uint8,bytes32,bytes32,uint256,uint256,bytes32[],uint256[],bytes,uint32,uint32)";
const VALS = "tuple(uint64,bytes32,uint256,uint64,uint256,tuple(bytes32,uint256,uint256,uint256,bool)[])[]";
const Z32 = "0x" + "00".repeat(32);
const S1 = 10n, S2 = 20n;
const BLOCK_GAS_60M = "0x3938700"; // hub block gas limit; txs are checked against the 50M tx gas limit
let PID;

function encPayload(p) {
  return abi.encode([PAYLOAD], [[
    p.kind, PID, p.requestId ?? Z32, p.settlementId ?? 0n, 0,
    b32(p.account ?? ethers.ZeroAddress), b32(p.vault ?? ethers.ZeroAddress), p.amount ?? 0n, p.aux ?? 0n,
    (p.addrs ?? []).map(b32), p.nums ?? [], p.data ?? "0x", p.chunkIndex ?? 0, p.chunkCount ?? 0,
  ]]);
}
const rid = (s) => ethers.id(s);

describe("hub round capacity and staged close", () => {
  let owner, val, orch, orchSigner, cur;
  const vault = {};
  const users = [];
  const depCum = {};

  beforeEach(async () => {
    for (const k of Object.keys(depCum)) delete depCum[k];
    const signers = await ethers.getSigners();
    owner = signers[0];
    users.splice(0, users.length, ...signers.slice(1, 9).map((s) => s.address));
    orch = await (await ethers.getContractFactory("MockOrchestrator")).deploy();
    const inv = await (await ethers.getContractFactory("MockInvestmentsV2")).deploy();
    const ts = await (await ethers.getContractFactory("MockTrancheSystemU")).deploy();
    ({ val } = await deployHubValuation(owner));
    await val.init(await orch.getAddress(), await inv.getAddress(), await ts.getAddress(), ethers.Wallet.createRandom().address, 4, 0);
    // two spokes (fake Manager and hashes; vault addresses are the hub's predictions), no hub capital: S1 60%, S2 40%
    const rnd = () => ethers.Wallet.createRandom().address;
    for (const c of [S1, S2]) await val.setSpokeChain(c, true, b32(rnd()), b32(rnd()), ethers.id("v" + c), ethers.id("s" + c), ethers.id("m" + c), 0n);
    for (const c of [S1, S2]) await val.setSpokeBridges(c, 6);
    PID = await createProductV3(val, owner, { chains: [
      { chainId: S1, weightBps: 6000, adapters: [], adapterWeights: [] },
      { chainId: S2, weightBps: 4000, adapters: [], adapterWeights: [] },
    ] });
    const orchAddr = await orch.getAddress();
    await helpers.impersonateAccount(orchAddr);
    await helpers.setBalance(orchAddr, ethers.parseEther("1000")); // each tx needs a balance covering its gas limit
    orchSigner = await ethers.getSigner(orchAddr);
    for (const c of [S1, S2]) await ackDeployed(val, orchSigner, PID, c);
    cur = await asCurator(val, PID, owner);
    vault.SR1 = a20(await val.vaultOf(PID, S1, 0)); vault.JR1 = a20(await val.vaultOf(PID, S1, 1));
    vault.SR2 = a20(await val.vaultOf(PID, S2, 0));
    await val.setProtocolParams(1, 0); // 1 second NAV round interval so tests can open rounds back to back
  });

  const asOrch = () => val.connect(orchSigner);
  // a chain that sends a deposit request has already taken the deposit into its NAV; RESPONSE reports this total
  const dep = (chain, v, who, amount, id) => {
    depCum[chain] = (depCum[chain] ?? 0n) + amount;
    return asOrch().onDepositReq(chain, encPayload({ kind: 1, requestId: rid(id), account: who, vault: v, amount }));
  };
  const red = (chain, v, who, shares, id) =>
    asOrch().onRedeemReq(chain, encPayload({ kind: 2, requestId: rid(id), account: who, vault: v, amount: shares }));
  const att = async () => ethers.toBeHex((await val.spokeSync(PID, S1))[3], 32);
  // single-chunk kind 4: nums = [moves sent, moves received, deposit total, adapter withdrawable]
  const nav = async (chain, sid, chainNav, opts = {}) =>
    asOrch().onNavResponse(chain, encPayload({ kind: 4, requestId: await att(), settlementId: sid, amount: chainNav,
      nums: [0n, 0n, depCum[chain] ?? 0n, 0n], data: abi.encode([VALS], [[]]), chunkIndex: 0, chunkCount: 1 }), opts);
  const counts = async () => (await val.pendingCounts(PID)).map(Number);
  const phase = async () => Number((await val.settlementProgress(PID))[0]);

  it("promotes at most finalizeChunkSize x MAX_CHUNKS (20) requests per chain into the next round", async () => {
    await cur.setFinalizeChunkSize(PID, 5);
    await dep(S1, vault.SR1, users[0], 10n, "first");
    await val.trySettle(PID); // later arrivals go to the next-round queue
    for (let i = 0; i < 105; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "late" + i);
    expect(await counts()).to.deep.equal([1, 105]);
    await nav(S1, 1n, 6n);
    await nav(S2, 1n, 4n);
    await val.continueFinalize(PID, 10, { gasLimit: 30_000_000 });
    expect(await counts()).to.deep.equal([100, 5]); // 5 x 20 = 100 per chain; the other 5 wait for the next close
    expect(await val.pendingDepositAssets(PID)).to.equal(1000n);
  });

  it("caps a round at 600 requests across chains on arrival", async () => {
    await cur.setFinalizeChunkSize(PID, 30); // 30 x 20 = 600 per chain
    for (let i = 0; i < 400; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "a" + i);
    for (let i = 0; i < 201; i++) await dep(S2, vault.SR2, users[i % 8], 10n, "b" + i);
    expect(await counts()).to.deep.equal([600, 1]); // the total is full, so S2 waits although its own cap has room
    expect(await val.pendingDepositAssets(PID)).to.equal(6000n);
  });

  it("caps a Solana chain at 10 FINALIZE chunks while other chains take 20", async () => {
    await val.setSpokeVm(S2, 1);
    await cur.setFinalizeChunkSize(PID, 5); // S1 100, S2 (Solana) 50
    for (let i = 0; i < 51; i++) await dep(S2, vault.SR2, users[i % 8], 10n, "s" + i);
    expect(await counts()).to.deep.equal([50, 1]);
  });

  it("approves 600 requests in one round: the last response fits a relayer tx and the close spans several calls", async () => {
    await network.provider.send("evm_setBlockGasLimit", [BLOCK_GAS_60M]);
    await cur.setFinalizeChunkSize(PID, 30);
    for (let i = 0; i < 400; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "a" + i);
    for (let i = 0; i < 200; i++) await dep(S2, vault.SR2, users[i % 8], 10n, "b" + i);
    await val.trySettle(PID);
    for (let i = 0; i < 650; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "n" + i); // arrive during the settle
    expect(await counts()).to.deep.equal([600, 650]);
    await nav(S1, 1n, 4000n);
    // last response: price finalization, redeem funding and chunk planning (14 + 7 chunks). A relayer sends
    // estimate x 1.5 capped at 50M, so it must stay under 33M
    const resp = (await (await nav(S2, 1n, 2000n)).wait()).gasUsed;
    expect(resp).to.be.lt(33_000_000n);
    let calls = 0, max = 0n, closing = 0;
    while ((await phase()) !== 0) {
      const rc = await (await val.continueFinalize(PID, 3, { gasLimit: 50_000_000 })).wait();
      if (rc.gasUsed > max) max = rc.gasUsed;
      closing += rc.logs.filter((l) => { try { return val.interface.parseLog(l)?.name === "RoundClosing"; } catch { return false; } }).length;
      calls++;
    }
    expect(calls).to.be.gt(8); // 21 chunks at 3 per call, then the staged close
    expect(closing).to.be.gt(0);
    expect(max).to.be.lt(40_000_000n);
    expect(await val.unitsOf(PID, 0)).to.equal(6000n); // all 600 approved
    // after clearing the 600 approved entries, the next round is filled up to 600 over several calls
    expect(await counts()).to.deep.equal([600, 50]);
    expect(await val.pendingDepositAssets(PID)).to.equal(6000n);
  });

  it("holds 600 JR redeems for coverage in a last response that still fits a relayer tx (no new storage slot per hold)", async () => {
    await network.provider.send("evm_setBlockGasLimit", [BLOCK_GAS_60M]);
    await cur.setFinalizeChunkSize(PID, 30);
    await dep(S1, vault.SR1, users[0], 20000n, "sr");
    for (let i = 0; i < 599; i++) await dep(S1, vault.JR1, users[1 + (i % 7)], 2n, "j" + i); // JR 1,198 / SR 20,000 = 6% < 7.5% minimum
    await val.trySettle(PID);
    await nav(S1, 1n, 21198n);
    await nav(S2, 1n, 0n);
    while ((await phase()) !== 0) await val.continueFinalize(PID, 3, { gasLimit: 50_000_000 });
    for (let i = 0; i < 600; i++) await red(S1, vault.JR1, users[1 + (i % 7)], 1n, "r" + i);
    await val.trySettle(PID);
    await nav(S1, 2n, 21198n);
    const rc = await (await nav(S2, 2n, 0n, { gasLimit: 50_000_000 })).wait(); // all 600 redeems held for coverage, plus chunk planning
    const held = rc.logs.filter((l) => { try { return val.interface.parseLog(l)?.name === "RedeemHeldForCoverage"; } catch { return false; } }).length;
    expect(held).to.equal(600);
    expect(await val.carriedCount(PID)).to.equal(600n);
    expect(rc.gasUsed).to.be.lt(33_000_000n);
  });

  it("keeps scanning where the last close call stopped, so a full chain's skipped requests are not counted twice", async () => {
    await network.provider.send("evm_setBlockGasLimit", [BLOCK_GAS_60M]);
    // 200 per chain, 200 skips per close, 199 or 200 moves per call. Call 1 moves 199 from S1. Call 2 moves 1 from S1,
    // skips 150 from S1 and moves 199 from S2 (leaving holes). Call 3 moves the 200th from S2. Rescanning from head would
    // count the 150 skips plus 199 holes (> 200) and push that last request to the next round.
    await dep(S1, vault.SR1, users[0], 10n, "first");
    await val.trySettle(PID);
    for (let i = 0; i < 350; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "c" + i);
    for (let i = 0; i < 250; i++) await dep(S2, vault.SR2, users[i % 8], 10n, "e" + i);
    await nav(S1, 1n, 3510n);
    await nav(S2, 1n, 2500n);
    const [, , , , fs, ft] = await val.settlementProgress(PID);
    await val.continueFinalize(PID, ft - fs, { gasLimit: 50_000_000 }); // exactly the chunks left; a call that uses all of them does not close
    // the emergency close after every chunk is sent has nothing to defer: it only starts the close (199 from S1, continues)
    await expect(val.forceCloseFinalize(PID, { gasLimit: 50_000_000 })).to.emit(val, "RoundClosing").and.not.to.emit(val, "FinalizeForceClosed");
    await expect(val.continueFinalize(PID, 1, { gasLimit: 50_000_000 })).to.emit(val, "RoundClosing");
    while ((await phase()) !== 0) await val.continueFinalize(PID, 1, { gasLimit: 50_000_000 });
    // same as a close in one call: S1 200 + S2 200, with S1 150 and S2 50 left
    expect(await counts()).to.deep.equal([400, 200]);
    expect(await val.pendingDepositAssets(PID)).to.equal(4000n);
  });

  it("promotes a Solana chain only up to 10 chunks while the other chain takes 20", async () => {
    await val.setSpokeVm(S2, 1);
    await cur.setFinalizeChunkSize(PID, 5); // S1 100, S2 (Solana) 50
    await dep(S1, vault.SR1, users[0], 10n, "first");
    await val.trySettle(PID);
    for (let i = 0; i < 60; i++) await dep(S2, vault.SR2, users[i % 8], 10n, "s" + i);
    for (let i = 0; i < 10; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "e" + i);
    await nav(S1, 1n, 110n);
    await nav(S2, 1n, 600n);
    while ((await phase()) !== 0) await val.continueFinalize(PID, 10, { gasLimit: 30_000_000 });
    expect(await counts()).to.deep.equal([60, 10]); // S2 50 + S1 10; 10 from S2 wait for the next round
  });

  it("moves at most NAV_CLOSE_MOVES (50) next-round requests when a NAV round closes", async () => {
    await cur.setFinalizeChunkSize(PID, 5);
    await dep(S1, vault.SR1, users[0], 10n, "first");
    await val.tryUpdateNAV(PID);
    for (let i = 0; i < 120; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "x" + i);
    expect(await counts()).to.deep.equal([1, 120]);
    await nav(S1, 1n, 1210n);
    await nav(S2, 1n, 0n); // the last response closes the NAV round in the relayer tx
    expect(await phase()).to.equal(0);
    expect(await counts()).to.deep.equal([51, 70]);
  });

  it("refuses chunk sizes below the floor or that would push already queued requests past MAX_CHUNKS", async () => {
    for (let i = 0; i < 105; i++) await dep(S1, vault.SR1, users[i % 8], 10n, "q" + i);
    await expect(cur.setFinalizeChunkSize(PID, 4)).to.be.revertedWithCustomError(val, "BadChunkSize").withArgs(4);
    await expect(cur.setFinalizeChunkSize(PID, 5)).to.be.revertedWithCustomError(val, "ChunkSizeTooSmall"); // 5 x 20 = 100 < 105
    await cur.setFinalizeChunkSize(PID, 6); // 120
    await val.trySettle(PID);
    await expect(cur.setFinalizeChunkSize(PID, 6)).to.be.revertedWithCustomError(val, "AlreadySettling");
  });

  it("takes any chunk size from 5 to 30 whatever the chain count, but at most 20 with a Solana chain", async () => {
    await expect(cur.setFinalizeChunkSize(PID, 30)).to.emit(val, "FinalizeChunkSizeSet"); // 2 chains x 30
    await expect(cur.setFinalizeChunkSize(PID, 31)).to.be.revertedWithCustomError(val, "BadChunkSize").withArgs(31);
    await val.setSpokeVm(S2, 1);
    await expect(cur.setFinalizeChunkSize(PID, 21)).to.be.revertedWithCustomError(val, "BadChunkSize").withArgs(21);
    await expect(cur.setFinalizeChunkSize(PID, 20)).to.emit(val, "FinalizeChunkSizeSet");
  });

  it("creates products of up to 6 chains with the default chunk and refuses 7 chains (TooManyChains)", async () => {
    const ids = [1n, 2n, 3n, 4n, 5n, 6n, 7n].map((i) => 100n + i);
    const rnd = () => ethers.Wallet.createRandom().address;
    for (const c of ids) {
      await val.setSpokeChain(c, true, b32(rnd()), b32(rnd()), ethers.id("v" + c), ethers.id("s" + c), ethers.id("m" + c), 0n);
      await val.setSpokeBridges(c, 6);
    }
    const chains = (n) => ids.slice(0, n).map((c, i) => ({ chainId: c, weightBps: i === 0 ? 10000 : 0, adapters: [], adapterWeights: [] }));
    const pid = await createProductV3(val, owner, { chains: chains(6) });
    expect(await val.finalizeChunkSize(pid)).to.equal(10);
    await expect(createProductV3(val, owner, { chains: chains(7) })).to.be.revertedWithCustomError(val, "TooManyChains").withArgs(7);
  });
});
