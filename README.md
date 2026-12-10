<p align="center">
  <img src="./assets/void-dex-logo.svg" alt="VoidDex" width="200" />
</p>

Smart contracts for VoidDex DEX aggregator. Includes the VoidDexRouter and DEX adapter contracts for executing swaps across multiple protocols.

[![Solidity](https://img.shields.io/badge/Solidity-363636?logo=solidity&logoColor=white)](https://soliditylang.org/)
[![Foundry](https://img.shields.io/badge/Foundry-000000?logo=ethereum&logoColor=white)](https://getfoundry.sh/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

## Installation

```bash
# Install Foundry
curl -L https://foundry.paradigm.xyz | bash
foundryup

# Clone with dependencies (forge-std and OpenZeppelin are git submodules pinned in foundry.lock)
git clone --recursive https://github.com/pzzaworks/void-dex-contracts
# or, in an existing clone
git submodule update --init --recursive

# Build
forge build

# Test
forge test
```

## Contracts

| Contract | Description |
|----------|-------------|
| VoidDexRouter | Main router with swap, split routing, and multi-hop support |
| UniswapV2Adapter | Adapter for Uniswap V2 and forks |
| UniswapV3Adapter | Adapter for Uniswap V3 with fee tier selection |
| UniswapV4Adapter | Adapter for Uniswap V4 hooks |
| CurveAdapter | Adapter for Curve Finance pools |
| BalancerAdapter | Adapter for Balancer V2 vaults |

## Features

- **Access Control**: Role-based permissions (Admin, Operator, Guardian)
- **Pausability**: Emergency pause functionality
- **Reentrancy Protection**: All external functions protected
- **Fee System**: Configurable protocol fees (default 0.05%)
- **Native Token Support**: Automatic ETH wrapping/unwrapping

## Deployment

```bash
# Deploy to testnet
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast

# Verify on Etherscan
forge verify-contract $CONTRACT_ADDRESS VoidDexRouter --chain sepolia
```

## Deployments

VoidDex is deployed on the **Sepolia testnet only**. `script/Deploy.s.sol` also has configs for Ethereum (1), Polygon (137) and Arbitrum (42161), but nothing has been deployed there. There is no public hosted app; see [void-dex-app](https://github.com/pzzaworks/void-dex-app).

### Current (Sepolia, chain ID 11155111)

Deployed 2026-01-02 with `script/UpgradeAll.s.sol`. These are the addresses the app and API use: `VOIDDEX_ROUTER` in [void-dex-app `src/constants/contracts.ts`](https://github.com/pzzaworks/void-dex-app/blob/main/src/constants/contracts.ts) and void-dex-api `src/constants/dex-contracts.ts`.

| Network | Chain ID | Contract | Address |
|---------|----------|----------|---------|
| Sepolia | 11155111 | VoidDexRouter | [`0x5A175fFF5B27a1f98b29c6EbB0f1Aac0181fF456`](https://sepolia.etherscan.io/address/0x5A175fFF5B27a1f98b29c6EbB0f1Aac0181fF456) |
| Sepolia | 11155111 | UniswapV3Adapter (`uniswap_v3`) | [`0x46d768aA13A86d746611676035287a0E1a0e15e8`](https://sepolia.etherscan.io/address/0x46d768aA13A86d746611676035287a0E1a0e15e8) |

The deployed router predates the `deadline` parameter on the swap functions and the Universal Router based V4 adapter in `main`. Until it is redeployed, the app must keep calling it with the old signature.

The router was deployed with WETH `0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14`, and the adapter points at Uniswap V3 SwapRouter `0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E` and QuoterV2 `0xEd1f6473345F45b75F8179591dd5bA1888cf2FB3` (`script/UpgradeAll.s.sol`).

### Superseded (Sepolia)

Older deployments, kept for reference only. Do not use them. The scripts now target the current deployment.

| Contract | Address | Previously referenced in (commit `05012ab`) |
|----------|---------|---------------|
| VoidDexRouter | [`0x952478432E42BfBddf2A21E765758Cc9D30a7bA5`](https://sepolia.etherscan.io/address/0x952478432E42BfBddf2A21E765758Cc9D30a7bA5) | `script/UpgradeAdapter.s.sol` |
| UniswapV3Adapter | [`0x9d1bE60a7bCCc0c6883D05D280bDC0F879961324`](https://sepolia.etherscan.io/address/0x9d1bE60a7bCCc0c6883D05D280bDC0F879961324) | `script/AddTokens.s.sol` |
| VoidDexRouter | [`0xD4949Be390c68658D9Dc85b8F37faED53fa39Ae4`](https://sepolia.etherscan.io/address/0xD4949Be390c68658D9Dc85b8F37faED53fa39Ae4) | `script/TestSwap.s.sol` |

## Documentation

For detailed documentation, visit [https://pzza.works/products/void-dex](https://pzza.works/products/void-dex)

## Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Contact

VoidDex Team - [https://pzza.works/products/void-dex](https://pzza.works/products/void-dex)

Project Link: [https://github.com/pzzaworks/void-dex-contracts](https://github.com/pzzaworks/void-dex-contracts)
