const { expect } = require("chai");
let RND = 1n; // receiveReady round; payoutOwed is retried once per round
const { ethers } = require("hardhat");

// NestVaultAdapter with MockNestVault under a real MultichainAdapter.
describe("NestVaultAdapter under MultichainAdapter (MockNestVault)", () => {
  it("supply → depositIdle → instant SYNC → queue ASYNC → fulfill → receiveReady", async () => {
    const [owner] = await ethers.getSigners();
    const usdc = await (await ethers.getContractFactory("MockERC20")).deploy();
    const U = await usdc.getAddress();
    const nest = await (await ethers.getContractFactory("MockNestVault")).deploy(U);
    const N = await nest.getAddress();
    async function proxied(name, args) {
      const F = await ethers.getContractFactory(name);
      const impl = await F.deploy();
      const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
      await proxy.upgradeToAndCall(await impl.getAddress(), F.interface.encodeFunctionData("initialize", args));
      return F.attach(await proxy.getAddress());
    }
    const mc = await proxied("MultichainAdapter", [U, 11155111n, owner.address]); // owner acts as the Manager
    const ad = await proxied("NestVaultAdapter", [N, N]);
    const bond = await proxied("NamedMockAdapter", [U]);
    const M = await mc.getAddress(), A = await ad.getAddress();
    await ad.setController(M);
    await bond.setController(M);
    await mc.syncAllocation(1, [await bond.getAddress(), A], [5000, 5000]);

    await usdc.mint(owner.address, 10_000_000n);
    await usdc.approve(M, 10_000_000n);
    await mc.supplyAll(2_000_000n, ethers.ZeroHash);
    expect(await ad.totalAssets()).to.equal(1_000_000n); // idle, at face value

    await ad.depositIdle("0x"); // owner is also a keeper
    expect(await usdc.balanceOf(A)).to.equal(0n);
    expect(await nest.balanceOf(A)).to.equal(1_000_000n);

    // instant redeem: extra shares cover the fee so net received >= requested
    let b = await usdc.balanceOf(owner.address);
    await mc.withdrawPayout(200_000n, ethers.ZeroHash); // 100k from each adapter
    expect((await usdc.balanceOf(owner.address)) - b >= 200_000n).to.equal(true);
    expect(await mc.pendingWithdrawTicketCount()).to.equal(0n);

    // queued redeem: with instant redeem off, the Nest part becomes a ticket; receiveReady pays 0 before fulfillment
    await ad.setMaxInstantFeePpm(0);
    b = await usdc.balanceOf(owner.address);
    await mc.withdrawPayout(200_000n, ethers.ZeroHash);
    expect((await usdc.balanceOf(owner.address)) - b).to.equal(100_000n); // only the bond adapter's part is paid immediately
    expect(await mc.pendingWithdrawTicketCount()).to.equal(1n);
    await mc.receiveReady(RND++);
    expect(await mc.pendingWithdrawTicketCount()).to.equal(1n);

    await nest.fulfillRedeem(A, await nest.pendingRedeemRequest(0, A));
    b = await usdc.balanceOf(owner.address);
    await mc.receiveReady(RND++);
    const got = (await usdc.balanceOf(owner.address)) - b;
    expect(got >= 100_000n && got - 100_000n <= 2n).to.equal(true);
    expect(await mc.pendingWithdrawTicketCount()).to.equal(0n);

    // a rate increase is reflected in the valuation (input to MultichainAdapter NAV)
    const ta0 = await ad.totalAssets();
    await nest.setRate(ethers.parseUnits("1.1", 18));
    const ta = await ad.totalAssets();
    expect(ta).to.be.closeTo((ta0 * 11n) / 10n, 2n);
    expect((await ad.assetPositions())[0].amount).to.equal(ta);
  });

  it("a stranger's 1-share requestRedeem naming the adapter as controller does not stall its ticket", async () => {
    const [owner, attacker] = await ethers.getSigners();
    const usdc = await (await ethers.getContractFactory("MockERC20")).deploy();
    const U = await usdc.getAddress();
    const nest = await (await ethers.getContractFactory("MockNestVault")).deploy(U);
    const N = await nest.getAddress();
    const F = await ethers.getContractFactory("NestVaultAdapter");
    const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
    await proxy.upgradeToAndCall(await (await F.deploy()).getAddress(), F.interface.encodeFunctionData("initialize", [N, N]));
    const ad = F.attach(await proxy.getAddress());
    const A = await ad.getAddress();
    await ad.setController(owner.address); // owner acts as the MultichainAdapter
    await ad.setMaxInstantFeePpm(0);       // all redemptions are queued

    await usdc.mint(owner.address, 1_000_000n);
    await usdc.transfer(A, 1_000_000n);
    await ad.depositIdle("0x");
    await ad.requestWithdraw(200_000n, ethers.ZeroHash, owner.address, owner.address);
    const [reqId] = await ad.pendingWithdraws();
    const ours = await nest.pendingRedeemRequest(0, A);

    // attacker requests a 1-share redeem with controller = adapter, increasing the adapter's pending amount by 1
    await usdc.mint(attacker.address, 10n);
    await usdc.connect(attacker).approve(N, 10n);
    await nest.connect(attacker).deposit(U, 10n, attacker.address, N, "0x");
    await nest.connect(attacker).requestRedeem(1n, A, attacker.address);
    expect(await nest.pendingRedeemRequest(0, A)).to.equal(ours + 1n);

    expect(await ad.isReady(reqId)).to.equal(false);
    await nest.fulfillRedeem(A, ours);            // operator fulfills only the adapter's shares; the extra 1 share stays pending
    expect(await ad.isReady(reqId)).to.equal(true); // would stay false forever if readiness were based on the pending amount
    const b = await usdc.balanceOf(owner.address);
    await ad.claim(reqId);
    expect((await usdc.balanceOf(owner.address)) - b > 0n).to.equal(true);
    expect(await ad.head()).to.equal(1n);
  });
});
