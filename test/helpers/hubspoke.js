const { ethers } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { seedSpoke, asCurator, deploySpokeV3, registerSpoke, createProductV3, deployHubValuation, deployOrchestrator, deployLibraries } = require("./diamond");

// Shared wiring of hub (OrchestratorHub + global Valuation) and spoke (global Manager). The product is created
// through the real path: hub createProduct -> PRODUCT_CONFIG delivered via Orchestrator and MockHook -> the spoke
// deploys and replies in that tx -> the hub activates the product.
// Everything runs on one local chain; chain ids are logical only (hub 1, spoke 10). MockHook carries messages both ways.
// The spoke's MultichainAdapter is MockMultichainAdapter (holds and returns real assets; NAV is set by tests).
const PREFIX = 4n, HUB = 1n, S1 = 10n; // prefix 4 = factory-created multichain product
const PID = (PREFIX << 32n) | 1n; // productId of the first createProduct
const IDX_HUB = "0x000000aa", IDX_S1 = "0x000000bb";
const M16 = "0x" + "00".repeat(16), T32 = "0x" + "00".repeat(32);
const SR_TYPE = 1, JR_TYPE = 0;
const abiC = ethers.AbiCoder.defaultAbiCoder();

// realRequest: true uses the production RequestFacet (default is the test facet without the senior deposit check
// before the first COLLECT).
async function hubSpokeFixture({ realRequest = false } = {}) {
  const [owner, u1, u2] = await ethers.getSigners();
  const asset = await (await ethers.getContractFactory("MockERC20")).deploy();
  const hook = await (await ethers.getContractFactory("MockHook")).deploy();
  await hook.setToken(await asset.getAddress());
  const ts = await (await ethers.getContractFactory("MockTrancheSystemU")).deploy();
  const inv = await (await ethers.getContractFactory("MockInvestmentsV2")).deploy();
  const A = await asset.getAddress();

  const libs = await deployLibraries();
  const { val } = await deployHubValuation(owner);
  const orch = await deployOrchestrator(owner, libs, { asset: A, hook: await hook.getAddress(), hub: HUB, valuation: await val.getAddress() });
  await val.init(await orch.getAddress(), await inv.getAddress(), await ts.getAddress(), A, Number(PREFIX), 0);
  await val.setProtocolParams(1, 0); // 1 second NAV round interval so tests can open rounds back to back

  const { mgr, wl } = await deploySpokeV3(owner, { asset: A, hook: await hook.getAddress(), local: S1, hub: HUB, hubOrch: await orch.getAddress(), mcImpl: "MockMultichainAdapter", realRequest });
  const M = await mgr.getAddress();
  await mgr.setRoute(HUB, IDX_HUB, M16, T32, T32, 0n, 0n);
  await registerSpoke(val, S1, mgr, A);
  await orch.setRoute(S1, IDX_S1, M16, T32, T32, 0n, 0n);
  const pid = await createProductV3(val, owner, { chains: [{ chainId: S1, weightBps: 10000, adapters: [], adapterWeights: [] }] });
  if (pid !== PID) throw new Error("unexpected productId");
  await pumpWith(hook, orch); // PRODUCT_CONFIG -> spoke deploys in the delivery tx -> PRODUCT_DEPLOYED -> hub activates
  if (!(await val.isActive(PID))) throw new Error("product not active");
  const vaults = [await mgr.vaultOf(PID, 0), await mgr.vaultOf(PID, 1)];
  const [vSR, vJR] = await Promise.all(vaults.map((v) => ethers.getContractAt("TrancheVault", v)));
  const adapter = await ethers.getContractAt("MockMultichainAdapter", (await mgr.product(PID)).mcAdapter);
  await seedSpoke(mgr, PID, asset, owner); // per tranche, minRequest (1) units that cannot be redeemed

  for (const u of [u1, u2]) {
    await asset.mint(u.address, 10_000n);
    for (const v of [vSR, vJR]) await asset.connect(u).approve(await v.getAddress(), ethers.MaxUint256);
  }
  for (const v of vaults) await wl.setAllowed(v, [u1.address, u2.address], true);
  const pump = () => pumpWith(hook, orch);
  // ERC-7540 vault shortcuts; claims take the full claimable amount.
  const dep = (v, u, amt) => v.connect(u).requestDeposit(amt, u.address, u.address);
  const claimDep = async (v, u) => v.connect(u)["deposit(uint256,address)"](await v.claimableDepositRequest(0, u.address), u.address);
  const red = async (v, u, shares) => {
    await (await ethers.getContractAt("ShareToken1404", await v.share())).connect(u).approve(await v.getAddress(), shares);
    return v.connect(u).requestRedeem(shares, u.address, u.address);
  };
  const claimRed = async (v, u) => v.connect(u)["redeem(uint256,address,address)"](await v.claimableRedeemRequest(0, u.address), u.address, u.address);
  const shareOf = async (v, u) => (await ethers.getContractAt("ShareToken1404", await v.share())).balanceOf(u.address);
  const product = async () => mgr.product(PID);

  const cur = await asCurator(val, PID, owner); // curator calls (through the ProductManager)
  return { cur, owner, u1, u2, asset, hook, ts, inv, orch, val, mgr, wl, adapter, vSR, vJR, pump, dep, claimDep, red, claimRed, shareOf, product };
}

// Deliver queued messages in order until no new ones appear. Messages sent by the hub Orchestrator come from the hub index.
async function pumpWith(hook, orch) {
  const o = (await orch.getAddress()).toLowerCase();
  let delivered = 0;
  for (;;) {
    const n = Number(await hook.queueLength());
    let any = false;
    for (let i = 0; i < n; i++) {
      const q = await hook.queue(i);
      if (q.delivered) continue;
      await hook.deliver(i, q.from.toLowerCase() === o ? IDX_HUB : IDX_S1);
      any = true; delivered++;
    }
    if (!any) return delivered;
  }
}

module.exports = { hubSpokeFixture, pumpWith, PID, PREFIX, HUB, S1, IDX_HUB, IDX_S1, M16, T32 };
