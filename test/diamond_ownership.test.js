const { expect } = require("chai");
const { ethers } = require("hardhat");
const { deployHubValuation } = require("./helpers/diamond");

// Two-step ownership transfer of the diamond (OwnershipFacet, shared by hub Valuation and spoke Manager).
describe("diamond two-step ownership", () => {
  it("transfers only after the pending owner accepts; zero cancels; others cannot accept", async () => {
    const [owner, next, other] = await ethers.getSigners();
    const { val } = await deployHubValuation(owner);
    await expect(val.connect(other).transferOwnership(next.address)).to.be.reverted; // LibDiamond.enforceIsContractOwner
    await expect(val.transferOwnership(next.address)).to.emit(val, "OwnershipTransferStarted").withArgs(owner.address, next.address);
    expect(await val.owner()).to.equal(owner.address);
    expect(await val.pendingOwner()).to.equal(next.address);
    await expect(val.connect(other).acceptOwnership()).to.be.revertedWithCustomError(val, "NotPendingOwner");
    await val.transferOwnership(ethers.ZeroAddress); // cancel
    expect(await val.pendingOwner()).to.equal(ethers.ZeroAddress);
    await expect(val.connect(next).acceptOwnership()).to.be.revertedWithCustomError(val, "NotPendingOwner");
    await val.transferOwnership(next.address);
    await expect(val.connect(next).acceptOwnership()).to.emit(val, "OwnershipTransferred").withArgs(owner.address, next.address);
    expect(await val.owner()).to.equal(next.address);
    expect(await val.pendingOwner()).to.equal(ethers.ZeroAddress);
    await expect(val.transferOwnership(other.address)).to.be.reverted; // the previous owner has lost access
  });
});
