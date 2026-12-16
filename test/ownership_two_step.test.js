const { expect } = require("chai");
const { ethers } = require("hardhat");
const { linkedFactory } = require("./helpers/link");

// Two-step owner transfer of adapters and hooks (transferOwnership -> acceptOwnership; zero cancels) and adapter keeper sets.
const Z = ethers.ZeroAddress;

async function proxied(owner, name, args) {
  const F = await linkedFactory(name);
  const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
  await proxy.upgradeToAndCall(await (await F.deploy()).getAddress(), F.interface.encodeFunctionData("initialize", args));
  return F.attach(await proxy.getAddress());
}

async function setup() {
  const [owner, next, other, k1, k2] = await ethers.getSigners();
  const usdc = await (await ethers.getContractFactory("MockERC20")).deploy();
  const U = await usdc.getAddress();
  const nest = await (await ethers.getContractFactory("MockNestVault")).deploy(U);
  const N = await nest.getAddress();
  const v4626 = await (await ethers.getContractFactory("MockVault4626")).deploy(U);
  const morpho = await (await ethers.getContractFactory("MockMorpho")).deploy();
  const oracle = await (await ethers.getContractFactory("MockVaultRateOracle")).deploy(N);
  const mp = { loanToken: U, collateralToken: N, oracle: await oracle.getAddress(), irm: Z, lltv: ethers.parseEther("0.86") };
  await morpho.createMarket(mp);
  const c = {
    loop: await proxied(owner, "NestMorphoLoopAdapter", [N, N, await morpho.getAddress(), mp]),
    nest: await proxied(owner, "NestVaultAdapter", [N, N]),
    reserve: await proxied(owner, "Erc4626VaultAdapter", [await v4626.getAddress()]),
    sponsor: await proxied(owner, "FeeSponsorHook", [U]),
    wl: await proxied(owner, "VaultWhitelistHook", [owner.address]),
  };
  return { owner, next, other, k1, k2, c };
}

// One owner-only call per contract, to check the old owner loses and the new owner gains access
const OWNER_CALL = {
  loop: (c, s) => c.connect(s).setMaxInstantFeePpm(1),
  nest: (c, s) => c.connect(s).setMaxInstantFeePpm(1),
  reserve: (c, s) => c.connect(s).setPayoutFirst(true),
  sponsor: (c, s) => c.connect(s).setClient(s.address, true),
  wl: (c, s) => c.connect(s).setWriter(s.address),
};

describe("two-step ownership — adapters & hooks", () => {
  for (const name of Object.keys(OWNER_CALL)) {
    it(name, async () => {
      const { owner, next, other, c: all } = await setup();
      const c = all[name], call = OWNER_CALL[name];
      expect(await c.owner()).to.equal(owner.address);

      await expect(c.connect(other).transferOwnership(other.address)).to.be.revertedWithCustomError(c, "NotOwner");
      await expect(c.transferOwnership(next.address)).to.emit(c, "OwnershipTransferStarted").withArgs(owner.address, next.address);
      expect(await c.pendingOwner()).to.equal(next.address);
      expect(await c.owner()).to.equal(owner.address); // unchanged while pending
      await expect(c.connect(other).acceptOwnership()).to.be.revertedWithCustomError(c, "NotPendingOwner");

      // cancel with zero; the pending owner can no longer accept
      await expect(c.transferOwnership(Z)).to.emit(c, "OwnershipTransferStarted").withArgs(owner.address, Z);
      await expect(c.connect(next).acceptOwnership()).to.be.revertedWithCustomError(c, "NotPendingOwner");

      await c.transferOwnership(next.address);
      await expect(c.connect(next).acceptOwnership()).to.emit(c, "OwnershipTransferred").withArgs(owner.address, next.address);
      expect(await c.owner()).to.equal(next.address);
      expect(await c.pendingOwner()).to.equal(Z);

      await expect(call(c, owner)).to.be.revertedWithCustomError(c, "NotOwner");
      await expect(c.transferOwnership(owner.address)).to.be.revertedWithCustomError(c, "NotOwner");
      await call(c, next);
    });
  }
});

describe("adapter keeper set", () => {
  it("NestMorphoLoopAdapter: add and remove several keepers; removed keepers lose access", async () => {
    const { owner, next, other, k1, k2, c } = await setup();
    const ad = c.loop;
    await expect(ad.connect(other).setKeeper(other.address, true)).to.be.revertedWithCustomError(ad, "NotOwner");
    await expect(ad.setKeeper(k1.address, true)).to.emit(ad, "KeeperSet").withArgs(k1.address, true);
    await expect(ad.setKeeper(k2.address, true)).to.emit(ad, "KeeperSet").withArgs(k2.address, true);
    expect(await ad.isKeeper(k1.address)).to.equal(true);
    expect(await ad.isKeeper(k2.address)).to.equal(true);
    // no debt: keepers pass the access check and get NoAction
    await expect(ad.connect(k1).leverDown(0)).to.be.revertedWithCustomError(ad, "NoAction");
    await expect(ad.connect(k2).leverDown(0)).to.be.revertedWithCustomError(ad, "NoAction");
    await expect(ad.connect(other).leverDown(0)).to.be.revertedWithCustomError(ad, "NotKeeper");
    await expect(ad.connect(other).leverUp("0x", 0)).to.be.revertedWithCustomError(ad, "NotKeeper");

    await expect(ad.setKeeper(k1.address, false)).to.emit(ad, "KeeperSet").withArgs(k1.address, false);
    expect(await ad.isKeeper(k1.address)).to.equal(false);
    await expect(ad.connect(k1).leverDown(0)).to.be.revertedWithCustomError(ad, "NotKeeper");
    await expect(ad.connect(k1).leverUp("0x", 0)).to.be.revertedWithCustomError(ad, "NotKeeper");
    await expect(ad.connect(k2).leverDown(0)).to.be.revertedWithCustomError(ad, "NoAction"); // the remaining keeper still has access

    // after an owner transfer the old owner also loses keeper access (the owner counts as a keeper)
    await ad.transferOwnership(next.address);
    await ad.connect(next).acceptOwnership();
    await expect(ad.connect(owner).leverDown(0)).to.be.revertedWithCustomError(ad, "NotKeeper");
    await expect(ad.connect(next).leverDown(0)).to.be.revertedWithCustomError(ad, "NoAction");
  });

  it("NestVaultAdapter: add and remove several keepers", async () => {
    const { other, k1, k2, c } = await setup();
    const ad = c.nest;
    await expect(ad.connect(other).setKeeper(other.address, true)).to.be.revertedWithCustomError(ad, "NotOwner");
    await expect(ad.setKeeper(k1.address, true)).to.emit(ad, "KeeperSet").withArgs(k1.address, true);
    await ad.setKeeper(k2.address, true);
    await ad.connect(k1).depositIdle("0x"); // idle is 0, returns 0 (access check passed)
    await ad.connect(k2).depositIdle("0x");
    await expect(ad.connect(other).depositIdle("0x")).to.be.revertedWithCustomError(ad, "NotKeeper");
    await ad.setKeeper(k1.address, false);
    expect(await ad.isKeeper(k1.address)).to.equal(false);
    await expect(ad.connect(k1).depositIdle("0x")).to.be.revertedWithCustomError(ad, "NotKeeper");
    await ad.connect(k2).depositIdle("0x");
  });
});
