// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { UniswapV4Adapter, PoolKey, Currency } from "../../src/adapters/UniswapV4Adapter.sol";

/// @title UniswapV4AdapterSepoliaForkTest
/// @notice Swaps through the real Uniswap V4 stack on a Sepolia fork. Skipped unless SEPOLIA_RPC_URL is set,
///         for example: SEPOLIA_RPC_URL=<your endpoint> forge test --match-path test/fork/*
/// @dev Addresses from Uniswap's v4 deployments page (Uniswap/docs content/protocols/v4/deployments.mdx,
///      commit aba1af90d5b85ac6b088c0c891f066460c3ba48f), Sepolia section.
contract UniswapV4AdapterSepoliaForkTest is Test {
    address internal constant POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    address internal constant UNIVERSAL_ROUTER = 0x7E4f6c5e954Da5c61B3423D81E2277431Ac043f3; // 2.1.2
    // Circle USDC on Sepolia (also whitelisted in script/Deploy.s.sol)
    address internal constant USDC = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;

    // Hookless ETH/USDC 0.3% pool, which had in-range liquidity when this test was written
    uint24 internal constant FEE = 3000;
    int24 internal constant TICK_SPACING = 60;

    UniswapV4Adapter internal adapter;
    bool internal forked;
    // Forge's deterministic deploy address can already hold Sepolia ETH, so balances are compared, not zeroed
    uint256 internal adapterEthBaseline;

    function setUp() public {
        string memory rpcUrl = vm.envOr("SEPOLIA_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) return;

        vm.createSelectFork(rpcUrl);
        forked = true;

        adapter = new UniswapV4Adapter(POOL_MANAGER, UNIVERSAL_ROUTER);
        adapter.registerPool(address(0), USDC, FEE, TICK_SPACING, address(0));
        vm.deal(address(this), 1 ether);
        adapterEthBaseline = address(adapter).balance;
    }

    function test_Fork_EthToUsdcAndBack() public {
        vm.skip(!forked);

        bytes memory ethToUsdc = abi.encode(_key(), true);
        uint256 usdcOut = adapter.swap{ value: 0.001 ether }(address(0), USDC, 0.001 ether, 1, ethToUsdc);

        assertGt(usdcOut, 0, "no USDC received");
        assertEq(IERC20(USDC).balanceOf(address(this)), usdcOut);

        // ERC20 input exercises the Permit2 path
        IERC20(USDC).approve(address(adapter), usdcOut);
        uint256 ethBefore = address(this).balance;
        uint256 ethOut = adapter.swap(USDC, address(0), usdcOut, 1, abi.encode(_key(), false));

        assertGt(ethOut, 0, "no ETH received");
        assertEq(address(this).balance - ethBefore, ethOut);
        assertEq(IERC20(USDC).balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, adapterEthBaseline, "adapter kept ETH");
    }

    function test_Fork_RevertWhen_MinimumOutputUnreachable() public {
        vm.skip(!forked);

        vm.expectRevert();
        adapter.swap{ value: 0.001 ether }(address(0), USDC, 0.001 ether, type(uint128).max, abi.encode(_key(), true));
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(USDC),
            fee: FEE,
            tickSpacing: TICK_SPACING,
            hooks: address(0)
        });
    }

    receive() external payable { }
}
