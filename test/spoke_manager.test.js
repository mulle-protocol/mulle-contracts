const { anyValue } = require("@nomicfoundation/hardhat-chai-matchers/withArgs");
const { expect } = require("chai");
const { ethers } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { deploySpokeV3, addSpokeProduct, b32, respMsg, proxiedInit } = require("./helpers/diamond");
const { findRespChunks, respChunksFromReceipt } = require("./helpers/resp");

const abi = ethers.AbiCoder.defaultAbiCoder();
const PAYLOAD = "tuple(uint8,uint64,bytes32,uint256,uint8,bytes32,bytes32,uint256,uint256,bytes32[],uint256[],bytes,uint32,uint32)";
const SETTLE_ITEM_ARR = "tuple(bytes32,bytes32,uint256)[]";
const CHAIN_IDX = "0x00000001";
const Z32 = "0x" + "00".repeat(32);
const Z16 = "0x" + "00".repeat(16);

const PID = 42n, LOCAL = 10n, HUB = 1n;

// CccpPayload tuple encoding (JS version of MsgCodec.encode*)
function encPayload(p) {
  return abi.encode([PAYLOAD], [[
    p.kind, p.productId ?? PID, p.requestId ?? Z32, p.settlementId ?? 0n, p.flag ?? 0,
    b32(p.account ?? ethers.ZeroAddress), b32(p.vault ?? ethers.ZeroAddress), p.amount ?? 0n, p.aux ?? 0n,
    (p.addrs ?? []).map(b32), p.nums ?? [], p.data ?? "0x", p.chunkIndex ?? 0, p.chunkCount ?? 1,
  ]]);
}
function encFinalize({ sid, deposits = [], redeems = [], sharePrices = [], payout = 0n, chunkIndex = 0, chunkCount = 1 }) {
  const data = abi.encode([SETTLE_ITEM_ARR, SETTLE_ITEM_ARR], [deposits, redeems]);
  return encPayload({ kind: 5, settlementId: sid, amount: payout, nums: sharePrices, data, chunkIndex, chunkCount });
}
function encCollect({ sid, lastPrices = [], chunkIndex = 0, chunkCount = 1 }) {
  return encPayload({ kind: 3, settlementId: sid, nums: lastPrices, chunkIndex, chunkCount });
}
// Hook wrapping: message = abi.encode(Variants{..., message: abi.encode(declared, inner)})
function wrapForHook(inner, declared, receiver) {
  const V = "tuple(address,address,address,uint256,bytes)";
  const nested = abi.encode(["uint256", "bytes"], [declared, inner]);
  return abi.encode([V], [[ethers.ZeroAddress, receiver, ethers.ZeroAddress, 0n, nested]]);
}

describe("spoke Manager diamond", () => {
  let owner, hubOrch, stranger, mgr, diamond, adapter, hook, asset, hookSigner, prod;

  beforeEach(async () => {
    [owner, hubOrch, stranger] = await ethers.getSigners();
    asset = await (await ethers.getContractFactory("MockERC20")).deploy();
    hook = await (await ethers.getContractFactory("MockHook")).deploy();
    await Promise.all([asset, hook].map((c) => c.waitForDeployment()));

    ({ diamond, mgr } = await deploySpokeV3(owner, {
      asset: await asset.getAddress(), hook: await hook.getAddress(), local: LOCAL, hub: HUB, hubOrch: hubOrch.address, mcImpl: "MockMultichainAdapter",
    }));
    // hub route: chainIdOfIndex[CHAIN_IDX] = HUB and routeOf[HUB] (used by respond's _send). Minimum transfer 0.
    await mgr.setRoute(HUB, CHAIN_IDX, Z16, Z32, Z32, 0n, 0n);

    // impersonate the hook to call receiveMessage
    const hookAddr = await hook.getAddress();
    await helpers.impersonateAccount(hookAddr);
    await helpers.setBalance(hookAddr, ethers.parseEther("1"));
    hookSigner = await ethers.getSigner(hookAddr);
    prod = await addSpokeProduct(mgr, (inner) => recv(inner), { pid: PID });
    adapter = await ethers.getContractAt("MockMultichainAdapter", prod.mc);
  });

  // Optional third argument overwrites the payload's productId (64-bit) field.
  const recv = (inner, declared = 0n, pid) => {
    if (pid !== undefined) {
      const d = abi.decode([PAYLOAD], inner)[0].toArray(); d[1] = pid;
      inner = abi.encode([PAYLOAD], [d]);
    }
    return mgr.connect(hookSigner).receiveMessage(CHAIN_IDX, hubOrch.address, ethers.ZeroAddress, declared, wrapForHook(inner, declared, diamond.target));
  };

  // Payout funds come only from realized withdrawals (measured by balance): fund the mock adapter and deliver a
  // withdrawal ROUTE (adapter -> this chain's payout pool).
  async function fundAvail(amount, pid = PID, mc = adapter) {
    await asset.mint(await mc.getAddress(), amount);
    await recv(encPayload({ kind: 13, aux: 3n, nums: [LOCAL, amount, 2n] }), 0n, pid);
  }

  it("assembles all facets and deploys a product from the hub config", async () => {
    const loupe = await ethers.getContractAt("DiamondLoupeFacet", diamond.target);
    expect((await loupe.facetAddresses()).length).to.equal(11); // 3 diamond core facets + 8 application facets (including BridgeFacet)
    expect(await mgr.hubChainId()).to.equal(HUB);
    const p = await mgr.product(PID);
    expect(p.status).to.equal(2);
    expect(p.trancheCount).to.equal(2);
    expect(p.poolCash).to.equal(0n);
    // addresses match the predictions; vault -> (product, tranche) mapping
    expect(prod.vaults[0]).to.equal(await mgr.predict(PID, 0, 1));
    const vi = await mgr.vaultInfo(prod.vaults[1]);
    expect([vi.productId, vi.tranche, vi.registered]).to.deep.equal([PID, 1n, true]);
    // redelivery is idempotent; cannot deploy again
    await expect(mgr.deployProduct(PID)).to.be.revertedWithCustomError(mgr, "BadProductStatus");
  });

  it("isolates products: messages for an unknown product are rejected", async () => {
    await expect(recv(encFinalize({ sid: 1n }), 0n, 7n)).to.be.revertedWithCustomError(mgr, "BadProductStatus");
  });

  describe("product isolation on the shared Manager", () => {
    const PID_B = 43n;
    let prodB;
    beforeEach(async () => { prodB = await addSpokeProduct(mgr, (inner) => recv(inner, 0n, PID_B), { pid: PID_B, names: ["B-SR", "B-JR"] }); });

    it("keeps each product's cash ledger separate and the global total in sync", async () => {
      await fundAvail(100n);
      await fundAvail(40n, PID_B, await ethers.getContractAt("MockMultichainAdapter", prodB.mc));
      expect((await mgr.product(PID)).poolCash).to.equal(100n);
      expect((await mgr.product(PID_B)).poolCash).to.equal(40n);
      expect(await mgr.cashTotal()).to.equal(140n);
      await expect(mgr.sweepDust(owner.address, 1n)).to.be.revertedWithCustomError(mgr, "SweepExceedsDust");
      // untracked tokens go through sweepToken; the base asset and CCCP asset are rejected (they are tracked)
      const stray = await (await ethers.getContractFactory("MockERC20")).deploy();
      await stray.mint(diamond.target, 9n);
      await expect(mgr.connect(stranger).sweepToken(stray.target, owner.address, 9n)).to.be.revertedWithCustomError(mgr, "NotOwner");
      await expect(mgr.sweepToken(asset.target, owner.address, 1n)).to.be.revertedWithCustomError(mgr, "BadToken");
      await expect(mgr.sweepToken(stray.target, owner.address, 9n)).to.emit(mgr, "TokenSwept").withArgs(stray.target, owner.address, 9n);
      expect(await stray.balanceOf(owner.address)).to.equal(9n);
    });

    it("credits withdrawals by measured balance, not by what the adapter reports", async () => {
      await asset.mint(await adapter.getAddress(), 25n); // the mock adapter sends only what it holds
      await recv(encPayload({ kind: 13, aux: 3n, nums: [LOCAL, 100n, 2n] }));
      expect((await mgr.product(PID)).payoutAvail).to.equal(25n);
    });

    it("refuses a whitelist message that names another product's vault", async () => {
      const inner = encPayload({ kind: 9, vault: prodB.vaults[0], account: stranger.address, flag: 1, aux: 1n });
      await expect(recv(inner)).to.be.revertedWithCustomError(mgr, "NotVault");
      await expect(recv(inner, 0n, PID_B)).to.emit(mgr, "WhitelistApplied");
    });

    it("applies hub whitelist messages to the vault's gate when the Manager has no hook", async () => {
      const vault = await ethers.getContractAt("TrancheVault", prod.vaults[0]);
      const gate = await proxiedInit(owner, "InvestorGate", [owner.address]);
      const wl = (flag, aux) => recv(encPayload({ kind: 9, vault: vault.target, account: stranger.address, flag, aux }));
      await mgr.setHooks(ethers.ZeroAddress, (await mgr.hooks())[1]);
      await expect(wl(1, 1n)).to.emit(mgr, "WhitelistDropped").and.to.not.emit(mgr, "WhitelistApplied"); // no hook and no gate: dropped, only an event is emitted
      await vault.setGate(gate.target);
      await expect(wl(1, 2n)).to.be.revertedWithCustomError(gate, "NotVault"); // vault not registered on the gate
      await gate.setVault(vault.target, true, ethers.ZeroAddress, ethers.ZeroHash);
      // only the vault's Manager can apply whitelist changes on the gate
      await expect(gate.connect(stranger).applyWhitelist(vault.target, stranger.address, true)).to.be.revertedWithCustomError(gate, "NotManager");
      await expect(wl(1, 2n)).to.emit(mgr, "WhitelistApplied").and.to.emit(gate, "AllowedSet").withArgs(vault.target, stranger.address, true);
      expect(await gate.isAllowed(vault.target, stranger.address)).to.equal(true);
      await expect(wl(0, 2n)).to.emit(mgr, "WhitelistStale"); // out-of-order delivery is dropped
      expect(await gate.isAllowed(vault.target, stranger.address)).to.equal(true);
      await wl(0, 3n);
      expect(await gate.isAllowed(vault.target, stranger.address)).to.equal(false);
    });

    it("charges message minimum transfers to that product's fee tank only", async () => {
      await mgr.setRoute(HUB, CHAIN_IDX, Z16, Z32, Z32, 5n, 0n); // minimum transfer 5
      await fundAvail(100n); // product cash 100 (payout funds)
      await asset.mint(diamond.target, 50n);                    // 50 of untracked surplus, not used for product messages
      await recv(encCollect({ sid: 2n, chunkIndex: 0, chunkCount: 1 }));
      await expect(mgr.respond(PID, 2n)).to.be.revertedWithCustomError(mgr, "NoFeeTank");

      await asset.mint(owner.address, 5n);
      await asset.approve(diamond.target, 5n);
      await expect(mgr.fundFeeTank(PID, 5n)).to.emit(mgr, "FeeTankFunded").withArgs(PID, owner.address, 5n);
      await expect(mgr.respond(PID, 2n)).to.emit(mgr, "FeeTankCharged").withArgs(PID, 5n);
      expect((await mgr.product(PID)).feeTank).to.equal(0n);
      expect((await mgr.product(PID)).poolCash).to.equal(100n);   // product cash unchanged
      expect((await mgr.product(PID_B)).feeTank).to.equal(0n);    // other product unaffected

      // the minimum transfer carried by this product's inbound message is credited to this product's fee tank
      await asset.mint(diamond.target, 5n);
      await recv(encCollect({ sid: 3n, chunkIndex: 0, chunkCount: 1 }), 5n);
      expect((await mgr.product(PID)).feeTank).to.equal(5n);
    });

    it("keeps the fee tank in the CCCP token when it differs from the product asset", async () => {
      const cccp = await (await ethers.getContractFactory("MockERC20")).deploy();
      await expect(mgr.setCccpAsset(await cccp.getAddress())).to.emit(mgr, "CccpAssetSet");
      await hook.setToken(await cccp.getAddress()); // the hook pulls the minimum transfer in the CCCP token
      await mgr.setRoute(HUB, CHAIN_IDX, Z16, Z32, Z32, 5n, 0n);
      await fundAvail(100n);
      await cccp.mint(owner.address, 5n);
      await cccp.approve(diamond.target, 5n);
      await mgr.fundFeeTank(PID, 5n);
      await expect(mgr.setCccpAsset(await asset.getAddress())).to.be.revertedWithCustomError(mgr, "FeeTankNotEmpty");

      // the CCCP fee tank is not counted in product asset dust: all 7 units of dust can be swept, product cash cannot
      await asset.mint(diamond.target, 7n);
      await expect(mgr.sweepDust(owner.address, 8n)).to.be.revertedWithCustomError(mgr, "SweepExceedsDust");
      await mgr.sweepDust(owner.address, 7n);

      await recv(encCollect({ sid: 2n, chunkIndex: 0, chunkCount: 1 }));
      await expect(mgr.respond(PID, 2n)).to.emit(mgr, "FeeTankCharged").withArgs(PID, 5n);
      expect(await cccp.balanceOf(await hook.getAddress())).to.equal(5n);
      expect(await asset.balanceOf(diamond.target)).to.equal(100n); // product cash unchanged
      expect((await mgr.product(PID)).poolCash).to.equal(100n);
    });

    it("lets the guardian pause one product without touching others; only the owner unpauses", async () => {
      await mgr.setGuardian(stranger.address);
      await expect(mgr.connect(stranger).setPaused(PID, true)).to.emit(mgr, "PausedSet").withArgs(PID, true);
      expect((await mgr.product(PID)).paused).to.equal(true);
      expect((await mgr.product(PID_B)).paused).to.equal(false);
      await expect(mgr.connect(stranger).setPaused(PID, false)).to.be.revertedWithCustomError(mgr, "NotOwner");
    });
  });

  it("mints fee shares carried on a FINALIZE chunk once and keeps them until the recipient claims them", async () => {
    const [, , , curRecv, dest] = await ethers.getSigners();
    const data = abi.encode([SETTLE_ITEM_ARR, SETTLE_ITEM_ARR], [[], []]);
    const inner = encPayload({ kind: 5, settlementId: 1n, addrs: [curRecv.address], aux: 7n, data, chunkIndex: 0, chunkCount: 1 });
    await expect(recv(inner)).to.emit(mgr, "FeeSharesMinted").withArgs(PID, 1, curRecv.address, 7n);
    await expect(recv(inner)).to.not.emit(mgr, "FeeSharesMinted"); // same chunk redelivered: idempotent
    expect(await mgr.feeSharesOf(PID, 1, curRecv.address)).to.equal(7n);
    const share = await ethers.getContractAt("ShareToken1404", prod.shares[1]);
    expect(await share.balanceOf(diamond.target)).to.equal(7n);
    await expect(mgr.connect(curRecv).claimFeeShares(PID, 1, dest.address)).to.be.reverted; // destination not allowed
    const wl = await ethers.getContractAt("VaultWhitelistHook", (await mgr.hooks())[0]);
    await wl.setAllowed(prod.vaults[1], [dest.address], true);
    await mgr.connect(curRecv).claimFeeShares(PID, 1, dest.address);
    expect(await share.balanceOf(dest.address)).to.equal(7n);
    await expect(mgr.connect(curRecv).claimFeeShares(PID, 1, dest.address)).to.be.revertedWithCustomError(mgr, "NothingClaimable");
  });

  it("mints rated-tranche (SR) fee shares from the nums tail and caches only the tranche prices", async () => {
    const [, , , curRecv, proto] = await ethers.getSigners();
    const data = abi.encode([SETTLE_ITEM_ARR, SETTLE_ITEM_ARR], [[], []]);
    const P0 = 1_020_000_000_000_000_000n, P1 = 990_000_000_000_000_000n;
    // nums = [SR price, JR price, SR fee shares (curator 5 | protocol 2 << 128)]; aux = JR fee shares 0
    const inner = encPayload({ kind: 5, settlementId: 1n, addrs: [curRecv.address, proto.address], aux: 0n,
      nums: [P0, P1, 5n | (2n << 128n)], data, chunkIndex: 0, chunkCount: 1 });
    const tx = recv(inner);
    await expect(tx).to.emit(mgr, "FeeSharesMinted").withArgs(PID, 0, curRecv.address, 5n);
    await expect(tx).to.emit(mgr, "FeeSharesMinted").withArgs(PID, 0, proto.address, 2n);
    expect(await mgr.feeSharesOf(PID, 0, curRecv.address)).to.equal(5n);
    expect(await mgr.feeSharesOf(PID, 1, curRecv.address)).to.equal(0n); // no JR fee shares
    expect([await mgr.lastSharePrice(PID, 0), await mgr.lastSharePrice(PID, 1), await mgr.lastSharePrice(PID, 2)]).to.deep.equal([P0, P1, 0n]);
    const sr = await ethers.getContractAt("ShareToken1404", prod.shares[0]);
    expect(await sr.balanceOf(diamond.target)).to.equal(7n);
  });

  it("adds partner payouts from a marked FINALIZE tail to the cumulative totals and ignores an unmarked tail", async () => {
    const [, , , curRecv, pa, pb] = await ethers.getSigners();
    const data = abi.encode([SETTLE_ITEM_ARR, SETTLE_ITEM_ARR], [[], []]);
    const W = 10n ** 18n;
    // tail: flag = 1 fee recipient, addrs = [recipient, partners...], nums = [SR price, JR price, SR fee shares, partner amounts...]
    const fin = (sid, mark, amounts) => encPayload({ kind: 5, settlementId: sid, requestId: mark, flag: 1, aux: 7n,
      addrs: [curRecv.address, pa.address, pb.address], nums: [W, W, 0n, ...amounts], data, chunkIndex: 0, chunkCount: 1 });
    const MARK = ethers.toBeHex(1n, 32);
    // unmarked tail (requestId = 0): fee shares are minted but partner totals are not changed
    await expect(recv(fin(1n, Z32, [300n, 100n]))).to.emit(mgr, "FeeSharesMinted").and.to.not.emit(mgr, "PartnerPayoutsApplied");
    expect(await mgr.partnerPayouts(PID)).to.deep.equal([[], []]);
    await expect(recv(fin(2n, MARK, [9n, 0n]))).to.emit(mgr, "PartnerPayoutsApplied").withArgs(PID, 2n, 2n);
    expect(await mgr.partnerPayouts(PID)).to.deep.equal([[pa.address], [9n]]);
    await recv(fin(2n, MARK, [9n, 0n])); // same chunk redelivered: idempotent
    await recv(fin(3n, MARK, [4n, 5n]));
    expect(await mgr.partnerPayouts(PID)).to.deep.equal([[pa.address, pb.address], [13n, 5n]]);
    await expect(recv(fin(4n, MARK, [1n]))).to.be.reverted; // partner count and amount count differ
  });

  it("request limits: the owner sets one request's minimum and maximum; a redeem is valued at the last price", async () => {
    const [, , , u, full] = await ethers.getSigners();
    const PID5 = 80n;
    const p5 = await addSpokeProduct(mgr, (inner) => recv(inner), { pid: PID5, minRequest: 10n });
    await recv(encPayload({ kind: 3, settlementId: 1n, aux: ethers.MaxUint256, nums: [10n ** 18n, 15n * 10n ** 17n], chunkIndex: 0, chunkCount: 1 }), 0n, PID5); // JR 1.5
    const asVault = async (v) => { await helpers.impersonateAccount(v); await helpers.setBalance(v, ethers.parseEther("1")); return mgr.connect(await ethers.getSigner(v)); };
    const jr = await asVault(p5.vaults[1]);
    const wl = await ethers.getContractAt("VaultWhitelistHook", (await mgr.hooks())[0]);
    await wl.setAllowed(p5.vaults[1], [u.address], true);

    await expect(mgr.setRequestLimits(PID5, 2000000n, 20000000n)).to.be.revertedWithCustomError(mgr, "NotSeeded");
    await asset.mint(owner.address, 20n);
    await asset.approve(await mgr.getAddress(), 20n);
    await mgr.seedProduct(PID5);
    await expect(mgr.connect(u).setRequestLimits(PID5, 2000000n, 20000000n)).to.be.reverted; // owner only
    await expect(mgr.setRequestLimits(PID5, 0n, 20000000n)).to.be.revertedWithCustomError(mgr, "BadRequestLimits");
    await expect(mgr.setRequestLimits(PID5, 5000000n, 4000000n)).to.be.revertedWithCustomError(mgr, "BadRequestLimits");
    await expect(mgr.setRequestLimits(PID5, 999999n, 0n)).to.be.revertedWithCustomError(mgr, "BadRequestLimits"); // below the hub creation floor (1e6)
    expect(await mgr.maxRequest(PID5)).to.equal(0n); // default = no limit
    await expect(jr.requestDeposit(u.address, u.address, 1000n)).to.emit(mgr, "DepositRequested");
    await expect(mgr.setRequestLimits(PID5, 2000000n, 20000000n)).to.emit(mgr, "RequestLimitsSet").withArgs(PID5, 2000000n, 20000000n);
    expect(await mgr.maxRequest(PID5)).to.equal(20000000n);
    expect((await mgr.product(PID5)).minRequest).to.equal(2000000n);

    // deposits: from 2 to 20 (6-decimal asset)
    await expect(jr.requestDeposit(u.address, u.address, 1000000n)).to.be.revertedWithCustomError(mgr, "BelowMinRequest");
    await expect(jr.requestDeposit(u.address, u.address, 21000000n)).to.be.revertedWithCustomError(mgr, "AboveMaxRequest").withArgs(21000000n, 20000000n);
    await expect(jr.requestDeposit(u.address, u.address, 2000000n)).to.emit(mgr, "DepositRequested");
    await expect(jr.requestDeposit(u.address, u.address, 20000000n)).to.emit(mgr, "DepositRequested");

    // redeems: judged by shares x 1.5. u still holds shares after the redeem
    await helpers.impersonateAccount(mgr.target); await helpers.setBalance(mgr.target, ethers.parseEther("1"));
    await (await ethers.getContractAt("ShareToken1404", p5.shares[1])).connect(await ethers.getSigner(mgr.target)).mint(u.address, 1n);
    await expect(jr.requestRedeem(u.address, u.address, 1000000n)).to.be.revertedWithCustomError(mgr, "BelowMinRequest"); // 1.5 → 1
    await expect(jr.requestRedeem(u.address, u.address, 14000000n)).to.be.revertedWithCustomError(mgr, "AboveMaxRequest").withArgs(21000000n, 20000000n);
    await expect(jr.requestRedeem(u.address, u.address, 13000000n)).to.emit(mgr, "RedeemRequested"); // 19.5 → 19
    // a full redeem (owner balance 0 afterwards) is capped too
    await expect(jr.requestRedeem(full.address, full.address, 14000000n)).to.be.revertedWithCustomError(mgr, "AboveMaxRequest");

    // max 0 = no limit
    await mgr.setRequestLimits(PID5, 2000000n, 0n);
    await expect(jr.requestRedeem(u.address, u.address, 14000000n)).to.emit(mgr, "RedeemRequested");
  });

  it("applies the minimum to redeem value (shares × last price) and rejects deposits for non-whitelisted investors", async () => {
    const [, , , u] = await ethers.getSigners();
    const PID3 = 78n;
    const p3 = await addSpokeProduct(mgr, (inner) => recv(inner), { pid: PID3, minRequest: 10n });
    await recv(encPayload({ kind: 3, settlementId: 1n, aux: ethers.MaxUint256, nums: [10n ** 18n, 15n * 10n ** 17n], chunkIndex: 0, chunkCount: 1 }), 0n, PID3); // JR price 1.5, no SR cap
    const asVault = async (v) => { await helpers.impersonateAccount(v); await helpers.setBalance(v, ethers.parseEther("1")); return mgr.connect(await ethers.getSigner(v)); };
    const jr = await asVault(p3.vaults[1]);
    const wl = await ethers.getContractAt("VaultWhitelistHook", (await mgr.hooks())[0]);
    // u keeps shares after redeeming (partial redeem), so the minimum applies
    await wl.setAllowed(p3.vaults[1], [u.address], true);
    await helpers.impersonateAccount(mgr.target); await helpers.setBalance(mgr.target, ethers.parseEther("1"));
    await (await ethers.getContractAt("ShareToken1404", p3.shares[1])).connect(await ethers.getSigner(mgr.target)).mint(u.address, 1n);
    await expect(jr.requestRedeem(u.address, u.address, 6n)).to.be.revertedWithCustomError(mgr, "BelowMinRequest"); // 6 * 1.5 = 9
    await expect(jr.requestRedeem(u.address, u.address, 7n)).to.emit(mgr, "RedeemRequested"); // 7 shares < 10, but the value is 10.5
    // a full exit (owner balance 0 afterwards) is accepted below the minimum, so a holder whose position fell below it can still leave
    const [, , , , full] = await ethers.getSigners();
    await expect(jr.requestRedeem(full.address, full.address, 6n)).to.emit(mgr, "RedeemRequested");

    const sr = await asVault(p3.vaults[0]);
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "NotWhitelisted").withArgs(u.address);
    await wl.setAllowed(p3.vaults[0], [u.address], true);
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "NotSeeded");
    await asset.mint(owner.address, 20n);
    await asset.approve(await mgr.getAddress(), 20n);
    await expect(mgr.seedProduct(PID3)).to.emit(mgr, "ProductSeeded").withArgs(PID3, owner.address, 10n);
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.emit(mgr, "DepositRequested");
  });

  it("through a partner token, a full exit is judged by the holder's own token balance, not by what the token contract still holds", async () => {
    const [, , , a, b, c, partner, feeTo] = await ethers.getSigners();
    const PID4 = 79n;
    const p4 = await addSpokeProduct(mgr, (inner) => recv(inner), { pid: PID4, minRequest: 10n });
    await recv(encPayload({ kind: 3, settlementId: 1n, aux: ethers.MaxUint256, nums: [10n ** 18n, 15n * 10n ** 17n], chunkIndex: 0, chunkCount: 1 }), 0n, PID4); // JR price 1.5
    const V = p4.vaults[1];
    const vault = await ethers.getContractAt("TrancheVault", V);
    const share = await ethers.getContractAt("ShareToken1404", p4.shares[1]);
    const token = await proxiedInit(owner, "PartnerShareToken", ["Partner JR", "pJR", V, partner.address, feeTo.address]);
    const T = await token.getAddress();
    await vault.setPartnerToken(T, true);
    const wl = await ethers.getContractAt("VaultWhitelistHook", (await mgr.hooks())[0]);
    await wl.setAllowed(V, [a.address, b.address, c.address, T], true);
    // a, b and c each hold 6 shares (value 9, below the minimum of 10) as wrapped tokens; the token contract holds all 18 shares
    await helpers.impersonateAccount(mgr.target); await helpers.setBalance(mgr.target, ethers.parseEther("1"));
    for (const u of [a, b, c]) {
      await share.connect(await ethers.getSigner(mgr.target)).mint(u.address, 6n);
      await share.connect(u).approve(T, 6n);
      await token.connect(u).wrap(6n, u.address);
    }
    const RED = "requestRedeem(uint256,address,address)";
    // a partial redeem below the minimum is rejected and no wrapped tokens are burned
    await expect(token.connect(a)[RED](3n, a.address, a.address)).to.be.revertedWithCustomError(mgr, "BelowMinRequest");
    expect(await token.balanceOf(a.address)).to.equal(6n);
    // a full exit is accepted even though other holders' shares remain in the token contract
    await expect(token.connect(a)[RED](6n, a.address, a.address)).to.emit(mgr, "RedeemRequested");
    expect([await token.balanceOf(a.address), await share.balanceOf(T)]).to.deep.equal([0n, 12n]);
    // when an operator requests, the check uses the balance of the owner whose tokens are burned, not the controller's
    await token.connect(b).setOperator(c.address, true);
    await expect(token.connect(c)[RED](3n, b.address, b.address)).to.be.revertedWithCustomError(mgr, "BelowMinRequest");
    await expect(token.connect(c)[RED](6n, b.address, b.address)).to.emit(mgr, "RedeemRequested");
    // no value to read when no redeem is in progress
    await expect(token.redeemOwnerBalance()).to.be.revertedWithCustomError(token, "NoRedeemInProgress");
    // a direct vault redeem uses the owner's tranche share balance
    await token.connect(c).unwrap(6n, c.address);
    await share.connect(c).approve(V, 6n);
    await expect(vault.connect(c)[RED](3n, c.address, c.address)).to.be.revertedWithCustomError(mgr, "BelowMinRequest");
    await expect(vault.connect(c)[RED](6n, c.address, c.address)).to.emit(mgr, "RedeemRequested");
  });

  it("seeds each tranche as unclaimable units and gates deposits by the hub's shortfall halt and senior cap", async () => {
    const [, , , u] = await ethers.getSigners();
    const PID4 = 79n;
    const p4 = await addSpokeProduct(mgr, (inner) => recv(inner), { pid: PID4, minRequest: 10n });
    const asVault = async (v) => { await helpers.impersonateAccount(v); await helpers.setBalance(v, ethers.parseEther("1")); return mgr.connect(await ethers.getSigner(v)); };
    const [sr, jr] = [await asVault(p4.vaults[0]), await asVault(p4.vaults[1])];
    const wl = await ethers.getContractAt("VaultWhitelistHook", (await mgr.hooks())[0]);
    for (const v of p4.vaults) await wl.setAllowed(v, [u.address], true);
    await expect(jr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "NotSeeded");

    // seed: minRequest per tranche in the Manager's name. The controller is the Manager, so nobody can claim (mint) these shares
    await asset.mint(owner.address, 20n);
    await asset.approve(await mgr.getAddress(), 20n);
    await mgr.seedProduct(PID4);
    await expect(mgr.seedProduct(PID4)).to.be.revertedWithCustomError(mgr, "AlreadySeeded");
    for (const v of p4.vaults) expect(await mgr.pendingDepositRequest(v, await mgr.getAddress())).to.equal(10n);
    expect((await mgr.product(PID4)).depositHold).to.equal(20n);

    // no SR cap before the first deposit gate arrives
    await expect(sr.requestDeposit(u.address, u.address, 100n)).to.emit(mgr, "DepositRequested");
    // COLLECT aux = this chain's rated (SR) deposit cap; reduced by each deposit, JR has no cap
    await recv(encPayload({ kind: 3, settlementId: 1n, aux: 15n, nums: [10n ** 18n, 10n ** 18n] }), 0n, PID4);
    expect(await mgr.depositGate(PID4)).to.deep.equal([true, true, false, 15n]);
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.emit(mgr, "DepositRequested");
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "SeniorCapReached").withArgs(5n);
    await expect(jr.requestDeposit(u.address, u.address, 1000n)).to.emit(mgr, "DepositRequested");
    // round 1 FINALIZE (price version 1); the gate changes only with COLLECT
    await recv(encPayload({ kind: 5, settlementId: 1n, nums: [10n ** 18n, 10n ** 18n], data: abi.encode([SETTLE_ITEM_ARR, SETTLE_ITEM_ARR], [[], []]) }), 0n, PID4);
    // COLLECT flag = hub's JR loss halt: all JR and SR deposits are rejected, redeems still work
    await recv(encPayload({ kind: 3, settlementId: 2n, flag: 1, aux: ethers.MaxUint256, nums: [10n ** 18n, 10n ** 15n] }), 0n, PID4);
    await expect(jr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "DepositsHalted");
    await expect(sr.requestDeposit(u.address, u.address, 10n)).to.be.revertedWithCustomError(mgr, "DepositsHalted");
    await recv(encPayload({ kind: 3, settlementId: 1n, aux: ethers.MaxUint256, nums: [10n ** 18n, 10n ** 18n] }), 0n, PID4); // redelivery of an older sid cannot reset the gate
    expect((await mgr.depositGate(PID4))[2]).to.equal(true);
    await recv(encPayload({ kind: 3, settlementId: 3n, aux: ethers.MaxUint256, nums: [10n ** 18n, 2n * 10n ** 16n] }), 0n, PID4); // hub lifts the halt
    await expect(jr.requestDeposit(u.address, u.address, 10n)).to.emit(mgr, "DepositRequested");
  });

  it("deploys inside the config delivery and acks the hub; falls back to deployProduct when gas runs short", async () => {
    // PID from beforeEach was deployed inside the delivery tx, and one reply (kind 15) was sent to the hub
    expect((await mgr.product(PID)).status).to.equal(2n);
    const ack = abi.decode(["tuple(address,address,address,uint256,bytes)"], await hook.lastVariants())[0];
    const inner = abi.decode(["uint256", "bytes"], ack[4])[1];
    const p = abi.decode([PAYLOAD], inner)[0];
    expect([Number(p[0]), p[1], [...p[9]]]).to.deep.equal([15, PID, [...prod.vaults, ...prod.shares, prod.mc].map(b32)]);

    // delivery with too little gas: the config is stored and deployment is deferred (the delivery succeeds)
    const PID2 = 77n;
    const { encProductConfig } = require("./helpers/diamond");
    const cfg = encProductConfig(PID2, ["SR", "JR"], ["SR", "JR"]);
    const wrapped = wrapForHook(cfg, 0n, diamond.target);
    await expect(mgr.connect(hookSigner).receiveMessage(CHAIN_IDX, hubOrch.address, ethers.ZeroAddress, 0n, wrapped, { gasLimit: 900_000 }))
      .to.emit(mgr, "ProductDeployDeferred").withArgs(PID2);
    expect((await mgr.product(PID2)).status).to.equal(1n);
    const before = await hook.callCount();
    await expect(mgr.deployProduct(PID2)).to.emit(mgr, "ProductDeployed");
    expect(await hook.callCount()).to.equal(before + 1n); // the reply is sent by the completing tx
  });

  it("locks the whitelist hook once set (fee sponsor may change) and lets only the owner rotate the CCCP admin", async () => {
    const [wl] = await mgr.hooks();
    const other = ethers.Wallet.createRandom().address;
    await expect(mgr.setHooks(other, ethers.ZeroAddress)).to.be.revertedWithCustomError(mgr, "WhitelistHookLocked").withArgs(wl);
    await expect(mgr.setHooks(wl, other)).to.emit(mgr, "HooksSet").withArgs(wl, other);
    expect(await mgr.hooks()).to.deep.equal([wl, other]);

    await expect(mgr.connect(stranger).setCccpAdmin(stranger.address)).to.be.revertedWithCustomError(mgr, "NotOwner");
    await expect(mgr.setCccpAdmin(ethers.ZeroAddress)).to.be.revertedWithCustomError(mgr, "ZeroAddress");
    await expect(mgr.setCccpAdmin(stranger.address)).to.emit(mgr, "CccpAdminSet").withArgs(stranger.address);
    expect(await mgr.cccpAdmin()).to.equal(stranger.address);
    await expect(mgr.setRoute(HUB, CHAIN_IDX, Z16, Z32, Z32, 0n, 0n)).to.be.revertedWithCustomError(mgr, "NotCccpAdmin");
    await mgr.connect(stranger).setRoute(HUB, CHAIN_IDX, Z16, Z32, Z32, 0n, 0n);
  });

  it("rejects receiveMessage from non-hook", async () => {
    const inner = encFinalize({ sid: 1n, payout: 0n });
    await expect(
      mgr.connect(stranger).receiveMessage(CHAIN_IDX, hubOrch.address, ethers.ZeroAddress, 0n, wrapForHook(inner, 0n, diamond.target))
    ).to.be.revertedWithCustomError(mgr, "NotHook");
  });

  it("gates respond until COLLECT arrives and refuses a multi-chunk COLLECT", async () => {
    await expect(mgr.respond(PID, 1n)).to.be.revertedWithCustomError(mgr, "CollectIncomplete");
    await expect(recv(encCollect({ sid: 1n, chunkIndex: 0, chunkCount: 2 }))).to.be.revertedWithCustomError(mgr, "ChunkOutOfRange");
    await recv(encCollect({ sid: 1n, lastPrices: [10n ** 18n, 10n ** 18n], chunkIndex: 0, chunkCount: 1 }));
    expect((await mgr.respondProgress(PID, 1n)).collected).to.equal(true);
    await expect(mgr.respond(PID, 1n)).to.emit(mgr, "NavReported").withArgs(PID, 1n, anyValue, 1);
    expect(await mgr.lastSharePrice(PID, 0)).to.equal(10n ** 18n);
  });

  it("respond() sends one Response chunk and emits NavReported", async () => {
    await adapter.setNav(500n);
    await recv(encCollect({ sid: 1n, chunkIndex: 0, chunkCount: 1 }));
    const base = await hook.callCount(); // one product-deployed reply was already sent
    await expect(mgr.respond(PID, 1n))
      .to.emit(mgr, "NavReported").withArgs(PID, 1n, 500n, 1);
    expect(await hook.callCount()).to.equal(base + 1n); // the remote _send path calls hook.request
    const pr = await mgr.respondProgress(PID, 1n);
    expect(pr.respChunkCount).to.equal(1n);
    expect(pr.respSentBits).to.equal(1n);
  });

  it("retryResponse re-sends only the exact bytes respond sent (hash-checked, minimum transfer only)", async () => {
    await adapter.setNav(500n);
    await recv(encCollect({ sid: 1n, chunkIndex: 0, chunkCount: 1 }));
    const base = await hook.callCount();
    await mgr.respond(PID, 1n);
    expect(await hook.callCount()).to.equal(base + 1n);
    const good = await respMsg(mgr, PID, 1n, 0);
    await expect(mgr.retryResponse(PID, 1n, 0, good)).to.not.emit(mgr, "NavReported"); // same bytes resent; collect completion happens only once
    expect(await hook.callCount()).to.equal(base + 2n);
    await expect(mgr.retryResponse(PID, 1n, 5, good)).to.be.revertedWithCustomError(mgr, "ChunkOutOfRange");
    const bad = good.slice(0, -2) + (good.endsWith("00") ? "01" : "00");
    await expect(mgr.retryResponse(PID, 1n, 0, bad)).to.be.revertedWithCustomError(mgr, "ResponseMismatch").withArgs(0);
    await expect(mgr.retryResponse(PID, 1n, 0, "0x")).to.be.revertedWithCustomError(mgr, "ResponseMismatch");
    // calling respond again for the same attempt does nothing (no send, no event)
    await expect(mgr.respond(PID, 1n)).to.not.emit(mgr, "NavReported");
    expect(await hook.callCount()).to.equal(base + 2n);
  });

  it("resp helper rebuilds multi-chunk RESPONSE bytes from logs in chunkIndex order", async () => {
    await adapter.setNav(500n);
    await adapter.setValuationCount(45); // 3 chunks
    await recv(encCollect({ sid: 1n, chunkIndex: 0, chunkCount: 1 }));
    const rc = await (await mgr.respond(PID, 1n)).wait();
    const fromTx = respChunksFromReceipt(rc, mgr.target, PID, 1n);
    expect(fromTx.chunks.length).to.equal(3);
    expect(fromTx.attempt).to.equal(0n); // encCollect's default attempt number
    // ordered by chunkIndex even when logs are shuffled
    const shuffled = respChunksFromReceipt({ logs: [...rc.logs].reverse() }, mgr.target, PID, 1n);
    expect(shuffled.chunks).to.deep.equal(fromTx.chunks);
    fromTx.chunks.forEach((m, k) => expect(Number(abi.decode([PAYLOAD], m)[0][12])).to.equal(k));
    // without a tx hash, via NavReported logs; other attempts are skipped
    const fromLogs = await findRespChunks(ethers.provider, mgr.target, PID, 1n);
    expect(fromLogs.chunks).to.deep.equal(fromTx.chunks);
    expect(await findRespChunks(ethers.provider, mgr.target, PID, 1n, { attempt: 9n })).to.equal(null);
    expect(await findRespChunks(ethers.provider, mgr.target, PID, 2n)).to.equal(null);
    for (let k = 0; k < 3; k++) await mgr.retryResponse(PID, 1n, k, fromLogs.chunks[k]);
    await expect(mgr.retryResponse(PID, 1n, 0, fromLogs.chunks[1])).to.be.revertedWithCustomError(mgr, "ResponseMismatch").withArgs(0);
  });

  it("splits Response into ceil(vals/20) chunks", async () => {
    await adapter.setNav(500n);
    await adapter.setValuationCount(25); // 20 + 5 -> 2 chunks
    await recv(encCollect({ sid: 1n, chunkIndex: 0, chunkCount: 1 }));
    const base = await hook.callCount();
    await expect(mgr.respond(PID, 1n)).to.emit(mgr, "NavReported").withArgs(PID, 1n, 500n, 2);
    const pr = await mgr.respondProgress(PID, 1n);
    expect(pr.respChunkCount).to.equal(2n);
    expect(pr.respSentBits).to.equal(3n); // both chunks sent
    expect(await hook.callCount()).to.equal(base + 2n);
  });
});
