// Recovers the raw RESPONSE chunks. The spoke Manager stores only the keccak256 of each chunk, and retryResponse
// accepts only bytes matching that hash. The raw bytes are in the CccpSent events (emitted by the Manager) of the
// respond tx receipt. Chunks are ordered by the payload's chunkIndex, not by log order.
const { ethers } = require('ethers');

const IFACE = new ethers.Interface([
  'event CccpSent(uint64 indexed dstChainId, address indexed to, uint256 amount, bytes message)',
  'event NavReported(uint64 indexed productId, uint256 indexed settlementId, uint256 chainNav, uint32 respChunkCount)',
]);
// MsgCodec.CccpPayload
const PAYLOAD_T = 'tuple(uint8,uint64,bytes32,uint256,uint8,bytes32,bytes32,uint256,uint256,bytes32[],uint256[],bytes,uint32,uint32)';
const KIND_RESPONSE = 4;
const abi = ethers.AbiCoder.defaultAbiCoder();

/// Receipt -> { attempt, chunks: bytes[] ordered by chunkIndex }, or null unless every RESPONSE chunk for this product and round is present
function respChunksFromReceipt(rc, manager, pid, sid) {
  const A = manager.toLowerCase();
  const chunks = [];
  let attempt = null, count = 0;
  for (const l of rc?.logs || []) {
    if (l.address.toLowerCase() !== A) continue;
    let ev = null;
    try { ev = IFACE.parseLog(l); } catch { /* other event */ }
    if (ev?.name !== 'CccpSent') continue;
    const p = abi.decode([PAYLOAD_T], ev.args.message)[0];
    if (Number(p[0]) !== KIND_RESPONSE || BigInt(p[1]) !== BigInt(pid) || BigInt(p[3]) !== BigInt(sid)) continue;
    attempt = BigInt(p[2]); // requestId = collection attempt number
    count = Number(p[13]);
    chunks[Number(p[12])] = ev.args.message;
  }
  if (!count || chunks.length !== count || chunks.includes(undefined)) return null; // includes() also treats array holes as undefined
  return { attempt, chunks };
}

/// Find the raw chunks: check the receipt of txHash (the respond tx) first; otherwise scan the spoke's
/// NavReported(pid, sid) logs backwards from the latest block to fromBlock and return the first match.
/// If attempt is given, only that attempt's bytes match (earlier attempts before a restart are skipped).
async function findRespChunks(provider, manager, pid, sid, { txHash, attempt, fromBlock = 0, span = 5000 } = {}) {
  const ok = (r) => r && (attempt === undefined || r.attempt === BigInt(attempt));
  if (txHash) {
    const r = respChunksFromReceipt(await provider.getTransactionReceipt(txHash), manager, pid, sid);
    if (ok(r)) return r;
  }
  const topics = IFACE.encodeFilterTopics('NavReported', [pid, sid]);
  const head = await provider.getBlockNumber();
  for (let to = head; to >= fromBlock; to -= span) {
    const logs = await provider.getLogs({ address: manager, topics, fromBlock: Math.max(fromBlock, to - span + 1), toBlock: to });
    for (const l of logs.reverse()) {
      const r = respChunksFromReceipt(await provider.getTransactionReceipt(l.transactionHash), manager, pid, sid);
      if (ok(r)) return r;
    }
  }
  return null;
}

module.exports = { respChunksFromReceipt, findRespChunks };
