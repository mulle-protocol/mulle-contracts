const { expect } = require("chai");
const { ethers, artifacts } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { hubSpokeFixture, PID, IDX_HUB, S1 } = require("./helpers/hubspoke");

// Owner refund: returns a request carried by a settle instead of approving it (ChainAdminFacet.refundRequest -> spoke REQUEST_REFUND -> claimRefund).
describe("owner refund of carried requests", () => {
  let f;
  beforeEach(async () => {
    f = await hubSpokeFixture();
    for (const u of [f.u1, f.u2]) await f.asset.mint(u.address, 1_000_000n);
  });

  async function settle(sid, spokeNav) {
    await f.val.trySettle(PID);
    await f.pump();
    await f.adapter.setNav(spokeNav);
    await f.mgr.respond(PID, sid);
    await f.pump();
    await f.val.continueFinalize(PID, 50);
    await f.pump();
  }
  const reqIdOf = async (tx) => {
    const r = await (await tx).wait();
    for (const l of r.logs) {
      try { const e = f.mgr.interface.parseLog(l); if (e && (e.name === "DepositRequested" || e.name === "RedeemRequested")) return e.args.requestId; } catch {}
    }
    throw new Error("no request id");
  };
  const pendingN = async () => (await f.val.pendingCounts(PID))[0];

  // Round 1: SR 1000 (u1) + JR 500 (u2) approved. Round 2: assets 600 -> JR wiped out, JR price at the floor -> the JR deposit is carried.
  async function carriedJrDeposit() {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.dep(f.vJR, f.u2, 500n);
    await f.pump();
    await settle(1, 0n);
    await f.claimDep(f.vSR, f.u1);
    await f.claimDep(f.vJR, f.u2);
    const id = await reqIdOf(f.dep(f.vJR, f.u2, 300n));
    await f.pump();
    await settle(2, 600n);
    return id;
  }

  it("refunds a carried deposit: cash back to the controller, books and NAV consistent", async () => {
    const id = await carriedJrDeposit();
    expect(await f.val.carriedCount(PID)).to.equal(0n); // _promoteNext sets it back to REQ_OPEN (only the carried mark stays)
    expect(await pendingN()).to.equal(1n);
    expect(await f.val.pendingDepositAssets(PID)).to.equal(300n);
    const before = await f.product();

    await expect(f.val.refundRequest(PID, id)).to.emit(f.val, "RequestRefunded")
      .and.to.emit(f.inv, "RefundRecorded").withArgs(PID, id); // the pallet request record is closed in the same tx
    expect(await f.inv.refundedOf(id)).to.equal(true);
    expect(await pendingN()).to.equal(0n);
    expect(await f.val.pendingDepositAssets(PID)).to.equal(0n);
    await f.pump();

    const mid = await f.product();
    expect(mid.depositHold).to.equal(before.depositHold - 300n);
    expect(mid.refundOwed).to.equal(before.refundOwed + 300n);
    expect(mid.owedAssets).to.equal(before.owedAssets);       // payout funds unchanged: refund cash is kept apart
    expect(mid.payoutReserve).to.equal(before.payoutReserve);
    expect(await f.mgr.pendingDepositRequest(await f.vJR.getAddress(), f.u2.address)).to.equal(0n);

    const bal = await f.asset.balanceOf(f.u2.address);
    await expect(f.mgr.connect(f.u1).claimRefund(id, f.u1.address)).to.be.revertedWithCustomError(f.mgr, "NotController");
    await f.mgr.connect(f.u2).claimRefund(id, f.u2.address);
    expect(await f.asset.balanceOf(f.u2.address)).to.equal(bal + 300n);
    const after = await f.product();
    expect(after.refundOwed).to.equal(before.refundOwed);
    expect(after.owedAssets).to.equal(before.owedAssets);
    expect(after.payoutReserve).to.equal(before.payoutReserve);
    expect(after.poolCash).to.equal(before.poolCash - 300n);
    await expect(f.mgr.connect(f.u2).claimRefund(id, f.u2.address)).to.be.revertedWithCustomError(f.mgr, "NothingClaimable");

    // Next settle: assets recover to 1502 -> SR 1001, JR 501; the refunded 300 is not in NAV
    await settle(3, 1502n);
    const nav = (await f.val.lastPriceOf(PID, 0)) * (await f.val.unitsOf(PID, 0)) / ethers.WeiPerEther
      + (await f.val.lastPriceOf(PID, 1)) * (await f.val.unitsOf(PID, 1)) / ethers.WeiPerEther;
    expect(nav).to.be.closeTo(1502n, 2n);
  });

  it("refunds a coverage-held JR redeem: escrowed shares back to the controller", async () => {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.dep(f.vJR, f.u2, 100n);
    await f.pump();
    await settle(1, 0n);
    await f.claimDep(f.vSR, f.u1);
    await f.claimDep(f.vJR, f.u2);
    const id = await reqIdOf(f.red(f.vJR, f.u2, 60n)); // JR 101-60 = 41 < SR 1001 x 7.5% -> held for coverage
    await f.pump();
    await settle(2, 1102n);
    expect(await pendingN()).to.equal(1n);
    expect(await f.shareOf(f.vJR, f.u2)).to.equal(40n);

    await f.val.refundRequest(PID, id);
    await f.pump();
    expect(await f.mgr.pendingRedeemRequest(await f.vJR.getAddress(), f.u2.address)).to.equal(0n);
    await f.mgr.connect(f.u2).claimRefund(id, f.u2.address);
    expect(await f.shareOf(f.vJR, f.u2)).to.equal(100n);
    await settle(3, 1102n); // next round is normal
  });

  it("refuses fresh requests, unknown ids, non-owners and mid-round calls", async () => {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.pump();
    await settle(1, 0n);
    const fresh = await reqIdOf(f.dep(f.vJR, f.u1, 50n));
    await f.pump();
    await expect(f.val.refundRequest(PID, fresh)).to.be.revertedWithCustomError(f.val, "NotRefundable");
    await expect(f.val.refundRequest(PID, ethers.ZeroHash)).to.be.revertedWithCustomError(f.val, "NotRefundable");
    await expect(f.val.connect(f.u1).refundRequest(PID, fresh)).to.be.revertedWithCustomError(f.val, "NotOwner");
    await f.val.trySettle(PID);
    await expect(f.val.refundRequest(PID, fresh)).to.be.revertedWithCustomError(f.val, "WrongPhase");
  });

  // Lowers the spoke's deposit hold directly: reproduces books that no normal path produces (finds the Product slot by its value)
  async function setDepositHold(value) {
    const addr = await f.mgr.getAddress();
    const want = (await f.product()).depositHold;
    const SLOT = 0x7ed8b7fe357e70c8846e4383607beb1b9efb725d0b26aa3b6551ae142dd0c700n;
    for (let k = 0n; k < 40n; k++) {
      const base = BigInt(ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(["uint64", "uint256"], [PID, SLOT + k])));
      for (let o = 0n; o < 80n; o++) {
        const v = BigInt(await ethers.provider.getStorage(addr, base + o));
        if (v !== want) continue;
        await helpers.setStorageAt(addr, base + o, value);
        if ((await f.product()).depositHold === value) return base;
        await helpers.setStorageAt(addr, base + o, v);
      }
    }
    throw new Error("depositHold slot not found");
  }

  it("applies a refund even when the deposit hold is short: pays what is held and reports the shortfall", async () => {
    const id = await carriedJrDeposit();
    const before = await f.product();
    await setDepositHold(before.depositHold - 100n);
    await f.val.refundRequest(PID, id);
    const from = await ethers.provider.getBlockNumber();
    await f.pump(); // Previously the spoke delivery reverted here on underflow, and a resend reverted the same way, so the request stayed PENDING
    const short = await f.mgr.queryFilter(f.mgr.filters.RefundShort(id), from);
    expect(short.length).to.equal(1);
    expect(short[0].args.shortfall).to.equal(100n);
    expect(short[0].args.depositShort).to.equal(0n);
    const refundable = await f.mgr.queryFilter(f.mgr.filters.RequestRefundable(id), from);
    expect(refundable[0].args.amount).to.equal(200n);
    const mid = await f.product();
    expect(mid.depositHold).to.equal(0n);
    expect(mid.refundOwed).to.equal(before.refundOwed + 200n);
    const bal = await f.asset.balanceOf(f.u2.address);
    await f.mgr.connect(f.u2).claimRefund(id, f.u2.address);
    expect(await f.asset.balanceOf(f.u2.address)).to.equal(bal + 200n);
    expect((await f.product()).refundOwed).to.equal(before.refundOwed);

    // The deposit total drops by the whole request (300) and 100 stays in product cash -> hub NAV rises by 100 at the next settle
    // (with the same adapter NAV a full refund gives 1502, see "refunds a carried deposit")
    await settle(3, 1502n);
    const nav = (await f.val.lastPriceOf(PID, 0)) * (await f.val.unitsOf(PID, 0)) / ethers.WeiPerEther
      + (await f.val.lastPriceOf(PID, 1)) * (await f.val.unitsOf(PID, 1)) / ethers.WeiPerEther;
    expect(nav).to.be.closeTo(1602n, 2n);
  });

  it("closes a refund the empty deposit hold cannot pay without a zero transfer", async () => {
    const id = await carriedJrDeposit();
    await setDepositHold(0n);
    await f.val.refundRequest(PID, id);
    const from = await ethers.provider.getBlockNumber();
    await f.pump();
    expect((await f.mgr.queryFilter(f.mgr.filters.RefundShort(id), from))[0].args.shortfall).to.equal(300n);
    expect((await f.mgr.queryFilter(f.mgr.filters.RequestRefundable(id), from))[0].args.amount).to.equal(0n);
    const bal = await f.asset.balanceOf(f.u2.address);
    await expect(f.mgr.connect(f.u2).claimRefund(id, f.u2.address)).to.emit(f.mgr, "RefundClaimed")
      .and.not.to.emit(f.asset, "Transfer");
    expect(await f.asset.balanceOf(f.u2.address)).to.equal(bal);
    await expect(f.mgr.connect(f.u2).claimRefund(id, f.u2.address)).to.be.revertedWithCustomError(f.mgr, "NothingClaimable");
  });

  it("reports a ROUTE that finds the deposit hold short (RouteShort)", async () => {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.dep(f.vJR, f.u2, 500n);
    await f.pump();
    await f.val.trySettle(PID);
    await f.pump();
    await f.adapter.setNav(0n);
    await f.mgr.respond(PID, 1);
    await f.pump();
    await f.val.continueFinalize(PID, 50); // the close ROUTE (sending approved deposits out of the hold) is now queued
    const hold = (await f.product()).depositHold;
    await setDepositHold(hold - 100n);
    const from = await ethers.provider.getBlockNumber();
    await f.pump();
    const ev = await f.mgr.queryFilter(f.mgr.filters.RouteShort(PID), from);
    expect(ev.length).to.equal(1);
    expect(ev[0].args.taken).to.equal(hold - 100n);
    expect(ev[0].args.wanted - ev[0].args.taken).to.equal(100n);
  });

  it("ignores a redelivered refund", async () => {
    const id = await carriedJrDeposit();
    await f.val.refundRequest(PID, id);
    await f.pump();
    const n = Number(await f.hook.queueLength());
    const q = await f.hook.queue(n - 1);
    const hookAddr = await f.hook.getAddress();
    await helpers.impersonateAccount(hookAddr);
    await helpers.setBalance(hookAddr, 10n ** 18n);
    const hs = await ethers.getSigner(hookAddr);
    const sender = ethers.AbiCoder.defaultAbiCoder().decode(["tuple(address,address,address,uint256,bytes)"], q.variants)[0][0];
    const before = await f.product();
    await f.mgr.connect(hs).receiveMessage(IDX_HUB, sender, await f.asset.getAddress(), 0n, q.variants);
    expect((await f.product()).depositHold).to.equal(before.depositHold);
    expect((await f.product()).refundOwed).to.equal(before.refundOwed);
  });

  it("resends a refund whose delivery was lost; the spoke applies it once", async () => {
    const id = await carriedJrDeposit();
    await expect(f.val.retryRefund(PID, id)).to.be.revertedWithCustomError(f.val, "NotRefundable");
    await f.val.refundRequest(PID, id);
    await expect(f.val.retryRefund(PID, id)).to.emit(f.val, "RefundResent"); // a second message, as if the first delivery was lost
    await expect(f.val.connect(f.u1).retryRefund(PID, id)).to.be.revertedWithCustomError(f.val, "NotOwner");
    const before = await f.product();
    await f.pump();
    const after = await f.product();
    expect(after.depositHold).to.equal(before.depositHold - 300n); // applied once
    expect(after.refundOwed).to.equal(before.refundOwed + 300n);
  });

  it("refuses to refund a seed request (controller = spoke Manager)", async () => {
    await f.pump(); // the seed request reaches the hub
    await f.val.trySettle(PID); await f.pump(); await f.adapter.setNav(0n);
    await f.mgr.respond(PID, 1); await f.pump();
    await f.val.forceCloseFinalize(PID); // the seed is carried
    const [seedJr] = await f.mgr.userRequests(await f.vJR.getAddress(), await f.mgr.getAddress(), 1);
    await f.val.retryFinalize(PID, 1, 10n, 0); await f.pump();
    await settle(2, 0n); // carried once more, carried = 1
    await expect(f.val.refundRequest(PID, seedJr)).to.be.revertedWithCustomError(f.val, "NotRefundable");
  });

  it("refunds an SR deposit carried while SR is below target (#27)", async () => {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.dep(f.vJR, f.u2, 500n);
    await f.pump();
    await settle(1, 0n);
    await f.claimDep(f.vSR, f.u1);
    await f.claimDep(f.vJR, f.u2);
    const id = await reqIdOf(f.dep(f.vSR, f.u2, 600n));
    await f.pump();
    await settle(2, 600n); // JR 0, SR 600 < target -> the SR deposit is not approved and is carried
    expect(await f.val.unitsOf(PID, 0)).to.equal(1001n);

    await f.val.refundRequest(PID, id);
    await f.pump();
    expect((await f.product()).refundOwed).to.equal(600n);
    const bal = await f.asset.balanceOf(f.u2.address);
    await f.mgr.connect(f.u2).claimRefund(id, f.u2.address);
    expect(await f.asset.balanceOf(f.u2.address)).to.equal(bal + 600n);
    expect(await f.shareOf(f.vSR, f.u2)).to.equal(0n);
    await settle(3, 1502n); // recovery round: normal, without the refunded 600
    expect(await f.val.unitsOf(PID, 0)).to.equal(1001n);
  });

  it("refunds a redeem carried for want of payout funds: escrowed shares back", async () => {
    await f.dep(f.vSR, f.u1, 1000n);
    await f.pump();
    await settle(1, 0n);
    await f.claimDep(f.vSR, f.u1);
    const id = await reqIdOf(f.red(f.vSR, f.u1, 300n));
    await f.pump();
    await settle(2, 1001n); // no payout funds on this chain -> carried, and the close ROUTE pulls funds
    expect(await pendingN()).to.equal(1n);
    expect(await f.shareOf(f.vSR, f.u1)).to.equal(700n);

    await f.val.refundRequest(PID, id);
    await f.pump();
    expect(await f.mgr.pendingRedeemRequest(await f.vSR.getAddress(), f.u1.address)).to.equal(0n);
    await f.mgr.connect(f.u1).claimRefund(id, f.u1.address);
    expect(await f.shareOf(f.vSR, f.u1)).to.equal(1000n);
    await settle(3, 1001n); // the pulled funds stay with this chain; next round is normal
    expect(await pendingN()).to.equal(0n);
  });

  it("lets an operator of the controller claim the refund to another receiver", async () => {
    const id = await carriedJrDeposit();
    await f.val.refundRequest(PID, id);
    await f.pump();
    await expect(f.mgr.connect(f.u1).claimRefund(id, f.u1.address)).to.be.revertedWithCustomError(f.mgr, "NotController");
    await f.vJR.connect(f.u2).setOperator(f.u1.address, true);
    const bal = await f.asset.balanceOf(f.owner.address);
    await expect(f.mgr.connect(f.u1).claimRefund(id, f.owner.address)).to.emit(f.mgr, "RefundClaimed");
    expect(await f.asset.balanceOf(f.owner.address)).to.equal(bal + 300n);
    await expect(f.mgr.connect(f.u1).claimRefund(id, ethers.ZeroAddress)).to.be.revertedWithCustomError(f.mgr, "NothingClaimable");
  });

  it("keeps refund cash out of the redeem payout: redeemers claiming first cannot take it", async () => {
    // An approved redeem (u1, awaiting payout) and a refund (u2) on the same spoke: the refund stays even if the redeem is claimed first
    await f.dep(f.vSR, f.u1, 1000n);
    await f.dep(f.vJR, f.u2, 500n);
    await f.pump();
    await settle(1, 0n);
    await f.claimDep(f.vSR, f.u1);
    await f.claimDep(f.vJR, f.u2);
    await f.red(f.vSR, f.u1, 100n);
    await f.pump();
    await settle(2, 1501n); // no payout funds -> the redeem is carried and the ROUTE pulls funds
    await settle(3, 1501n - 100n); // the redeem is approved from the pulled funds; u1 has not claimed yet
    expect(await f.vSR.claimableRedeemRequest(0, f.u1.address)).to.be.greaterThan(0n);
    const id = await reqIdOf(f.dep(f.vJR, f.u2, 300n));
    await f.pump();
    await settle(4, 500n); // JR wiped out -> JR price at the floor -> the JR deposit is carried
    await f.val.refundRequest(PID, id);
    await f.pump();
    const p = await f.product();
    expect(p.refundOwed).to.equal(300n);
    expect(p.payoutReserve).to.be.lessThanOrEqual(p.owedAssets); // the 300 refund does not inflate the payout funds
    const before = await f.asset.balanceOf(f.u1.address);
    await f.claimRed(f.vSR, f.u1);
    const got = (await f.asset.balanceOf(f.u1.address)) - before;
    expect(got).to.be.greaterThan(0n);
    expect((await f.product()).payoutReserve).to.equal(p.payoutReserve - got);
    expect((await f.product()).refundOwed).to.equal(300n);
    const bal = await f.asset.balanceOf(f.u2.address);
    await f.mgr.connect(f.u2).claimRefund(id, f.u2.address);
    expect(await f.asset.balanceOf(f.u2.address)).to.equal(bal + 300n);
    expect((await f.product()).refundOwed).to.equal(0n);
  });

  it("reverts the whole refund when the pallet has no pending record of the request", async () => {
    const id = await carriedJrDeposit();
    await f.inv.record_investment_refund(PID, id); // a request the pallet already closed (or a runtime without the call)
    await expect(f.val.refundRequest(PID, id)).to.be.revertedWith("RequestNotFound");
    expect(await pendingN()).to.equal(1n); // hub queue and unapproved deposits unchanged; nothing sent to the spoke
    expect(await f.val.pendingDepositAssets(PID)).to.equal(300n);
    await expect(f.val.retryRefund(PID, id)).to.be.revertedWithCustomError(f.val, "NotRefundable");
  });

  // SVM spoke: a seed's controller is the product authority PDA ["auth", pid] (Solana `seed_tranche`), not the Manager. The hub derives
  // that PDA with a precompile and refuses it. The fixture marks S1 as SVM and checks only the branch on MockSvmPda's PDA (delivery is still CCCP).
  it("guards an SVM chain's seed by the product authority PDA", async () => {
    const id = await carriedJrDeposit();
    const PDA = "0x0000000000000000000000000000000000000900";
    await ethers.provider.send("hardhat_setCode", [PDA, (await artifacts.readArtifact("MockSvmPda")).deployedBytecode]);
    const pda = await ethers.getContractAt("MockSvmPda", PDA);
    await f.val.setSpokeVm(S1, 1);
    const manager32 = (await f.val.spokeChain(S1)).manager;
    const auth = [ethers.hexlify(ethers.toUtf8Bytes("auth")), ethers.toBeHex(PID, 8)];
    // if this request's controller (u2) is the authority PDA, it is a seed
    await pda.set(manager32, auth, ethers.zeroPadValue(f.u2.address, 32), 255);
    await expect(f.val.refundRequest(PID, id)).to.be.revertedWithCustomError(f.val, "NotRefundable");
    // another PDA: an ordinary request, not refused for being SVM
    await pda.set(manager32, auth, ethers.id("auth-pda"), 255);
    await expect(f.val.refundRequest(PID, id)).to.emit(f.val, "RequestRefunded");
  });
});
