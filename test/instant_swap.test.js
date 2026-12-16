const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");
const { proxiedInit } = require("./helpers/diamond");
const { hubSpokeFixture, PID } = require("./helpers/hubspoke");

// InstantSwap: swaps vault assets and shares immediately at the last settled price. Fee in bps (set by the owner),
// Dojang-verified wallets only, per-swap limit, pause.
describe("instant swap", () => {
  let owner, u1, u2, asset, vJR, vSR, val, mgr, adapter, pump, claimDep, share, gate, dojang, swap, S, V;
  const ID = ethers.id("upbit");
  const DEP = "instantDeposit(address,uint256)", WD = "instantWithdraw(address,uint256)";
  const DEP_SIG = "instantDeposit(address,uint256,bytes)", WD_SIG = "instantWithdraw(address,uint256,bytes)";

  beforeEach(async () => {
    ({ owner, u1, u2, asset, vSR, vJR, val, mgr, adapter, pump, claimDep } = await hubSpokeFixture());
    V = await vJR.getAddress();
    share = await ethers.getContractAt("ShareToken1404", await vJR.share());
    await share.setHook(ethers.ZeroAddress);
    gate = await proxiedInit(owner, "InvestorGate", [owner.address]);
    dojang = await (await ethers.getContractFactory("MockDojangKyc")).deploy();
    await gate.setVault(V, true, await dojang.getAddress(), ID);
    await vJR.setGate(await gate.getAddress());
    await dojang.set(u1.address, ID, true);

    // u1 deposits 5000 into the vault and sends 2000 of the shares to InstantSwap. InstantSwap also holds 2000 assets.
    await vJR.connect(u1).requestDeposit(5000n, u1.address, u1.address);
    await pump();
    await val.trySettle(PID);
    await pump();
    await adapter.setNav(0n);
    await mgr.respond(PID, 1);
    await pump();
    await val.continueFinalize(PID, 10);
    await pump();
    await claimDep(vJR, u1);

    swap = await proxiedInit(owner, "InstantSwap", [owner.address, 1000n, 0, 15]);
    S = await swap.getAddress();
    await swap.setVault(V, true);
    await share.connect(u1).transfer(S, 2000n);
    await asset.mint(S, 2000n);
    for (const u of [u1, u2]) { await asset.connect(u).approve(S, ethers.MaxUint256); await share.connect(u).approve(S, ethers.MaxUint256); }
  });

  it("deposit and withdraw at the last settled price; the fee in bps stays in the contract; the owner sets the rates", async () => {
    const px = await mgr.lastSharePrice(PID, 1);
    expect(await swap.priceOf(V)).to.equal(px);
    expect([await swap.depositFeeBps(), await swap.withdrawFeeBps()]).to.deep.equal([0n, 15n]);

    // deposit 1000, fee 0: shares = 1000 / price
    const out1 = (1000n * 10n ** 18n) / px;
    expect(await swap.quoteDeposit(V, 1000n)).to.deep.equal([out1, 0n]);
    const [a0, s0] = [await asset.balanceOf(u1.address), await share.balanceOf(u1.address)];
    await expect(swap.connect(u1)[DEP](V, 1000n)).to.emit(swap, "InstantDeposit").withArgs(V, u1.address, 1000n, out1, 0n);
    expect(await asset.balanceOf(u1.address)).to.equal(a0 - 1000n);
    expect(await share.balanceOf(u1.address)).to.equal(s0 + out1);
    expect(await asset.balanceOf(S)).to.equal(3000n);

    // withdraw 400 shares, fee 15 bps: assets = 400 * price, fee rounded up
    const gross = (400n * px) / 10n ** 18n;
    const fee = (gross * 15n + 9999n) / 10000n;
    expect(await swap.quoteWithdraw(V, 400n)).to.deep.equal([gross - fee, fee]);
    await expect(swap.connect(u1)[WD](V, 400n)).to.emit(swap, "InstantWithdraw").withArgs(V, u1.address, 400n, gross - fee, fee);
    expect(await asset.balanceOf(u1.address)).to.equal(a0 - 1000n + gross - fee);
    expect(await share.balanceOf(S)).to.equal(2000n - out1 + 400n);

    // fee change: owner only, each up to 10%
    await expect(swap.connect(u1).setFees(50, 50)).to.be.revertedWithCustomError(swap, "NotOwner");
    await expect(swap.setFees(1001, 0)).to.be.revertedWithCustomError(swap, "BadFee");
    await expect(swap.setFees(0, 1001)).to.be.revertedWithCustomError(swap, "BadFee");
    await expect(swap.setFees(50, 50)).to.emit(swap, "FeesSet").withArgs(50, 50);
    expect(await swap.quoteDeposit(V, 1000n)).to.deep.equal([(995n * 10n ** 18n) / px, 5n]);
    // a 1-unit deposit is all fee (rounded up), so no shares are issued
    await expect(swap.connect(u1)[DEP](V, 1n)).to.be.revertedWithCustomError(swap, "ZeroAmount");
  });

  it("only Dojang-verified wallets, registered vaults, within the limit and the inventory; pause stops both", async () => {
    await expect(swap.connect(u2)[DEP](V, 100n)).to.be.revertedWithCustomError(swap, "NotVerified").withArgs(u2.address);
    await gate.setAllowed(V, [u2.address], true); // the gate whitelist is not enough; only Dojang counts
    await expect(swap.connect(u2)[DEP](V, 100n)).to.be.revertedWithCustomError(swap, "NotVerified");
    await expect(swap.connect(u2)[WD](V, 100n)).to.be.revertedWithCustomError(swap, "NotVerified");
    await dojang.set(u2.address, ID, true);
    await expect(swap.connect(u2)[DEP](V, 100n)).to.emit(swap, "InstantDeposit");

    await expect(swap.connect(u1)[DEP](await vSR.getAddress(), 100n)).to.be.revertedWithCustomError(swap, "NotVault");
    await expect(swap.connect(u1)[DEP](V, 1001n)).to.be.revertedWithCustomError(swap, "OverLimit").withArgs(1001n, 1000n);
    await expect(swap.connect(u1)[WD](V, 1001n)).to.be.revertedWithCustomError(swap, "OverLimit");
    // minimum: the same value for deposits and withdrawals; setting it back to 0 removes it
    await expect(swap.connect(u1).setMinAssets(5n)).to.be.reverted; // owner only
    await expect(swap.setMinAssets(5n)).to.emit(swap, "MinAssetsSet").withArgs(5n);
    await expect(swap.connect(u1)[DEP](V, 4n)).to.be.revertedWithCustomError(swap, "UnderLimit").withArgs(4n, 5n);
    await expect(swap.connect(u1)[WD](V, 4n)).to.be.revertedWithCustomError(swap, "UnderLimit");
    await swap.setMinAssets(0n);

    // insufficient inventory rejects only that direction
    await swap.sweep(await asset.getAddress(), owner.address, await asset.balanceOf(S));
    await expect(swap.connect(u1)[WD](V, 500n)).to.be.revertedWithCustomError(swap, "InsufficientInventory");
    await expect(swap.connect(u1)[DEP](V, 500n)).to.emit(swap, "InstantDeposit");

    await expect(swap.connect(u1).setPaused(true)).to.be.revertedWithCustomError(swap, "NotOwner");
    await expect(swap.connect(u1).sweep(await asset.getAddress(), u1.address, 1n)).to.be.revertedWithCustomError(swap, "NotOwner");
    await expect(swap.setPaused(true)).to.emit(swap, "PausedSet").withArgs(true);
    await expect(swap.connect(u1)[DEP](V, 100n)).to.be.revertedWithCustomError(swap, "Paused");
    await expect(swap.connect(u1)[WD](V, 100n)).to.be.revertedWithCustomError(swap, "Paused");
  });
  // Gate attestation: Investor(vault, investor, action, expiry, nonce). The vault field is the InstantSwap address.
  async function attestation(signer, vault, investor, action) {
    const a = { vault, investor, action, expiry: (await time.latest()) + 600, nonce: ethers.hexlify(ethers.randomBytes(32)) };
    const domain = { name: "Mulle InvestorGate", version: "1", chainId: (await ethers.provider.getNetwork()).chainId, verifyingContract: await gate.getAddress() };
    const types = { Investor: [{ name: "vault", type: "address" }, { name: "investor", type: "address" }, { name: "action", type: "uint8" }, { name: "expiry", type: "uint64" }, { name: "nonce", type: "bytes32" }] };
    return ethers.AbiCoder.defaultAbiCoder().encode(["tuple(address vault,address investor,uint8 action,uint64 expiry,bytes32 nonce)", "bytes"], [a, await signer.signTypedData(domain, types, a)]);
  }

  it("signature path: a gate attestation made out to the InstantSwap address admits a wallet without Dojang", async () => {
    const [, , , , attester, partner, other, otherPartner] = await ethers.getSigners();
    await gate.setPartnerKey(attester.address, partner.address);
    await gate.setDirectPartner(partner.address);
    const dep = await attestation(attester, S, u2.address, 0);

    // the gate rejects until InstantSwap is registered on it
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, dep)).to.be.revertedWithCustomError(gate, "NotVault");
    await gate.setVault(S, true, ethers.ZeroAddress, ethers.ZeroHash);
    expect(await swap.isVerified(V, u2.address)).to.equal(false); // not Dojang-verified
    await expect(swap.connect(u2)[DEP](V, 100n)).to.be.revertedWithCustomError(swap, "NotVerified");

    await expect(swap.connect(u2)[DEP_SIG](V, 100n, dep)).to.emit(swap, "InstantDeposit");
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, dep)).to.be.revertedWithCustomError(gate, "NonceUsed"); // single use
    // empty data behaves like the call without an attestation
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, "0x")).to.be.revertedWithCustomError(swap, "NotVerified");

    // attestation for the vault, for another wallet, or a deposit attestation used to withdraw: all rejected by the gate
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(attester, V, u2.address, 0))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(attester, S, u1.address, 0))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(swap.connect(u2)[WD_SIG](V, 50n, await attestation(attester, S, u2.address, 0))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(swap.connect(u2)[WD_SIG](V, 50n, await attestation(attester, S, u2.address, 1))).to.emit(swap, "InstantWithdraw");

    // another registered partner's key is rejected unless it is the directPartner; clearing directPartner accepts it
    await gate.setPartnerKey(other.address, otherPartner.address);
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(other, S, u2.address, 0))).to.be.revertedWithCustomError(swap, "ChannelMismatch");
    await gate.setDirectPartner(ethers.ZeroAddress);
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(other, S, u2.address, 0))).to.emit(swap, "InstantDeposit");

    // the limit and pause also apply to the attestation path
    await expect(swap.connect(u2)[DEP_SIG](V, 1001n, await attestation(attester, S, u2.address, 0))).to.be.revertedWithCustomError(swap, "OverLimit");
    await swap.setPaused(true);
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(attester, S, u2.address, 0))).to.be.revertedWithCustomError(swap, "Paused");
  });

  it("partner path: a registered PartnerShareToken is paid out and taken back, admitted by Dojang or that partner's key only", async () => {
    const [, , , , attester, partner, other, otherPartner, feeTo, direct, directKey] = await ethers.getSigners();
    const DEP_P = "instantDepositPartner", WD_P = "instantWithdrawPartner";
    const token = await proxiedInit(owner, "PartnerShareToken", ["Partner JR", "pJR", V, partner.address, feeTo.address]);
    const T = await token.getAddress();
    await gate.setVault(S, true, ethers.ZeroAddress, ethers.ZeroHash);
    await gate.setPartnerKey(attester.address, partner.address);
    await gate.setPartnerKey(other.address, otherPartner.address);
    await gate.setPartnerKey(directKey.address, direct.address);
    await gate.setDirectPartner(direct.address);
    for (const u of [u1, u2]) await token.connect(u).approve(S, ethers.MaxUint256);

    // tokens not registered on the vault are refused
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", ethers.ZeroAddress)).to.be.revertedWithCustomError(swap, "BadPartnerToken");
    await expect(swap.connect(u1)[WD_P](V, 100n, "0x", ethers.ZeroAddress)).to.be.revertedWithCustomError(swap, "BadPartnerToken");
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "BadPartnerToken");
    await vJR.setPartnerToken(T, true);
    // a token registered on the vault is still refused until the owner enables it
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "PartnerTokenOff");
    await expect(swap.connect(u1).setPartnerToken(T, true)).to.be.revertedWithCustomError(swap, "NotOwner");
    await expect(swap.setPartnerToken(T, true)).to.emit(swap, "PartnerTokenSet").withArgs(T, true);

    // Dojang wallet, no signature. The token holds the shares and the user gets the wrapped token (partner volume = supply)
    const px = await swap.priceOf(V);
    const out = (100n * 10n ** 18n) / px;
    const shareBefore = await share.balanceOf(S);
    const assetBefore = await asset.balanceOf(S), userBefore = await asset.balanceOf(u1.address);
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.emit(swap, "InstantDepositPartner").withArgs(V, T, u1.address, 100n, out, 0n);
    expect(await token.balanceOf(u1.address)).to.equal(out);
    expect(await token.totalSupply()).to.equal(out);
    expect(await share.balanceOf(T)).to.equal(out);
    expect(await share.balanceOf(S)).to.equal(shareBefore - out);
    expect(await share.allowance(S, T)).to.equal(0n);
    expect(await asset.balanceOf(S)).to.equal(assetBefore + 100n);
    expect(await asset.balanceOf(u1.address)).to.equal(userBefore - 100n);
    expect(await vJR.partnerUnits()).to.deep.equal([[partner.address], [out]]); // counted in the partner volume the vault reports

    // withdrawal: the wrapped token is unwrapped, the shares return to the balance and the supply drops. Fee as on the regular path (15 bps)
    const [assets, fee] = await swap.quoteWithdraw(V, out);
    await expect(swap.connect(u1)[WD_P](V, out, "0x", T)).to.emit(swap, "InstantWithdrawPartner").withArgs(V, T, u1.address, out, assets, fee);
    expect(await token.totalSupply()).to.equal(0n);
    expect(await share.balanceOf(T)).to.equal(0n);
    expect(await share.balanceOf(S)).to.equal(shareBefore);
    expect(await token.balanceOf(S)).to.equal(0n);
    expect(await asset.balanceOf(S)).to.equal(assetBefore + 100n - assets); // the fee stays in the balance
    expect(await asset.balanceOf(u1.address)).to.equal(userBefore - 100n + assets);

    // with a deposit fee the amount matches the regular path too
    await swap.setFees(50, 15);
    const [qShares, qFee] = await swap.quoteDeposit(V, 200n);
    expect(qFee).to.equal(1n);
    await expect(swap.connect(u1)[DEP_P](V, 200n, "0x", T)).to.emit(swap, "InstantDepositPartner").withArgs(V, T, u1.address, 200n, qShares, qFee);
    expect(await token.balanceOf(u1.address)).to.equal(qShares);
    await swap.connect(u1)[WD_P](V, qShares, "0x", T);
    await swap.setFees(0, 15);

    // wallet without Dojang: refused without a signature, and only a signature by that token's partner key passes
    await expect(swap.connect(u2)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "NotVerified");
    await expect(swap.connect(u2)[DEP_P](V, 100n, await attestation(other, S, u2.address, 0), T)).to.be.revertedWithCustomError(swap, "ChannelMismatch");
    await expect(swap.connect(u2)[DEP_P](V, 100n, await attestation(directKey, S, u2.address, 0), T)).to.be.revertedWithCustomError(swap, "ChannelMismatch");
    const dep = await attestation(attester, S, u2.address, 0);
    await expect(swap.connect(u2)[DEP_P](V, 100n, dep, T)).to.emit(swap, "InstantDepositPartner");
    await expect(swap.connect(u2)[DEP_P](V, 100n, dep, T)).to.be.revertedWithCustomError(gate, "NonceUsed");
    expect(await token.balanceOf(u2.address)).to.equal(out);
    // clearing directPartner does not turn off the partner-path match
    await gate.setDirectPartner(ethers.ZeroAddress);
    await expect(swap.connect(u2)[DEP_P](V, 100n, await attestation(other, S, u2.address, 0), T)).to.be.revertedWithCustomError(swap, "ChannelMismatch");
    await gate.setDirectPartner(direct.address);
    // a partner key signature is refused on the regular path (no token), as before
    await expect(swap.connect(u2)[DEP_SIG](V, 100n, await attestation(attester, S, u2.address, 0))).to.be.revertedWithCustomError(swap, "ChannelMismatch");
    // a deposit signature cannot withdraw; a redeem signature can
    await expect(swap.connect(u2)[WD_P](V, out, await attestation(attester, S, u2.address, 0), T)).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(swap.connect(u2)[WD_P](V, out, await attestation(attester, S, u2.address, 1), T)).to.emit(swap, "InstantWithdrawPartner");

    // limit, pause and balance checks still apply
    await expect(swap.connect(u1)[DEP_P](V, 1001n, "0x", T)).to.be.revertedWithCustomError(swap, "OverLimit");
    // tokens of another vault are refused
    const tokenSR = await proxiedInit(owner, "PartnerShareToken", ["Partner SR", "pSR", await vSR.getAddress(), partner.address, feeTo.address]);
    await vSR.setPartnerToken(await tokenSR.getAddress(), true);
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", await tokenSR.getAddress())).to.be.revertedWithCustomError(swap, "BadPartnerToken");
    await expect(swap.connect(u1)[WD_P](V, 10n, "0x", await tokenSR.getAddress())).to.be.revertedWithCustomError(swap, "BadPartnerToken");
    await swap.sweep(await share.getAddress(), owner.address, await share.balanceOf(S));
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "InsufficientInventory");
    await swap.setPaused(true);
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "Paused");
    // a token the owner disabled is refused (vault registration unchanged)
    await swap.setPaused(false);
    await swap.setPartnerToken(T, false);
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "PartnerTokenOff");
    await expect(swap.connect(u1)[WD_P](V, 10n, "0x", T)).to.be.revertedWithCustomError(swap, "PartnerTokenOff");
    await swap.setPartnerToken(T, true);
    // a token removed from the vault is refused again
    await vJR.setPartnerToken(T, false);
    await expect(swap.connect(u1)[DEP_P](V, 100n, "0x", T)).to.be.revertedWithCustomError(swap, "BadPartnerToken");
  });

  it("partner path: a token that moves no shares, or re-enters during unwrap, takes nothing out", async () => {
    const [, , , , , partner] = await ethers.getSigners();
    const evil = await (await ethers.getContractFactory("MockReentrantPartnerToken")).deploy(V, partner.address, await share.getAddress(), S);
    const E = await evil.getAddress();
    await vJR.setPartnerToken(E, true);
    await swap.setPartnerToken(E, true);
    const [a0, s0] = [await asset.balanceOf(S), await share.balanceOf(S)];

    // refused when wrap takes no shares or unwrap returns none
    await expect(swap.connect(u1).instantDepositPartner(V, 100n, "0x", E)).to.be.revertedWithCustomError(swap, "WrapMismatch");
    await expect(swap.connect(u1).instantWithdrawPartner(V, 100n, "0x", E)).to.be.revertedWithCustomError(swap, "WrapMismatch");

    // a token that re-enters during unwrap and returns shares once: without the lock, the inner and outer calls would both pass on the same balance increase and pay assets twice
    await evil.setMode(1);
    await dojang.set(E, ID, true);
    await share.connect(u1).transfer(E, 100n);
    await expect(swap.connect(u1).instantWithdrawPartner(V, 100n, "0x", E)).to.be.revertedWithCustomError(swap, "Reentered");
    expect([await asset.balanceOf(S), await share.balanceOf(S)]).to.deep.equal([a0, s0]);

    // the lock is released when the call ends
    await expect(swap.connect(u1)[DEP](V, 100n)).to.emit(swap, "InstantDeposit");
    await expect(swap.connect(u1)[DEP](V, 100n)).to.emit(swap, "InstantDeposit");
  });
});
