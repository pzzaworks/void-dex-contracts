<p align="center">
  <img src="./assets/void-dex-logo.svg" alt="VoidDex" width="200" />
</p>

<p align="center">
  Smart contracts for VoidDex, a privacy-first DEX aggregator: the VoidDexRouter and the DEX adapters it uses to execute swaps across protocols.
</p>

<p align="center">
  <strong>Sepolia testnet only. These contracts are unaudited.</strong>
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/pzzaworks/void-dex-contracts" alt="License: MIT" /></a>
  <a href="https://github.com/pzzaworks/void-dex-contracts/discussions"><img src="https://img.shields.io/github/discussions/pzzaworks/void-dex-contracts" alt="GitHub Discussions" /></a>
  <a href="https://soliditylang.org/"><img src="https://img.shields.io/badge/Solidity-363636?logo=solidity&logoColor=white" alt="Solidity" /></a>
  <a href="https://getfoundry.sh/"><img src="https://img.shields.io/badge/Foundry-000000?logo=ethereum&logoColor=white" alt="Foundry" /></a>
</p>

## Overview

VoidDex lets users swap tokens from a private Railgun balance. The [app](https://github.com/pzzaworks/void-dex-app) sends a Railgun cross-contract call that unshields the input tokens, calls `VoidDexRouter` to execute the swap, and shields the output back to the user's private balance. The router dispatches each swap leg to a registered DEX adapter, using the route and `dexData` computed by the [API](https://github.com/pzzaworks/void-dex-api).

| Repository | Description |
| --- | --- |
| [void-dex-app](https://github.com/pzzaworks/void-dex-app) | Next.js frontend with the Railgun wallet, swap UI and documentation |
| [void-dex-api](https://github.com/pzzaworks/void-dex-api) | NestJS API for quotes, route finding, tokens, auth and settings |
| [void-dex-contracts](https://github.com/pzzaworks/void-dex-contracts) (this repo) | VoidDexRouter and DEX adapter contracts (Foundry) |

## Contracts

| Contract | Description |
|----------|-------------|
| [`VoidDexRouter`](src/core/VoidDexRouter.sol) | Main router: single swaps, split routes across DEXes and sequential multi-hop swaps |
| [`UniswapV2Adapter`](src/adapters/UniswapV2Adapter.sol) | Uniswap V2 and forks (SushiSwap, PancakeSwap, QuickSwap and others) |
| [`UniswapV3Adapter`](src/adapters/UniswapV3Adapter.sol) | Uniswap V3 with fee tier selection, single and multi-hop, quotes through QuoterV2 |
| [`UniswapV4Adapter`](src/adapters/UniswapV4Adapter.sol) | Uniswap V4 pools, swapping through the Uniswap Universal Router and Permit2 |
| [`CurveAdapter`](src/adapters/CurveAdapter.sol) | Curve Finance stablecoin pools |
| [`BalancerAdapter`](src/adapters/BalancerAdapter.sol) | Balancer V2 weighted pools through the Vault |
| [`OneInchAdapter`](src/adapters/OneInchAdapter.sol) | 1inch Aggregation Router V6 |

Adapters implement [`IDexAdapter`](src/interfaces/IDexAdapter.sol); token handling lives in [`TokenTransfer`](src/libraries/TokenTransfer.sol).

### Router features

- **Swap entry points** - `swap` (single route), `swapExactInput` (best single route across adapters), `swapMultiRoute` (split across DEXes) and `swapSequential` (A -> B -> C hops).
- **Deadlines** - Every swap takes a `deadline` and reverts with `DeadlineExpired` after it.
- **Fees** - Protocol fee in basis points, 0.05% by default and capped at 1%, with a configurable recipient and fee-exempt addresses.
- **Access control** - Admin role registers adapters, sets fees and can unpause or withdraw in an emergency; guardian role can pause.
- **Safety** - Swaps are `nonReentrant` and blocked while paused.
- **Native ETH** - Wraps and unwraps ETH through WETH automatically.

## Requirements

- [Foundry](https://getfoundry.sh/) (`forge`)

The compiler is pinned to solc 0.8.24 with `via_ir` and the optimizer enabled in [`foundry.toml`](foundry.toml).

## Installation

```bash
# Install Foundry
curl -L https://foundry.paradigm.xyz | bash
foundryup

# Clone with dependencies (forge-std and OpenZeppelin are git submodules pinned in foundry.lock)
git clone --recursive https://github.com/pzzaworks/void-dex-contracts
# or, in an existing clone
git submodule update --init --recursive
```

## Build and test

```bash
forge build
forge test
forge test -vvv                 # verbose traces
FOUNDRY_PROFILE=ci forge test   # 10,000 fuzz runs instead of 1,000
forge fmt                       # format
```

The suite covers the router, every adapter (against mock venues) and end-to-end router swaps through the real UniswapV3Adapter against mocked Uniswap V3 contracts. The Uniswap V4 fork test in `test/fork/` only runs when `SEPOLIA_RPC_URL` is set; otherwise it is skipped.

## Deployment

Set the deployer key in `.env` (see [`.env.example`](.env.example)) and never commit it:

```bash
cp .env.example .env   # set PRIVATE_KEY
source .env
```

| Variable | Used by |
| --- | --- |
| `PRIVATE_KEY` | All scripts |
| `SEPOLIA_RPC_URL`, `MAINNET_RPC_URL`, `ARBITRUM_RPC_URL`, `POLYGON_RPC_URL`, ... | RPC aliases in `foundry.toml` |
| `ETHERSCAN_API_KEY` and the other explorer keys | Contract verification |

```bash
# Deploy VoidDexRouter and UniswapV3Adapter, then register the adapter
forge script script/Deploy.s.sol --rpc-url sepolia --broadcast

# Verify on Etherscan
forge verify-contract $CONTRACT_ADDRESS VoidDexRouter --chain sepolia
```

`script/Deploy.s.sol` picks its addresses by chain ID (Ethereum, Polygon, Arbitrum or Sepolia). The other scripts are Sepolia-only maintenance tools: `UpgradeAll.s.sol` redeploys the router and adapter, `UpgradeAdapter.s.sol` replaces the adapter, `AddTokens.s.sol` adds tokens to the UniswapV3Adapter whitelist and `TestSwap.s.sol` runs test swaps through the router.

## Deployments

VoidDex is deployed on the **Sepolia testnet only**. `script/Deploy.s.sol` also has configs for Ethereum (1), Polygon (137) and Arbitrum (42161), but nothing has been deployed there. There is no public hosted app; see [void-dex-app](https://github.com/pzzaworks/void-dex-app).

### Current (Sepolia, chain ID 11155111)

Deployed 2026-01-02 with `script/UpgradeAll.s.sol`. These are the addresses the app and API use: `VOIDDEX_ROUTER` in [void-dex-app `src/constants/contracts.ts`](https://github.com/pzzaworks/void-dex-app/blob/main/src/constants/contracts.ts) and [void-dex-api `src/constants/dex-contracts.ts`](https://github.com/pzzaworks/void-dex-api/blob/main/src/constants/dex-contracts.ts).

| Network | Chain ID | Contract | Address |
|---------|----------|----------|---------|
| Sepolia | 11155111 | VoidDexRouter | [`0x5A175fFF5B27a1f98b29c6EbB0f1Aac0181fF456`](https://sepolia.etherscan.io/address/0x5A175fFF5B27a1f98b29c6EbB0f1Aac0181fF456) |
| Sepolia | 11155111 | UniswapV3Adapter (`uniswap_v3`) | [`0x46d768aA13A86d746611676035287a0E1a0e15e8`](https://sepolia.etherscan.io/address/0x46d768aA13A86d746611676035287a0E1a0e15e8) |

The deployed router predates the `deadline` parameter on the swap functions and the Universal Router based V4 adapter in `main`. The app on `main` already passes a deadline, so private swaps need a router redeployed from `main`.

The router was deployed with WETH `0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14`, and the adapter points at Uniswap V3 SwapRouter `0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E` and QuoterV2 `0xEd1f6473345F45b75F8179591dd5bA1888cf2FB3` (`script/UpgradeAll.s.sol`).

### Superseded (Sepolia)

Older deployments, kept for reference only. Do not use them. The scripts now target the current deployment.

| Contract | Address | Previously referenced in (commit `05012ab`) |
|----------|---------|---------------|
| VoidDexRouter | [`0x952478432E42BfBddf2A21E765758Cc9D30a7bA5`](https://sepolia.etherscan.io/address/0x952478432E42BfBddf2A21E765758Cc9D30a7bA5) | `script/UpgradeAdapter.s.sol` |
| UniswapV3Adapter | [`0x9d1bE60a7bCCc0c6883D05D280bDC0F879961324`](https://sepolia.etherscan.io/address/0x9d1bE60a7bCCc0c6883D05D280bDC0F879961324) | `script/AddTokens.s.sol` |
| VoidDexRouter | [`0xD4949Be390c68658D9Dc85b8F37faED53fa39Ae4`](https://sepolia.etherscan.io/address/0xD4949Be390c68658D9Dc85b8F37faED53fa39Ae4) | `script/TestSwap.s.sol` |

## Documentation

User-facing documentation, including how private swaps and fees work, is in the [void-dex-app docs](https://github.com/pzzaworks/void-dex-app/tree/main/content/docs) and on the [VoidDex product page](https://pzza.works/products/void-dex).

## Community

- Questions and ideas: [GitHub Discussions](https://github.com/pzzaworks/void-dex-contracts/discussions)
- Bugs and feature requests: [GitHub Issues](https://github.com/pzzaworks/void-dex-contracts/issues)

## Contributing

Contributions are welcome. For larger changes, open an issue or a discussion first. Before opening a pull request, run `forge build` and `forge test`, and add tests for new behavior. Frontend and API changes belong in [void-dex-app](https://github.com/pzzaworks/void-dex-app) and [void-dex-api](https://github.com/pzzaworks/void-dex-api).

## Security

These contracts have not been audited and are deployed on a testnet only. Do not use them with real funds. Please do not report security issues in public issues or discussions. Report them privately through [GitHub private vulnerability reporting](https://github.com/pzzaworks/void-dex-contracts/security/advisories/new) instead.

## License

Released under the [MIT License](LICENSE).
