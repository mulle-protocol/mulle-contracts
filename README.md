# Mulle contracts

Smart contracts of Mulle, a tranche investment protocol. A product splits one
pool of USDC into two tranches:

- **Senior (SR)** is paid first at a fixed APR.
- **Junior (JR)** receives what remains after Senior and absorbs losses first.

Users deposit and redeem on **spoke chains** (Ethereum, GIWA and others) through
ERC-7540 style asynchronous vaults. A **hub chain** values each product, settles
requests in rounds and routes funds between chains. Spokes and the hub exchange
messages through a cross-chain gateway.

## Layout

| Path | Contents |
| --- | --- |
| `contracts/hub/` | Hub orchestrator, product manager and the valuation diamond (registry, chain admin, curator, request, collect, response, finalize and view facets) |
| `contracts/spoke/` | Spoke manager diamond: admin, requests, claims, messages, products, views, bridging, CCTP |
| `contracts/vault/` | Tranche vault (ERC-7540 style), ERC-1404 share token, investor gate, instant swap |
| `contracts/partner/` | Partner share token and fee splitter |
| `contracts/adapters/` | Yield adapters (ERC-4626, Nest vault, Morpho loop, Etherfuse bonds), the USDC converter used by the Etherfuse adapter, and the Stargate bridge adapter |
| `contracts/gateway/` | Message gateway interface used by the hub orchestrator (the gateway implementation is not included) |
| `contracts/cccp/` | CCCP message types |
| `contracts/hooks/` | CCCP fee sponsor pool and per-vault whitelist hook |
| `contracts/MsgCodec.sol` | Cross-chain message format shared by hub and spokes |
| `contracts/MultichainAdapter.sol` | Per-product spoke contract that splits the product's capital across yield adapters and aggregates their valuation |
| `contracts/libraries/`, `contracts/interfaces/` | Shared libraries and interfaces |
| `contracts/diamond/`, `contracts/proxy/` | EIP-2535 diamond base, ERC-1967 proxy and beacon |
| `contracts/mocks/` | Test-only contracts |
| `precompiles/` | Interfaces of the hub chain precompiles: tranche system, permissions, investments and tx registry (reference only, not compiled) |
| `test/` | Hardhat tests |

## Build and test

Requires Node.js 20 or later.

```sh
npm ci
npx hardhat compile
npx hardhat test
```

Compiler: Solidity 0.8.28, EVM `cancun`, optimizer on with 1 run.

## Deployments

The hub runs on a private chain and is not listed here.

### Ethereum mainnet

Product `0x0000000400000001`.

| Contract | Address |
| --- | --- |
| Spoke manager (diamond) | [`0xe0e275fD823C0fD3F05C97C53508F0f6366F5031`](https://etherscan.io/address/0xe0e275fD823C0fD3F05C97C53508F0f6366F5031) |
| Senior vault | [`0xDA3fA442f481c31ACF18762330dfDC818dA4D130`](https://etherscan.io/address/0xDA3fA442f481c31ACF18762330dfDC818dA4D130) |
| Senior share token | [`0x9F17f023f5B12d0f850a9a6F6FEfBA2F4380fBFe`](https://etherscan.io/address/0x9F17f023f5B12d0f850a9a6F6FEfBA2F4380fBFe) |
| Junior vault | [`0xf1F8b6e73d447D6331E2c4a8537cc79FC596C2D1`](https://etherscan.io/address/0xf1F8b6e73d447D6331E2c4a8537cc79FC596C2D1) |
| Junior share token | [`0x276B2E0330C68153cB95D27286c1DE60760A20e2`](https://etherscan.io/address/0x276B2E0330C68153cB95D27286c1DE60760A20e2) |
| Reserve adapter (ERC-4626) | [`0x5f03C0B1d2269e5B5564Eb4fE7Ce6357720c4367`](https://etherscan.io/address/0x5f03C0B1d2269e5B5564Eb4fE7Ce6357720c4367) |
| Morpho loop adapter | [`0x8660De42324b506Da02992f47d95757B0bF93BB4`](https://etherscan.io/address/0x8660De42324b506Da02992f47d95757B0bF93BB4) |

### GIWA Sepolia (testnet)

| Contract | Address |
| --- | --- |
| Spoke manager (diamond) | [`0x6581f7580D0367dC1f256227683414ef0A2940eA`](https://sepolia-explorer.giwa.io/address/0x6581f7580D0367dC1f256227683414ef0A2940eA) |
| Investor gate (GIWA Dojang check) | [`0x32D0B92a4eC3c652012b1e2a9faDd178f889d116`](https://sepolia-explorer.giwa.io/address/0x32D0B92a4eC3c652012b1e2a9faDd178f889d116) |

Product `0x0000000400000004` (GIWA USDC):

| Contract | Address |
| --- | --- |
| Senior vault | [`0xDdC5d0983D8fc687Ed3A4cf4e0E95410c0A48476`](https://sepolia-explorer.giwa.io/address/0xDdC5d0983D8fc687Ed3A4cf4e0E95410c0A48476) |
| Senior share token | [`0xbA0693499de64222455D3fe49C5C2312743BE20d`](https://sepolia-explorer.giwa.io/address/0xbA0693499de64222455D3fe49C5C2312743BE20d) |
| Junior vault | [`0x1BB6a1239a0Dd2711C7030774A9e482a659556F4`](https://sepolia-explorer.giwa.io/address/0x1BB6a1239a0Dd2711C7030774A9e482a659556F4) |
| Junior share token | [`0xd9543f1CDAA7612865b57F9e2cE04D116f9E76a9`](https://sepolia-explorer.giwa.io/address/0xd9543f1CDAA7612865b57F9e2cE04D116f9E76a9) |
| Instant swap | [`0xE22a66003f3b5A4de76eEe91327486f0895B8e14`](https://sepolia-explorer.giwa.io/address/0xE22a66003f3b5A4de76eEe91327486f0895B8e14) |

Product `0x0000000400000003`:

| Contract | Address |
| --- | --- |
| Senior vault | [`0x169cb19d15eAdC107C0885fE189Ff77415946D07`](https://sepolia-explorer.giwa.io/address/0x169cb19d15eAdC107C0885fE189Ff77415946D07) |
| Senior share token | [`0xdef5F2fC65cc8639fB2A8AEE65813319FdF49779`](https://sepolia-explorer.giwa.io/address/0xdef5F2fC65cc8639fB2A8AEE65813319FdF49779) |
| Junior vault | [`0x4029f0820cF74eBFE2a343ebB28a592b335e2A22`](https://sepolia-explorer.giwa.io/address/0x4029f0820cF74eBFE2a343ebB28a592b335e2A22) |
| Junior share token | [`0xF847649d7c733C9A03Ba9B6ED1C18e537cACe087`](https://sepolia-explorer.giwa.io/address/0xF847649d7c733C9A03Ba9B6ED1C18e537cACe087) |
| Instant swap | [`0x5f4AeBe3e84B2CbA418b2173681c48dbd13bFC0D`](https://sepolia-explorer.giwa.io/address/0x5f4AeBe3e84B2CbA418b2173681c48dbd13bFC0D) |

## License

MIT (see `LICENSE`), with two exceptions:

- `contracts/libraries/MorphoLoopLib.sol` is GPL-2.0-or-later because it builds on the
  Morpho Blue libraries. The Morpho adapters (`Erc4626VaultAdapter`, `NestMorphoLoopAdapter`)
  also import Morpho Blue libraries, which are GPL-2.0-or-later.
- The precompile interfaces in `precompiles/` are GPL-3.0-only.
