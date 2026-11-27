const { expect } = require("chai");
const { ethers } = require("hardhat");
const { deploySpokeManager, deployHubValuation } = require("./helpers/diamond");
const { hubSpokeFixture, PID, HUB, S1, IDX_HUB, IDX_S1 } = require("./helpers/hubspoke");

// Full cycle between hub (real OrchestratorHub + Valuation diamond) and spoke (Manager diamond).
// Everything runs on one local chain; chain ids are logical only (hub 1, spoke 10). MockHook carries messages both
// ways: it queues requests and holds the assets, and pump() delivers them in order and calls receiveMessage.
// Precompiles are MockTrancheSystemU and MockInvestmentsV2. The spoke adapter is MockMultichainAdapter (holds and
// returns real assets; NAV is set by tests).

const WAD = ethers.WeiPerEther;

describe("E2E hub ↔ spoke (real OrchestratorHub, MockHook bridge)", () => {
  let owner, u1, u2, asset, hook, ts, orch, val, mgr, adapter, vSR, vJR;

  let pump, dep, claimDep, red, claimRed, shareOf, product, inv, cur;
  beforeEach(async () => {
    ({ cur, owner, u1, u2, asset, hook, ts, inv, orch, val, mgr, adapter, vSR, vJR, pump, dep, claimDep, red, claimRed, shareOf, product } = await hubSpokeFixture());
  });

  const progress = async () => (await val.settlementProgress(PID)).map(Number);

  // One settlement round: trigger -> deliver COLLECT -> spoke respond -> deliver response -> send FINALIZE -> deliver.
  async function settleRound(sid, spokeNav) {
    await val.trySettle(PID);
    await pump();                                   // COLLECT -> spoke
    await adapter.setNav(spokeNav);
    await mgr.respond(PID, sid);
    await pump();                                   // Response -> hub (prices fixed)
    expect((await progress())[0]).to.equal(2);      // FINALIZING
    await val.continueFinalize(PID, 10);                 // send all chunks and close the round
    await pump();                                   // FINALIZE -> spoke (CLAIMABLE)
    expect(await progress()).to.deep.equal([0, sid, 1, 1, 0, 0]);
  }

  it("runs deposit → settle → claim, then redeem → settle → claim across hub and spoke", async () => {
    // ── Round 1: deposits (plus the fixture's seed of 1 per tranche) ──
    await dep(vSR, u1, 1000n);
    await dep(vJR, u2, 500n);
    await pump(); // DEPOSIT_REQ -> hub (recorded only; funds move in the ROUTE at round close)
    expect(await val.pendingDepositAssets(PID)).to.equal(1502n);
    expect((await product()).depositHold).to.equal(1502n);

    await settleRound(1, 0n); // spoke NAV = 1502 held = pending deposits, so productNav is 0 and the price is 1.0
    expect((await product()).depositHold).to.equal(0n);                       // the close ROUTE supplies everything (single spoke at 100%)
    expect(await asset.balanceOf(await adapter.getAddress())).to.equal(1502n); // goes to the spoke adapter without passing through the hub
    expect(await asset.balanceOf(await orch.getAddress())).to.equal(await orch.hubFeeTankTotal()); // the hub holds no product assets, only the fee tank
    expect(await val.unitsOf(PID, 0)).to.equal(1001n);
    expect(await val.unitsOf(PID, 1)).to.equal(501n);

    await claimDep(vSR, u1);
    await claimDep(vJR, u2);
    expect(await shareOf(vSR, u1)).to.equal(1000n);
    expect(await shareOf(vJR, u2)).to.equal(500n);

    // ── Round 2: redeem 400 SR. No payout funds yet, so it is carried; the close withdraws 404 (1% margin) from the adapter ──
    await red(vSR, u1, 400n);
    await pump(); // REDEEM_REQ -> hub (recorded only)
    await settleRound(2, 1502n);
    expect(await val.unitsOf(PID, 0)).to.equal(1001n);
    expect((await product()).payoutAvail).to.equal(404n);
    // ── Round 3: adapter 1098 + payout funds 404 = 1502, price 1.0, redeem approved ──
    await settleRound(3, 1098n);
    expect(await val.unitsOf(PID, 0)).to.equal(601n);
    expect(await asset.balanceOf(await orch.getAddress())).to.equal(await orch.hubFeeTankTotal()); // the hub holds no product assets, only the fee tank

    const before = await asset.balanceOf(u1.address);
    await claimRed(vSR, u1);
    expect((await asset.balanceOf(u1.address)) - before).to.equal(400n);
    expect(await shareOf(vSR, u1)).to.equal(600n);
    expect((await product()).owedAssets).to.equal(0n);
  });

  it("recovers a FINALIZE chunk lost in transit with retryFinalize (spoke applies it once)", async () => {
    await cur.setFinalizeChunkSize(PID, 5); // chunk 0 = 2 seeds + 3 u1 deposits, chunk 1 = u2 deposit
    for (let i = 0; i < 3; i++) await dep(vSR, u1, i < 2 ? 300n : 400n);
    await dep(vJR, u2, 500n);
    await pump();
    await val.trySettle(PID);
    await pump();
    await adapter.setNav(1500n);
    await mgr.respond(PID, 1);
    await pump();

    await val.continueFinalize(PID, 1); // send chunk 0 and leave it undelivered (lost)
    const lost = Number(await hook.queueLength()) - 1;
    await val.retryFinalize(PID, 1n, S1, 0); // resend the same chunk
    const retried = Number(await hook.queueLength()) - 1;
    const mine = [...await mgr.userRequests(await vSR.getAddress(), u1.address, 1)];
    const seeds = [await mgr.userRequests(await vSR.getAddress(), await mgr.getAddress(), 1), await mgr.userRequests(await vJR.getAddress(), await mgr.getAddress(), 1)].map((x) => x[0]);
    // requestIds = requests made CLAIMABLE by this delivery (chunk 0 = 2 seeds + 3 u1 deposits)
    await expect(hook.deliver(retried, IDX_HUB)).to.emit(mgr, "SettleApplied").withArgs(PID, 1, 5, 0, 0, 2, [...seeds, ...mine]);
    // the original arrives late; the spoke's finApplied chunk bit makes it a no-op
    await expect(hook.deliver(lost, IDX_HUB)).to.not.emit(mgr, "SettleApplied");
    await val.continueFinalize(PID, 10);
    await pump();

    await claimDep(vSR, u1);
    await claimDep(vJR, u2);
    expect(await shareOf(vSR, u1)).to.equal(1000n); // not credited twice
    expect(await shareOf(vJR, u2)).to.equal(500n);
  });
  // If every redeem on a declared FINALIZE chain is carried, one empty chunk is sent to that chain and the round closes.
  it("closes a round with one empty FINALIZE chunk when every redeem on a declared chain is carried", async () => {
    await dep(vSR, u1, 1000n);
    await pump();
    await settleRound(1, 0n);
    await claimDep(vSR, u1);
    await red(vSR, u1, 400n); // no payout funds, so it is carried
    await pump();
    await val.trySettle(PID);
    await pump();
    await adapter.setNav(1502n);
    await mgr.respond(PID, 2);
    await pump();
    expect((await progress())[0]).to.equal(2); // FINALIZING
    expect([...(await val.finalizeChains(PID, 2))].map(Number)).to.deep.equal([Number(S1)]);
    expect((await val.finalizeChunks(PID, 2, S1)).length).to.equal(1, "one chunk planned although its only redeem is carried");
    await val.continueFinalize(PID, 10);
    expect([...(await val.finalizeChunks(PID, 2, S1))]).to.deep.equal([true]);
    await pump();
    expect(await progress()).to.deep.equal([0, 2, 1, 1, 0, 0]);
    const [pending, pendingNext] = await val.pendingCounts(PID);
    expect(pending + pendingNext).to.equal(1n, "the carried redeem waits for the next settle");
    expect((await product()).payoutAvail).to.equal(404n); // the close ROUTE withdraws next round's payout funds (400 + 1% margin)
  });
});
