const { ethers, artifacts } = require("hardhat");

const FacetCutAction = { Add: 0, Replace: 1, Remove: 2 };
// Address on another chain -> bytes32 (same as Addr32.from). 32-byte values are returned unchanged.
const b32 = (a) => (ethers.dataLength(a) === 32 ? a : ethers.zeroPadValue(a, 32));

// Deploy the external libraries that facets link against.
async function deployLibraries() {
  const out = {};
  for (const name of ["SettleApplyLib", "CccpRetryLib", "TrancheAssetsView", "ValRecordsLib", "PartnerLib", "RedeemLib", "BridgeRouteLib"]) {
    const c = await (await ethers.getContractFactory(name)).deploy();
    await c.waitForDeployment();
    out[name] = await c.getAddress();
  }
  return out;
}

// Deploy a facet, linking only the libraries listed in its artifact's linkReferences.
async function deployFacet(name, libAddrs) {
  const art = await artifacts.readArtifact(name);
  const needed = {};
  for (const file of Object.values(art.linkReferences || {}))
    for (const lib of Object.keys(file)) needed[lib] = libAddrs[lib];
  const F = Object.keys(needed).length
    ? await ethers.getContractFactory(name, { libraries: needed })
    : await ethers.getContractFactory(name);
  const c = await F.deploy();
  await c.waitForDeployment();
  return c;
}

function selectorsOf(contract) {
  const sels = [];
  contract.interface.forEachFunction((f) => sels.push(f.selector));
  return sels;
}

// Build the spoke Manager diamond with all facets in the constructor cut. Returns the diamond and a contract with
// the merged facet ABI. By default uses RequestFacetNoSeniorGate (no senior deposit check before the first COLLECT,
// since tests deposit into SR right after seeding). realRequest: true uses the production RequestFacet.
async function deploySpokeManager(owner, { realRequest = false } = {}) {
  const libs = await deployLibraries();
  const facetNames = [
    "DiamondCutFacet", "DiamondLoupeFacet", "OwnershipFacet",
    "AdminFacet", "ClaimFacet", realRequest ? "RequestFacet" : "RequestFacetNoSeniorGate", "MsgFacet", "ManagerViewFacet", "ProductFacet", "CctpFacet", "BridgeFacet",
  ];
  const cuts = [];
  const mergedAbi = [];
  const seen = new Set();
  for (const name of facetNames) {
    const f = await deployFacet(name, libs);
    cuts.push({ facetAddress: await f.getAddress(), action: FacetCutAction.Add, functionSelectors: selectorsOf(f) });
    for (const entry of (await artifacts.readArtifact(name)).abi) {
      const key = JSON.stringify(entry);
      if (!seen.has(key)) { seen.add(key); mergedAbi.push(entry); }
    }
  }
  const Diamond = await ethers.getContractFactory("Diamond");
  const diamond = await Diamond.deploy(cuts, { owner: owner.address, init: ethers.ZeroAddress, initCalldata: "0x" });
  await diamond.waitForDeployment();

  // Attach the merged ABI of all facets to the diamond address.
  const mgr = new ethers.Contract(await diamond.getAddress(), mergedAbi, owner);
  return { diamond, mgr, libs };
}

// Build the hub Valuation diamond. Hub facets all inherit ValuationBase's shared views (trancheCount, etc.), so
// selectors overlap; each selector goes to the first facet that has it and later duplicates are dropped
// (RequestOpsFacet serves the shared views). By default uses RegistryFacetLowMin (minimum request lowered to 1,
// since tests use seed amounts of 1 unit). realRegistry: true uses the production RegistryFacet.
async function deployHubValuation(owner, { realRegistry = false } = {}) {
  const libs = await deployLibraries();
  const facetNames = [
    "DiamondCutFacet", "DiamondLoupeFacet", "OwnershipFacet",
    realRegistry ? "RegistryFacet" : "RegistryFacetLowMin", "RequestOpsFacet", "CuratorFacet", "CollectFacet", "ResponseFacet", "FinalizeFacet", "ValuationViewFacet", "ChainAdminFacet",
  ];
  const cuts = [];
  const mergedAbi = [];
  const seenAbi = new Set();
  const seenSel = new Set();
  for (const name of facetNames) {
    const f = await deployFacet(name, libs);
    const sels = selectorsOf(f).filter((x) => !seenSel.has(x));
    sels.forEach((x) => seenSel.add(x));
    if (sels.length) cuts.push({ facetAddress: await f.getAddress(), action: FacetCutAction.Add, functionSelectors: sels });
    for (const entry of (await artifacts.readArtifact(name)).abi) {
      const key = JSON.stringify(entry);
      if (!seenAbi.has(key)) { seenAbi.add(key); mergedAbi.push(entry); }
    }
  }
  const Diamond = await ethers.getContractFactory("Diamond");
  const diamond = await Diamond.deploy(cuts, { owner: owner.address, init: ethers.ZeroAddress, initCalldata: "0x" });
  await diamond.waitForDeployment();
  const val = new ethers.Contract(await diamond.getAddress(), mergedAbi, owner);
  // Beacon for per-product ProductManager (createProduct deploys a BeaconProxy for each product)
  const pmImpl = await (await ethers.getContractFactory("ProductManager")).deploy();
  const pmBeacon = await (await ethers.getContractFactory("UpgradeableBeacon")).deploy(await pmImpl.getAddress(), owner.address);
  await val.setProductManagerBeacon(await pmBeacon.getAddress());
  return { diamond, val, libs };
}

// ── Spoke: global Manager + beacons + whitelist hook ──
const abiCoder = ethers.AbiCoder.defaultAbiCoder();
const PAYLOAD_T = "tuple(uint8,uint64,bytes32,uint256,uint8,bytes32,bytes32,uint256,uint256,bytes32[],uint256[],bytes,uint32,uint32)";

// JS version of MsgCodec.encodeProductConfig (kind 11, flag = tranche count, aux = minRequest, amount = bridge,
// account = explicit asset, data = (names, symbols)).
function encProductConfig(pid, names, symbols, minRequest = 0n, { adapters = [], weights = [], bridge = 0, asset = ethers.ZeroAddress } = {}) {
  const data = abiCoder.encode(["string[]", "string[]"], [names, symbols]);
  return abiCoder.encode([PAYLOAD_T], [[11, pid, ethers.ZeroHash, 0n, names.length, b32(asset), ethers.ZeroHash, BigInt(bridge), minRequest, adapters.map(b32), weights, data, 0, 0]]);
}

async function proxiedInit(owner, name, args) {
  const F = await ethers.getContractFactory(name);
  const impl = await F.deploy();
  const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
  await proxy.upgradeToAndCall(await impl.getAddress(), F.interface.encodeFunctionData("initialize", args));
  return F.attach(await proxy.getAddress());
}

// Deploy and initialize the global Manager, its beacons (vault, share, MultichainAdapter) and the global whitelist hook.
// mcImpl: MultichainAdapter implementation ("MockMultichainAdapter" in unit tests).
async function deploySpokeV3(owner, { asset, hook, local, hub, hubOrch, mcImpl = "MultichainAdapter", realRequest = false }) {
  const { diamond, mgr, libs } = await deploySpokeManager(owner, { realRequest });
  await mgr.initialize(asset, hook, local, hub, hubOrch);
  const beacon = async (name) => {
    const impl = await (await ethers.getContractFactory(name)).deploy();
    const b = await (await ethers.getContractFactory("UpgradeableBeacon")).deploy(await impl.getAddress(), owner.address);
    return b.getAddress();
  };
  await mgr.setBeacons(await beacon("TrancheVault"), await beacon("ShareToken1404"), await beacon(mcImpl));
  const wl = await proxiedInit(owner, "VaultWhitelistHook", [owner.address]);
  await wl.setWriter(await mgr.getAddress());
  await wl.setExempt([await mgr.getAddress()], true);
  await mgr.setHooks(await wl.getAddress(), ethers.ZeroAddress);
  return { diamond, mgr, wl, libs };
}

// Deliver the hub's product config message (the spoke deploys the product in that tx) and return the product addresses.
async function addSpokeProduct(mgr, deliver, { pid, names = ["SR", "JR"], symbols, minRequest = 0n }) {
  await deliver(encProductConfig(pid, names, symbols ?? names, minRequest));
  if ((await mgr.product(pid)).status !== 2n) await (await mgr.deployProduct(pid)).wait(); // finish deployment if the delivery tx did not
  const vaults = [], shares = [];
  for (let t = 0; t < names.length; t++) {
    vaults.push(await mgr.vaultOf(pid, t));
    shares.push(await mgr.predict(pid, t, 2));
  }
  const mc = (await mgr.product(pid)).mcAdapter;
  return { vaults, shares, mc };
}

// Init code hash of the BeaconProxy the spoke Manager deploys with CREATE2; passed to the hub's setSpokeChain.
async function beaconInitHash(beacon) {
  const art = await artifacts.readArtifact("BeaconProxy");
  return ethers.keccak256(ethers.concat([art.bytecode, abiCoder.encode(["address", "bytes"], [beacon, "0x"])]));
}
// Register a spoke on the hub (init hashes computed from the Manager's beacons).
// bridges = bitmask of spoke-to-spoke transfer methods the chain supports (2 = CCTP, 4 = CCCP).
async function registerSpoke(val, chainId, mgr, asset, ackCarrier = 0n, bridges = 6) {
  const [vb, sb, mb] = await mgr.beacons();
  await val.setSpokeChain(chainId, true, b32(await mgr.getAddress()), b32(asset), await beaconInitHash(vb), await beaconInitHash(sb), await beaconInitHash(mb), ackCarrier);
  await val.setSpokeBridges(chainId, bridges);
}

// Curator call wrapper: sends Valuation calls through the product's ProductManager.execute (the curator is the
// ProductManager). A trailing { gasLimit ... } object is used as tx overrides.
async function asCurator(val, pid, signer) {
  const pm = await ethers.getContractAt("ProductManager", await val.productManagerOf(pid), signer);
  return new Proxy({ pm }, { get: (t, name) => name === "then" ? undefined : name in t ? t[name] : (...args) => {
    const last = args[args.length - 1];
    const ov = last && typeof last === "object" && !Array.isArray(last) && "gasLimit" in last ? args.pop() : {};
    return pm.execute(val.interface.encodeFunctionData(name, args), ov);
  } });
}

// Simulate the spoke's PRODUCT_DEPLOYED reply with the hub's predicted addresses; activates a product in
// MockOrchestrator unit tests.
async function ackDeployed(val, orchSigner, pid, chainId, trancheCount = 2) {
  const vaults = [], shares = [];
  for (let t = 0; t < trancheCount; t++) { vaults.push(await val.predictSpoke(chainId, pid, t, 1)); shares.push(await val.predictSpoke(chainId, pid, t, 2)); }
  const mc = await val.predictSpoke(chainId, pid, 0, 3);
  const msg = abiCoder.encode([PAYLOAD_T], [[15, pid, ethers.ZeroHash, 0n, trancheCount, ethers.ZeroHash, ethers.ZeroHash, 0n, 0n, [...vaults, ...shares, mc].map(b32), [], "0x", 0, 0]]);
  return val.connect(orchSigner).onProductDeployed(chainId, msg);
}
// Shared OrchestratorHub behind Proxy1967 (admin = owner), initialized via upgradeToAndCall. Only the proxy admin can initialize.
async function deployOrchestrator(owner, libs, { asset, hook, hub, valuation, permissions = ethers.ZeroAddress, sponsor = ethers.ZeroAddress }) {
  const impl = await deployFacet("OrchestratorHub", libs);
  const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
  await proxy.upgradeToAndCall(await impl.getAddress(), impl.interface.encodeFunctionData("initialize", [asset, hook, hub, valuation, permissions, sponsor]));
  return impl.attach(await proxy.getAddress());
}

// Seed the spoke: minRequest of non-redeemable units per tranche (user deposits revert with NotSeeded before this).
// Skipped on chains without vaults.
async function seedSpoke(mgr, pid, asset, signer) {
  const p = await mgr.product(pid);
  if (p.trancheCount === 0n || (await mgr.depositGate(pid))[0]) return;
  const amt = p.minRequest * p.trancheCount;
  await asset.mint(signer.address, amt);
  await asset.connect(signer).approve(await mgr.getAddress(), amt);
  await mgr.connect(signer).seedProduct(pid);
}

// Hub createProduct; returns the productId. Default tranches: SR (apr 0) and JR.
async function createProductV3(val, signer, { chains, tranches, minRequest = 1n, hubFeeTank = 0n, bridge = 1 }) { // bridge 1 = CCTP
  tranches = tranches ?? [
    { trancheType: 1, apr: 0n, name: "SR", symbol: "SR" },
    { trancheType: 0, apr: 0n, name: "JR", symbol: "JR" },
  ];
  const c = val.connect(signer);
  chains = chains.map((ch) => ({ ...ch, adapters: (ch.adapters ?? []).map(b32), vaults: ch.vaults ?? true, asset: ch.asset ? b32(ch.asset) : ethers.ZeroHash }));
  const settle = { start: 0, length: 0, offset: 0 };
  const pid = await c.createProduct.staticCall(tranches, chains, minRequest, settle, hubFeeTank, bridge);
  await (await c.createProduct(tranches, chains, minRequest, settle, hubFeeTank, bridge)).wait();
  return pid;
}

// Raw RESPONSE chunk (the spoke stores only its hash), recovered with test/helpers/resp.js
async function respMsg(mgr, pid, sid, k) {
  const r = await require("./resp").findRespChunks(ethers.provider, mgr.target, pid, sid);
  return r ? r.chunks[Number(k)] : "0x";
}

module.exports = { respMsg, seedSpoke, deployOrchestrator, b32, asCurator, ackDeployed, beaconInitHash, registerSpoke, createProductV3, deploySpokeV3, addSpokeProduct, encProductConfig, proxiedInit, deploySpokeManager, deployHubValuation, deployFacet, deployLibraries, selectorsOf, FacetCutAction };
