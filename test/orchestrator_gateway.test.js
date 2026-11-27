const { expect } = require("chai");
const { ethers } = require("hardhat");
const helpers = require("@nomicfoundation/hardhat-network-helpers");
const { hubSpokeFixture, PID, HUB, S1 } = require("./helpers/hubspoke");
const { createProductV3, b32 } = require("./helpers/diamond");

// Gateway transport of the hub Orchestrator, with real Valuation, MessageGateway and PackedCodec. Spoke S1 uses
// CCCP (MockHook); a second spoke G1 uses GATEWAY: hub messages go out as GatewaySent and inbound messages are
// delivered as attester-signed envelopes.
// G1's Manager is a bytes32 holding an EVM-shaped address (the hub predicts addresses with CREATE2). Transport is
// configured per chain, so GATEWAY can be selected regardless of the chain's VM.
const G1 = 77n;
const abi = ethers.AbiCoder.defaultAbiCoder();
const PAYLOAD_T = "tuple(uint8 kind,uint64 productId,bytes32 requestId,uint256 settlementId,uint8 flag,bytes32 account,bytes32 vault,uint256 amount,uint256 aux,bytes32[] addrs,uint256[] nums,bytes data,uint32 chunkIndex,uint32 chunkCount)";
const DOMAIN = ethers.getBytes("0x4f6d6e694669476174657761792f7631"); // MessageGateway.SIGNING_DOMAIN
const KEYS = [1, 2, 3].map((i) => new ethers.SigningKey("0x" + i.toString(16).padStart(64, "0")));
const ADDR = KEYS.map((k) => ethers.computeAddress(k.publicKey));
const payload = (over) => Object.assign({ kind: 0, productId: PID, requestId: ethers.ZeroHash, settlementId: 0n, flag: 0, account: ethers.ZeroHash, vault: ethers.ZeroHash, amount: 0n, aux: 0n, addrs: [], nums: [], data: "0x", chunkIndex: 0, chunkCount: 0 }, over);
const tuple = (p) => [p.kind, p.productId, p.requestId, p.settlementId, p.flag, p.account, p.vault, p.amount, p.aux, p.addrs, p.nums, p.data, p.chunkIndex, p.chunkCount];
const abiMsg = (p) => abi.encode([PAYLOAD_T], [tuple(p)]);
function envelopeBytes(e) {
  return ethers.solidityPacked(["uint8", "uint64", "uint64", "bytes32", "bytes32", "uint64", "bytes32", "bytes32", "bytes32"],
    [1, e.srcChain, e.dstChain, e.srcGateway, e.dstGateway, e.nonce, e.sender, e.receiver, e.payloadHash]);
}
function signAll(digest) {
  return KEYS.map((k) => ({ a: ethers.computeAddress(k.publicKey).toLowerCase(), s: k.sign(digest).serialized })).sort((x, y) => (x.a < y.a ? -1 : 1)).map((x) => x.s);
}

describe("OrchestratorHub gateway transport", () => {
  let owner, perm, asset, hook, orch, val, mgr, pump, gw, codec, gMgr, PROGRAM;
  let nonce;

  beforeEach(async () => {
    ({ owner, asset, hook, orch, val, mgr, pump } = await hubSpokeFixture());
    [, , , , perm, gMgr] = await ethers.getSigners();
    PROGRAM = b32(gMgr.address); // G1's program id in the spoke Manager position (gateway peer and sender)
    codec = await (await ethers.getContractFactory("PackedCodecHarness")).deploy();
    const impl = await (await ethers.getContractFactory("MessageGateway")).deploy();
    const init = impl.interface.encodeFunctionData("initialize", [await orch.getAddress(), HUB, 0, ADDR, 2]);
    gw = impl.attach(await (await (await ethers.getContractFactory("TestProxy")).deploy(await impl.getAddress(), init)).getAddress());
    await gw.schedule(await gw.peerId(G1, PROGRAM));
    await gw.setPeer(G1, PROGRAM);
    await orch.setGateway(await gw.getAddress());
    await orch.setTransport(G1, 1);
    // register G1 on the hub: Manager = PROGRAM, init hashes copied from S1 (only predicted addresses are needed), ackCarrier 0
    const sc = await val.spokeChain(S1);
    await val.setSpokeChain(G1, true, PROGRAM, b32(await asset.getAddress()), sc.vaultInitHash, sc.shareInitHash, sc.mcInitHash, 0n);
    await val.setSpokeBridges(G1, 6);
    nonce = 0n;
  });

  // G1 -> hub envelope with attester signatures (lane relative to gw)
  async function inbound(p, over = {}) {
    const packed = await codec.encode(tuple(p)); // the harness takes the struct
    const e = Object.assign({
      srcChain: G1, dstChain: HUB, srcGateway: PROGRAM, dstGateway: b32(await gw.getAddress()),
      nonce: ++nonce, sender: PROGRAM, receiver: b32(await orch.getAddress()), payloadHash: ethers.keccak256(packed),
    }, over);
    const env = envelopeBytes(e);
    return { env, packed, sigs: signAll(ethers.keccak256(ethers.concat([DOMAIN, env]))) };
  }
  // GatewaySent logs emitted by a call (also works for helpers like createProductV3 that do not return a receipt)
  const gatewaySent = async (call) => {
    const from = (await ethers.provider.getBlockNumber()) + 1;
    await call;
    return gw.queryFilter(gw.filters.GatewaySent(), from);
  };
  const kindOf = async (packed) => Number((await codec.peek(packed))[0]);

  // Second product: S1 (CCCP) 50% + G1 (GATEWAY) 50%. Hub fee tank 10; gateway sends do not use it.
  async function createTwoChainProduct() {
    await asset.mint(owner.address, 10n);
    await asset.approve(await orch.getAddress(), 10n);
    const pid = await createProductV3(val, owner, { chains: [{ chainId: S1, weightBps: 5000, adapters: [], adapterWeights: [] }, { chainId: G1, weightBps: 5000, adapters: [], adapterWeights: [] }], hubFeeTank: 10n });
    return pid;
  }

  it("sends PRODUCT_CONFIG to the gateway chain through the gateway, free of charge", async () => {
    const tx = createTwoChainProduct();
    const sent = await gatewaySent(tx);
    expect(sent.length).to.equal(1, "one GatewaySent for the G1 PRODUCT_CONFIG");
    expect(sent[0].args.dstChain).to.equal(G1);
    expect(sent[0].args.nonce).to.equal(1n);
    expect(sent[0].args.receiver).to.equal(PROGRAM);
    expect(await kindOf(sent[0].args.payload)).to.equal(11);
    const pid2 = PID + 1n; // second createProduct of the fixture prefix → seq 2
    expect(await orch.hubFeeTank(pid2)).to.equal(10n, "a gateway send takes nothing from the hub fee tank");
    expect(await orch.transportOf(G1)).to.equal(1);
    expect(await orch.transportOf(S1)).to.equal(0);
    // S1 side still went over CCCP (MockHook queue) and the mock spoke answered PRODUCT_DEPLOYED
    await pump();
    expect(await val.isActive(pid2)).to.equal(false, "G1 has not answered yet");
  });

  it("activates the product and records a deposit delivered through the gateway, rejecting a wrong sender", async () => {
    const pid = await createTwoChainProduct();
    await pump(); // S1 PRODUCT_DEPLOYED over CCCP
    // G1 answers PRODUCT_DEPLOYED with the hub's own predicted addresses
    const vaults = [], shares = [];
    for (let t = 0; t < 2; t++) { vaults.push(await val.predictSpoke(G1, pid, t, 1)); shares.push(await val.predictSpoke(G1, pid, t, 2)); }
    const mc = await val.predictSpoke(G1, pid, 0, 3);
    const deployed = payload({ kind: 15, productId: pid, flag: 2, addrs: [...vaults, ...shares, mc].map(b32) });
    // wrong sender (another program id) is refused by the Orchestrator's bytes32 check
    const bad = await inbound(deployed, { sender: b32(perm.address) });
    await expect(gw.deliver(bad.env, bad.packed, bad.sigs)).to.be.revertedWithCustomError(orch, "NotRegisteredSpoke");
    nonce--; // that nonce was not consumed (the whole delivery reverted)
    const ok = await inbound(deployed);
    await expect(gw.deliver(ok.env, ok.packed, ok.sigs)).to.emit(val, "ProductChainLive").withArgs(pid, G1);
    expect(await val.isActive(pid)).to.equal(true);
    // a deposit request from G1
    const dep = payload({ kind: 1, productId: pid, requestId: ethers.toBeHex(1, 32), account: b32(perm.address), vault: b32(vaults[0]), amount: 1000n });
    const before = await val.pendingDepositAssets(pid);
    const d = await inbound(dep);
    await expect(gw.deliver(d.env, d.packed, d.sigs)).to.emit(gw, "GatewayDelivered").withArgs(G1, 2n, PROGRAM, 1, pid);
    expect((await val.pendingDepositAssets(pid)) - before).to.equal(1000n);
    // only the gateway may call the entry point
    await expect(orch.receiveFromGateway(G1, PROGRAM, abiMsg(dep))).to.be.revertedWithCustomError(orch, "NotGateway");
    // the next settle round sends COLLECT to S1 over CCCP and to G1 over the gateway
    const sent = await gatewaySent(val.trySettle(pid));
    expect(sent.length).to.equal(1);
    expect(await kindOf(sent[0].args.payload)).to.equal(3);
    expect((await val.settlementProgress(pid)).map(Number)).to.deep.equal([1, 1, 2, 0, 0, 0]);
  });

  it("propagates whitelist grants to the gateway chain and refuses sends that would carry assets", async () => {
    const pid = await createTwoChainProduct();
    await orch.setPermissionsU(perm.address);
    const vault = b32(await val.predictSpoke(G1, pid, 0, 1));
    const who = b32(owner.address);
    const sent = await gatewaySent(orch.connect(perm).sendWhitelist(G1, pid, vault, who, 1));
    expect(sent.length).to.equal(1);
    expect(await kindOf(sent[0].args.payload)).to.equal(9);
    expect(await orch.whitelistNonce(pid, G1)).to.equal(1n);
    expect(await orch.hubFeeTank(pid)).to.equal(10n, "still untouched");
    // the Valuation asking to carry assets to a gateway chain is refused before anything leaves
    const valAddr = await val.getAddress();
    await helpers.impersonateAccount(valAddr);
    await helpers.setBalance(valAddr, ethers.parseEther("1"));
    const v = await ethers.getSigner(valAddr);
    await expect(orch.connect(v).sendMessage(pid, G1, 1n, abiMsg(payload({ kind: 3, productId: pid, chunkCount: 1, data: abi.encode(["tuple(uint256,uint256,uint32)"], [[0n, 0n, 0]]) }))))
      .to.be.revertedWithCustomError(orch, "GatewayCarriesNoAsset").withArgs(G1, 1n);
    // gateway unset → sends to a gateway chain stop with NoGateway; CCCP chains are untouched
    await orch.setGateway(ethers.ZeroAddress);
    await expect(orch.connect(perm).sendWhitelist(G1, pid, vault, who, 1)).to.be.revertedWithCustomError(orch, "NoGateway");
    await expect(orch.connect(perm).sendWhitelist(S1, pid, vault, who, 1)).to.emit(orch, "CccpSent");
    await expect(orch.setTransport(G1, 2)).to.be.revertedWithCustomError(orch, "BadTransport").withArgs(2);
  });
});
