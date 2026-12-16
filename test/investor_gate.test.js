const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");
const { proxiedInit } = require("./helpers/diamond");
const { hubSpokeFixture, PID } = require("./helpers/hubspoke");

// InvestorGate on vaults: whitelisted and Dojang-verified wallets use the plain 3-argument ERC-7540 calls; anyone else
// needs a partner attestation (bytes data). The share token has no restrictions.
describe("investor gate", () => {
  let owner, u1, u2, payee, attester, partner, vSR, vJR, share, gate, dojang, G, val, mgr, adapter, pump, claimDep;
  const ID = ethers.id("upbit");
  const abi = ethers.AbiCoder.defaultAbiCoder();
  const DEP = "requestDeposit(uint256,address,address,bytes)";
  const RED = "requestRedeem(uint256,address,address,bytes)";

  beforeEach(async () => {
    ({ owner, u1, u2, vSR, vJR, val, mgr, adapter, pump, claimDep } = await hubSpokeFixture());
    [, , , payee, attester, partner] = await ethers.getSigners();
    share = await ethers.getContractAt("ShareToken1404", await vJR.share());
    await share.setHook(ethers.ZeroAddress); // open the share; eligibility is checked only by the vault gate
    gate = await proxiedInit(owner, "InvestorGate", [owner.address]);
    G = await gate.getAddress();
    dojang = await (await ethers.getContractFactory("MockDojangKyc")).deploy();
    await gate.setVault(await vJR.getAddress(), true, ethers.ZeroAddress, ethers.ZeroHash);
    await vJR.setGate(G);
  });

  // Partner-issued EIP-712 attestation on the gate domain: Investor(vault, investor, action, expiry, nonce).
  // action 0 = deposit, 1 = redeem. data = abi.encode(Attestation, sig)
  async function attestation(signer, vault, investor, { action, expiry, nonce } = {}) {
    const a = { vault, investor, action: action ?? 0, expiry: expiry ?? (await time.latest()) + 600, nonce: nonce ?? ethers.hexlify(ethers.randomBytes(32)) };
    const domain = { name: "Mulle InvestorGate", version: "1", chainId: (await ethers.provider.getNetwork()).chainId, verifyingContract: G };
    const types = { Investor: [{ name: "vault", type: "address" }, { name: "investor", type: "address" }, { name: "action", type: "uint8" }, { name: "expiry", type: "uint64" }, { name: "nonce", type: "bytes32" }] };
    const sig = await signer.signTypedData(domain, types, a);
    return abi.encode(["tuple(address vault,address investor,uint8 action,uint64 expiry,bytes32 nonce)", "bytes"], [a, sig]);
  }

  it("gated vault: whitelist and Dojang pass the plain 7540 call, everyone else is NotAllowed; a vault with no gate and no share hook is closed", async () => {
    await expect(vJR.connect(u1).requestDeposit(100n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed").withArgs(u1.address);
    await expect(vJR.connect(u1)[DEP](100n, u1.address, u1.address, "0x")).to.be.revertedWithCustomError(gate, "NotAllowed"); // empty data behaves like the 3-argument call
    expect(await gate.isAllowed(await vJR.getAddress(), u1.address)).to.equal(false);

    // owner-managed whitelist
    await expect(gate.connect(u1).setAllowed(await vJR.getAddress(), [u1.address], true)).to.be.revertedWithCustomError(gate, "NotOwner");
    await gate.setAllowed(await vJR.getAddress(), [u1.address], true);
    expect(await gate.isAllowed(await vJR.getAddress(), u1.address)).to.equal(true);
    await expect(vJR.connect(u1).requestDeposit(100n, u1.address, u1.address)).to.emit(vJR, "DepositRequest");
    await gate.setAllowed(await vJR.getAddress(), [u1.address], false);
    await expect(vJR.connect(u1).requestDeposit(100n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed");

    // Dojang (GIWA): with a registry and attesterId set on the vault, wallets where isVerified is true pass
    await gate.setVault(await vJR.getAddress(), true, await dojang.getAddress(), ID);
    await expect(vJR.connect(u2).requestDeposit(100n, u2.address, u2.address)).to.be.revertedWithCustomError(gate, "NotAllowed");
    await dojang.set(u2.address, ethers.id("other"), true); // a different attesterId does not count
    await expect(vJR.connect(u2).requestDeposit(100n, u2.address, u2.address)).to.be.revertedWithCustomError(gate, "NotAllowed");
    await dojang.set(u2.address, ID, true);
    expect(await gate.isAllowed(await vJR.getAddress(), u2.address)).to.equal(true);
    await expect(vJR.connect(u2).requestDeposit(100n, u2.address, u2.address)).to.emit(vJR, "DepositRequest");

    // a vault without a gate (SR) still uses the share hook (u1 is on the hook's whitelist)
    expect(await vSR.gate()).to.equal(ethers.ZeroAddress);
    await expect(vSR.connect(u1).requestDeposit(100n, u1.address, u1.address)).to.emit(vSR, "DepositRequest");

    // who can set the gate
    await expect(vJR.connect(u1).setGate(ethers.ZeroAddress)).to.be.revertedWithCustomError(vJR, "NotManagerOwner");
    await vJR.setGate(ethers.ZeroAddress); // a vault with neither a share hook nor a gate rejects requests
    await expect(vJR.connect(u1).requestDeposit(100n, u1.address, u1.address)).to.be.revertedWithCustomError(mgr, "NoInvestorCheck");
  });

  it("partner attestation: single-use, bound to vault and investor, expiry is the signature's own lifetime", async () => {
    const V = await vJR.getAddress();
    await expect(gate.connect(u1).setPartnerKey(attester.address, partner.address)).to.be.revertedWithCustomError(gate, "NotOwner");
    await gate.setPartnerKey(attester.address, partner.address);

    const d1 = await attestation(attester, V, u1.address);
    await expect(vJR.connect(u1)[DEP](300n, u1.address, u1.address, d1)).to.emit(vJR, "DepositRequest");
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, d1)).to.be.revertedWithCustomError(gate, "NonceUsed");

    // another investor, another vault, expired, unknown signer
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, await attestation(attester, V, u2.address))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, await attestation(attester, await vSR.getAddress(), u1.address))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, await attestation(attester, V, u1.address, { expiry: (await time.latest()) - 1 }))).to.be.revertedWithCustomError(gate, "AttestationExpired");
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, await attestation(payee, V, u1.address))).to.be.revertedWithCustomError(gate, "BadAttester");
    // wrong action: a redeem attestation (action 1) cannot be used to deposit
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, await attestation(attester, V, u1.address, { action: 1 }))).to.be.revertedWithCustomError(gate, "AttestationMismatch");

    // the attested investor is the controller for deposits and the owner for redeems; an unregistered caller cannot consume a nonce
    const d2 = await attestation(attester, V, u1.address);
    await expect(gate.connect(payee).check(u1.address, 0, d2)).to.be.revertedWithCustomError(gate, "NotVault");
    await expect(vJR.connect(u1)[DEP](200n, u1.address, u1.address, d2)).to.emit(vJR, "DepositRequest"); // the nonce was not consumed above

    // removing the key rejects its attestations, including unexpired ones (key compromise response)
    const d3 = await attestation(attester, V, u1.address);
    await gate.setPartnerKey(attester.address, ethers.ZeroAddress);
    await expect(vJR.connect(u1)[DEP](1n, u1.address, u1.address, d3)).to.be.revertedWithCustomError(gate, "BadAttester");
  });

  async function settleRound(sid, spokeNav) {
    await val.trySettle(PID);
    await pump();
    await adapter.setNav(spokeNav);
    await mgr.respond(PID, sid);
    await pump();
    await val.continueFinalize(PID, 10);
    await pump();
  }

  it("redeem needs the owner's attestation; claims need nothing; the open share moves to any wallet", async () => {
    const V = await vJR.getAddress();
    await gate.setPartnerKey(attester.address, partner.address);
    await vJR.connect(u1)[DEP](500n, u1.address, u1.address, await attestation(attester, V, u1.address));
    await pump();
    await settleRound(1, 0n);
    await claimDep(vJR, u1); // claims need no attestation
    expect(await share.balanceOf(u1.address)).to.equal(500n);
    await share.connect(u1).transfer(payee.address, 100n); // no hook, so shares can move to a non-whitelisted wallet
    expect(await share.balanceOf(payee.address)).to.equal(100n);

    await share.connect(u1).approve(V, 400n);
    await expect(vJR.connect(u1).requestRedeem(400n, u1.address, u1.address)).to.be.revertedWithCustomError(gate, "NotAllowed");
    await expect(vJR.connect(u1)[RED](400n, u1.address, u1.address, await attestation(attester, V, u2.address, { action: 1 }))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    // a deposit attestation (action 0) cannot be used to redeem
    await expect(vJR.connect(u1)[RED](400n, u1.address, u1.address, await attestation(attester, V, u1.address))).to.be.revertedWithCustomError(gate, "AttestationMismatch");
    await expect(vJR.connect(u1)[RED](400n, u1.address, u1.address, await attestation(attester, V, u1.address, { action: 1 }))).to.emit(vJR, "RedeemRequest");
    await pump();
    await settleRound(2, 502n); // adapter = 500 deposit + 2 seed. The redeem is approved in the next settle, after the close ROUTE withdraws payout funds (404)
    await settleRound(3, 98n);
    await expect(vJR.connect(u1)["redeem(uint256,address,address)"](await vJR.claimableRedeemRequest(0, u1.address), u1.address, u1.address)).to.emit(vJR, "Withdraw");
  });
});
