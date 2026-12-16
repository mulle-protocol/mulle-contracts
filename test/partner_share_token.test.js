const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");
const { proxiedInit } = require("./helpers/diamond");
const { hubSpokeFixture, PID } = require("./helpers/hubspoke");

// PartnerShareToken: per-partner wrapped share token. Deposits, claims and redeems use the same ERC-7540 functions as
// TrancheVault; the partner's volume is the token's total supply.
describe("partner share token", () => {
  let fx, owner, u1, u2, feeTo, attester, partner, vSR, vJR, share, asset, gate, G, V, T, token, val, mgr, adapter, pump, dep, claimDep;
  const abi = ethers.AbiCoder.defaultAbiCoder();
  const DEP3 = "requestDeposit(uint256,address,address)";
  const DEP4 = "requestDeposit(uint256,address,address,bytes)";
  const CLAIM = "deposit(uint256,address,address)";
  const RED3 = "requestRedeem(uint256,address,address)";
  const RED4 = "requestRedeem(uint256,address,address,bytes)";

  beforeEach(async () => {
    fx = await hubSpokeFixture();
    ({ owner, u1, u2, vSR, vJR, asset, val, mgr, adapter, pump, dep, claimDep } = fx);
    [, , , feeTo, attester, partner] = await ethers.getSigners();
    V = await vJR.getAddress();
    share = await ethers.getContractAt("ShareToken1404", await vJR.share());
    await share.setHook(ethers.ZeroAddress);
    gate = await proxiedInit(owner, "InvestorGate", [owner.address]);
    G = await gate.getAddress();
    await gate.setVault(V, true, ethers.ZeroAddress, ethers.ZeroHash);
    await gate.setPartnerKey(attester.address, partner.address);
    await vJR.setGate(G);

    token = await proxiedInit(owner, "PartnerShareToken", ["Partner JR", "pJR", V, partner.address, feeTo.address]);
    T = await token.getAddress();
    await vJR.setPartnerToken(T, true);
    for (const u of [u1, u2]) await asset.connect(u).approve(T, ethers.MaxUint256);
  });

  // action 0 = deposit, 1 = redeem
  async function attestation(investor, action = 0, key = attester) {
    const a = { vault: V, investor, action, expiry: (await time.latest()) + 600, nonce: ethers.hexlify(ethers.randomBytes(32)) };
    const domain = { name: "Mulle InvestorGate", version: "1", chainId: (await ethers.provider.getNetwork()).chainId, verifyingContract: G };
    const types = { Investor: [{ name: "vault", type: "address" }, { name: "investor", type: "address" }, { name: "action", type: "uint8" }, { name: "expiry", type: "uint64" }, { name: "nonce", type: "bytes32" }] };
    return abi.encode(["tuple(address vault,address investor,uint8 action,uint64 expiry,bytes32 nonce)", "bytes"], [a, await key.signTypedData(domain, types, a)]);
  }

  async function settleRound(sid, spokeNav) {
    await val.trySettle(PID);
    await pump();
    await adapter.setNav(spokeNav);
    await mgr.respond(PID, sid);
    await pump();
    await val.continueFinalize(PID, 10);
    await pump();
  }

  it("deposit, claim, transfer and redeem through the token; volume is the token supply", async () => {
    expect(await token.asset()).to.equal(await asset.getAddress());
    expect(await token.share()).to.equal(T);
    expect(await token.decimals()).to.equal(await share.decimals());

    await expect(token.connect(u1)[DEP4](500n, u1.address, u1.address, await attestation(u1.address)))
      .to.emit(token, "DepositRequest").and.to.emit(vJR, "DepositRequest");
    expect(await token.pendingDepositRequest(0, u1.address)).to.equal(500n);
    await pump();
    await settleRound(1, 0n);

    // claim: the token contract receives the origin shares and mints wrapped tokens to the investor
    await token.connect(u1)[CLAIM](await token.claimableDepositRequest(0, u1.address), u1.address, u1.address);
    expect(await token.balanceOf(u1.address)).to.equal(500n);
    expect(await share.balanceOf(T)).to.equal(500n);
    expect(await share.balanceOf(u1.address)).to.equal(0n);
    const [ps, units] = await vJR.partnerUnits();
    expect(ps).to.deep.equal([partner.address]);
    expect(units).to.deep.equal([500n]);

    // transfers do not change the supply
    await token.connect(u1).transfer(u2.address, 100n);
    expect(await token.totalSupply()).to.equal(500n);

    // redeem requests are also gated, on the controller: without an attestation only whitelisted wallets pass, and the
    // attestation must be for redeem (action 1)
    await expect(token.connect(u1)[RED3](400n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed").withArgs(u1.address);
    await expect(token.connect(u1)[RED4](400n, u1.address, u1.address, await attestation(u1.address))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(token.connect(u1)[RED4](400n, u1.address, u1.address, await attestation(u2.address, 1))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    expect(await token.totalSupply()).to.equal(500n); // rejected requests burn nothing
    // wrapped tokens are burned and the origin shares go into a vault redeem request
    await expect(token.connect(u1)[RED4](400n, u1.address, u1.address, await attestation(u1.address, 1))).to.emit(vJR, "RedeemRequest");
    expect(await token.totalSupply()).to.equal(100n);
    // a holder who received tokens by transfer redeems with their own attestation
    await expect(token.connect(u2)[RED4](100n, u2.address, u2.address, await attestation(u2.address, 1))).to.emit(vJR, "RedeemRequest");
    expect(await token.totalSupply()).to.equal(0n);
    expect(await share.balanceOf(T)).to.equal(0n);
    await pump();
    await settleRound(2, 502n);
    await settleRound(3, 0n);
    const before = await asset.balanceOf(u1.address);
    await expect(token.connect(u1).redeem(await token.claimableRedeemRequest(0, u1.address), u1.address, u1.address)).to.emit(token, "Withdraw");
    expect(await asset.balanceOf(u1.address)).to.be.gt(before);
  });

  it("only the controller or its operator can act through the token", async () => {
    await token.connect(u1)[DEP4](500n, u1.address, u1.address, await attestation(u1.address));
    await pump();
    await settleRound(1, 0n);
    const claimable = await token.claimableDepositRequest(0, u1.address);

    // cannot claim or request for another controller, through the token or directly on the vault
    await expect(token.connect(u2)[CLAIM](claimable, u2.address, u1.address)).to.be.revertedWithCustomError(token, "NotController");
    await expect(vJR.connect(u2)[CLAIM](claimable, u2.address, u1.address)).to.be.revertedWithCustomError(vJR, "NotController");
    await expect(token.connect(u2)[DEP4](1n, u1.address, u2.address, await attestation(u1.address))).to.be.revertedWithCustomError(token, "InvalidController");
    await expect(token.connect(u2)[DEP4](1n, u1.address, u1.address, await attestation(u1.address))).to.be.revertedWithCustomError(token, "NotOwner");

    // an operator can claim on the controller's behalf
    await token.connect(u1).setOperator(u2.address, true);
    await token.connect(u2)[CLAIM](claimable, u1.address, u1.address);
    expect(await token.balanceOf(u1.address)).to.equal(500n);

    await token.connect(u1).setOperator(u2.address, false);
    await expect(token.connect(u2)[RED3](1n, u2.address, u1.address)).to.be.revertedWithCustomError(token, "NotOwner");
    await expect(token.connect(u2).redeem(1n, u2.address, u1.address)).to.be.revertedWithCustomError(token, "NotController");
    await expect(token.connect(u2).withdraw(1n, u2.address, u1.address)).to.be.revertedWithCustomError(token, "NotController");
  });

  it("registration: Manager owner only, bound to the vault, and required for the controller path", async () => {
    await expect(vJR.connect(u1).setPartnerToken(T, false)).to.be.revertedWithCustomError(vJR, "NotManagerOwner");
    const other = await proxiedInit(owner, "PartnerShareToken", ["Partner SR", "pSR", await vSR.getAddress(), partner.address, feeTo.address]);
    await expect(vJR.setPartnerToken(await other.getAddress(), true)).to.be.revertedWithCustomError(vJR, "BadPartnerToken");

    // an unregistered token cannot name the investor as controller
    await vJR.setPartnerToken(T, false);
    expect(await vJR.partnerTokens()).to.deep.equal([]);
    await expect(token.connect(u1)[DEP4](500n, u1.address, u1.address, await attestation(u1.address))).to.be.revertedWithCustomError(vJR, "InvalidController");
    await vJR.setPartnerToken(T, true);
    await vJR.setPartnerToken(T, true); // registering twice keeps one entry
    expect(await vJR.partnerTokens()).to.deep.equal([T]);

    await expect(token.connect(u1).setFeeRecipient(u1.address)).to.be.revertedWithCustomError(token, "NotManagerOwner");
    await expect(token.setFeeRecipient(u2.address)).to.emit(token, "FeeRecipientSet").withArgs(u2.address);
    expect(await token.feeRecipient()).to.equal(u2.address);
  });

  it("3-arg requestDeposit and requestRedeem pass only for a wallet on the gate whitelist", async () => {
    await expect(token.connect(u1)[DEP3](100n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed").withArgs(u1.address);
    await gate.setAllowed(V, [u1.address], true);
    await expect(token.connect(u1)[DEP3](100n, u1.address, u1.address)).to.emit(vJR, "DepositRequest");
    await pump();
    await settleRound(1, 0n);
    await token.connect(u1)[CLAIM](100n, u1.address, u1.address);
    // a non-whitelisted holder cannot redeem without an attestation; a whitelisted wallet passes with the 3-argument call
    await token.connect(u1).transfer(u2.address, 40n);
    await expect(token.connect(u2)[RED3](40n, u2.address, u2.address)).to.be.revertedWithCustomError(gate, "NotAllowed").withArgs(u2.address);
    await expect(token.connect(u1)[RED3](60n, u1.address, u1.address)).to.emit(vJR, "RedeemRequest");
  });

  it("wrap and unwrap are 1:1 and open to any holder of the origin share", async () => {
    await gate.setAllowed(V, [u2.address], true);
    await dep(vJR, u2, 300n); // deposit directly into the vault
    await pump();
    await settleRound(1, 0n);
    await claimDep(vJR, u2);
    expect(await share.balanceOf(u2.address)).to.equal(300n);

    await share.connect(u2).approve(T, 300n);
    await expect(token.connect(u2).wrap(200n, u1.address)).to.emit(token, "Wrapped").withArgs(u2.address, u1.address, 200n);
    expect(await token.balanceOf(u1.address)).to.equal(200n);
    expect(await share.balanceOf(T)).to.equal(200n);
    expect((await vJR.partnerUnits())[1]).to.deep.equal([200n]);

    await expect(token.connect(u1).unwrap(50n, u2.address)).to.emit(token, "Unwrapped").withArgs(u1.address, u2.address, 50n);
    expect(await token.totalSupply()).to.equal(150n);
    expect(await share.balanceOf(T)).to.equal(150n);
    expect(await share.balanceOf(u2.address)).to.equal(150n);
    await expect(token.connect(u2).unwrap(1n, u2.address)).to.be.reverted; // no wrapped tokens
    await expect(token.connect(u1).wrap(0n, u1.address)).to.be.revertedWithCustomError(token, "ZeroAmount");
  });

  it("a signed request passes only where its key's partner belongs: partner key through its token, direct partner key at the vault", async () => {
    const [, , , , , , mulleKey, mulle] = await ethers.getSigners();
    const DEPV = "requestDeposit(uint256,address,address,bytes)";
    await gate.setPartnerKey(mulleKey.address, mulle.address);
    await asset.connect(u1).approve(V, ethers.MaxUint256);

    // directPartner unset: direct vault requests are not matched (any registered key passes). The token path always
    // requires the token's own partner key
    await expect(vJR.connect(u1)[DEPV](100n, u1.address, u1.address, await attestation(u1.address, 0))).to.emit(vJR, "DepositRequest");
    await expect(token.connect(u1)[DEP4](100n, u1.address, u1.address, await attestation(u1.address, 0, mulleKey)))
      .to.be.revertedWithCustomError(vJR, "ChannelMismatch");

    await expect(gate.connect(u1).setDirectPartner(mulle.address)).to.be.revertedWithCustomError(gate, "NotOwner");
    await expect(gate.setDirectPartner(mulle.address)).to.emit(gate, "DirectPartnerSet").withArgs(mulle.address);

    // deposit: partner key rejected at the vault, direct partner key accepted at the vault, partner key accepted through the token
    await expect(vJR.connect(u1)[DEPV](100n, u1.address, u1.address, await attestation(u1.address, 0)))
      .to.be.revertedWithCustomError(vJR, "ChannelMismatch");
    await expect(vJR.connect(u1)[DEPV](100n, u1.address, u1.address, await attestation(u1.address, 0, mulleKey))).to.emit(vJR, "DepositRequest");
    await expect(token.connect(u1)[DEP4](300n, u1.address, u1.address, await attestation(u1.address, 0))).to.emit(vJR, "DepositRequest");
    await pump();
    await settleRound(1, 0n);
    await token.connect(u1)[CLAIM](500n, u1.address, u1.address); // all 500 approved shares as wrapped tokens
    await token.connect(u1).unwrap(200n, u1.address);
    await share.connect(u1).approve(V, ethers.MaxUint256);

    // redeems follow the same rule
    await expect(token.connect(u1)[RED4](100n, u1.address, u1.address, await attestation(u1.address, 1, mulleKey)))
      .to.be.revertedWithCustomError(vJR, "ChannelMismatch");
    await expect(vJR.connect(u1)[RED4](100n, u1.address, u1.address, await attestation(u1.address, 1)))
      .to.be.revertedWithCustomError(vJR, "ChannelMismatch");
    await expect(token.connect(u1)[RED4](100n, u1.address, u1.address, await attestation(u1.address, 1))).to.emit(vJR, "RedeemRequest");
    await expect(vJR.connect(u1)[RED4](100n, u1.address, u1.address, await attestation(u1.address, 1, mulleKey))).to.emit(vJR, "RedeemRequest");

    // requests without an attestation (whitelist) are not matched
    await gate.setAllowed(V, [u1.address], true);
    await expect(token.connect(u1)[RED3](50n, u1.address, u1.address)).to.emit(vJR, "RedeemRequest");
    await expect(vJR.connect(u1)[RED3](50n, u1.address, u1.address)).to.emit(vJR, "RedeemRequest");
  });

  it("accounting edges: direct claims to the token, mixed direct and token deposits, unregistering with supply outstanding", async () => {
    await gate.setAllowed(V, [u1.address, u2.address], true);

    // deposit directly and claim with the token as receiver: origin shares accumulate in the token but no wrapped tokens
    // are minted (supply unchanged)
    await dep(vJR, u2, 300n);
    // the same wallet mixes direct vault deposits and token deposits
    await dep(vJR, u1, 100n);
    await token.connect(u1)[DEP3](200n, u1.address, u1.address);
    await pump();
    await settleRound(1, 0n);
    await vJR.connect(u2)[CLAIM](await vJR.claimableDepositRequest(0, u2.address), T, u2.address);
    expect(await share.balanceOf(T)).to.equal(300n);
    expect(await token.totalSupply()).to.equal(0n);
    expect(await token.balanceOf(u2.address)).to.equal(0n);

    // claiming through the token mints wrapped tokens for all of the wallet's approved deposits, including direct ones
    expect(await token.claimableDepositRequest(0, u1.address)).to.equal(300n);
    await token.connect(u1)[CLAIM](300n, u1.address, u1.address);
    expect(await token.balanceOf(u1.address)).to.equal(300n);
    expect(await token.totalSupply()).to.equal(300n);
    expect(await share.balanceOf(T)).to.equal(600n); // origin shares held >= supply

    // unregistering blocks the token path, but holders can unwrap and redeem directly at the vault
    await token.connect(u1)[DEP3](50n, u1.address, u1.address); // pending deposit made before unregistering
    await pump();
    await vJR.setPartnerToken(T, false);
    // after unregistering, the vault checks the token contract itself (the share holder)
    await expect(token.connect(u1)[RED3](100n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed").withArgs(T);
    await token.connect(u1).unwrap(300n, u1.address);
    expect(await share.balanceOf(u1.address)).to.equal(300n);
    await share.connect(u1).approve(V, 300n);
    await expect(vJR.connect(u1).requestRedeem(300n, u1.address, u1.address)).to.emit(vJR, "RedeemRequest");
    // a deposit made through the token before unregistering is claimed directly at the vault (origin shares)
    await settleRound(2, 652n);
    await expect(token.connect(u1)[CLAIM](50n, u1.address, u1.address)).to.be.revertedWithCustomError(vJR, "NotController");
    await vJR.connect(u1)[CLAIM](50n, u1.address, u1.address);
    expect(await share.balanceOf(u1.address)).to.be.gt(0n); // the price moved, so 50 assets is not 50 shares
    expect(await token.totalSupply()).to.equal(0n);
  });

  it("the Manager owner can rename a tranche share; balances and supply stay as they are", async () => {
    await gate.setAllowed(V, [u1.address], true);
    await dep(vJR, u1, 100n);
    await pump();
    await settleRound(1, 0n);
    await claimDep(vJR, u1);
    const supply = await share.totalSupply();
    await expect(share.connect(u1).setNameSymbol("X", "X")).to.be.revertedWithCustomError(share, "NotOwner");
    await expect(share.setNameSymbol("", "MTJ")).to.be.revertedWithCustomError(share, "EmptyName");
    await expect(share.setNameSymbol("Mulle Testnet Junior", "")).to.be.revertedWithCustomError(share, "EmptyName");
    await expect(share.setNameSymbol("Mulle Testnet Junior", "MTJ")).to.emit(share, "NameSymbolSet").withArgs("Mulle Testnet Junior", "MTJ");
    expect([await share.name(), await share.symbol()]).to.deep.equal(["Mulle Testnet Junior", "MTJ"]);
    expect(await share.totalSupply()).to.equal(supply);
    expect(await share.balanceOf(u1.address)).to.equal(100n);
    expect(await vJR.share()).to.equal(await share.getAddress());
  });

  it("share transfer hook: the token must be allowed as a holder, otherwise the claim through it reverts", async () => {
    const { wl } = fx;
    await share.setHook(await wl.getAddress()); // u1 and u2 are allowed by the fixture; the token is not
    await token.connect(u1)[DEP4](500n, u1.address, u1.address, await attestation(u1.address));
    await pump();
    await settleRound(1, 0n);
    await expect(token.connect(u1)[CLAIM](500n, u1.address, u1.address)).to.be.reverted;
    await wl.setAllowed(V, [T], true);
    await token.connect(u1)[CLAIM](500n, u1.address, u1.address);
    expect(await token.balanceOf(u1.address)).to.equal(500n);
  });

  it("deposit fee: a slice of the requested assets goes to the fee address, only the rest is requested", async () => {
    const MGR = await mgr.getAddress();
    await expect(vJR.connect(u1).setDepositFee(100, feeTo.address)).to.be.revertedWithCustomError(vJR, "NotManagerOwner");
    await expect(vJR.setDepositFee(1001, feeTo.address)).to.be.revertedWithCustomError(vJR, "BadFee");
    for (const to of [ethers.ZeroAddress, V, MGR]) {
      await expect(vJR.setDepositFee(100, to)).to.be.revertedWithCustomError(vJR, "BadFee");
      await expect(vJR.setWithdrawFee(100, to)).to.be.revertedWithCustomError(vJR, "BadFee");
    }
    await expect(vJR.setDepositFee(100, feeTo.address)).to.emit(vJR, "DepositFeeSet").withArgs(100, feeTo.address); // 1%

    // directly at the vault
    const DEPV = "requestDeposit(uint256,address,address,bytes)";
    const before = await asset.balanceOf(u1.address);
    await expect(vJR.connect(u1)[DEPV](1000n, u1.address, u1.address, await attestation(u1.address)))
      .to.emit(vJR, "DepositFee").withArgs(u1.address, feeTo.address, 10n)
      .and.to.emit(vJR, "DepositRequest").withArgs(u1.address, u1.address, 0n, u1.address, 990n);
    expect(before - (await asset.balanceOf(u1.address))).to.equal(1000n); // the payer still pays the full amount
    expect(await asset.balanceOf(feeTo.address)).to.equal(10n);
    expect(await vJR.pendingDepositRequest(0, u1.address)).to.equal(990n);

    // through the partner token: the fee comes out of what the token pulled, and no allowance or balance is left on it
    await token.connect(u2)[DEP4](1000n, u2.address, u2.address, await attestation(u2.address));
    expect(await asset.balanceOf(feeTo.address)).to.equal(20n);
    expect(await asset.allowance(T, V)).to.equal(0n);
    expect(await asset.balanceOf(T)).to.equal(0n);
    expect(await vJR.pendingDepositRequest(0, u2.address)).to.equal(990n);

    await pump();
    await settleRound(1, 0n);
    expect(await vJR.maxDeposit(u1.address)).to.equal(990n);
    await claimDep(vJR, u1);
    expect(await share.balanceOf(u1.address)).to.equal(990n);
    await token.connect(u2)[CLAIM](await token.claimableDepositRequest(0, u2.address), u2.address, u2.address);
    expect(await token.balanceOf(u2.address)).to.equal(990n);

    // an amount whose fee rounds down to 0 is requested in full with no DepositFee (3-arg requests need the gate whitelist)
    await gate.setAllowed(V, [u1.address], true);
    await expect(vJR.connect(u1)[DEP3](99n, u1.address, u1.address)).to.not.emit(vJR, "DepositFee");
    expect(await vJR.pendingDepositRequest(0, u1.address)).to.equal(99n);
    await pump();
    await settleRound(2, 1980n);
    await claimDep(vJR, u1);

    // back to 0: the full amount is requested
    await vJR.setDepositFee(0, ethers.ZeroAddress);
    await vJR.connect(u1)[DEPV](1000n, u1.address, u1.address, await attestation(u1.address));
    expect(await vJR.pendingDepositRequest(0, u1.address)).to.equal(1000n);
    expect(await asset.balanceOf(feeTo.address)).to.equal(20n);
  });
});
