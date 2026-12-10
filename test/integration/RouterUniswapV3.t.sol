// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { VoidDexRouter } from "../../src/core/VoidDexRouter.sol";
import { UniswapV3Adapter } from "../../src/adapters/UniswapV3Adapter.sol";
import { MockERC20, MockWETH } from "../mocks/MockTokens.sol";
import { MockUniswapV3Router, MockQuoterV2 } from "../mocks/MockVenues.sol";

/// @title RouterUniswapV3IntegrationTest
/// @notice End-to-end swaps through VoidDexRouter and the real UniswapV3Adapter,
///         wired the same way script/Deploy.s.sol wires them, against mock Uniswap contracts
contract RouterUniswapV3IntegrationTest is Test {
    bytes32 internal constant UNISWAP_V3_ID = keccak256("uniswap_v3");
    uint256 internal constant AMOUNT_IN = 1e18;
    uint256 internal constant FEE = (AMOUNT_IN * 5) / 10000;

    VoidDexRouter internal router;
    UniswapV3Adapter internal adapter;
    MockUniswapV3Router internal uniRouter;
    MockQuoterV2 internal quoter;
    MockWETH internal weth;
    MockERC20 internal usdc;

    address internal deployer = makeAddr("deployer");
    address internal user = makeAddr("user");

    function setUp() public {
        weth = new MockWETH();
        usdc = new MockERC20("USD Coin", "USDC", 6);
        uniRouter = new MockUniswapV3Router();
        quoter = new MockQuoterV2();

        vm.startPrank(deployer);
        router = new VoidDexRouter(address(weth), deployer);
        adapter = new UniswapV3Adapter(address(uniRouter), address(quoter), address(weth));
        router.registerDexAdapter(UNISWAP_V3_ID, address(adapter));
        adapter.setTokenSupport(address(usdc), true);
        vm.stopPrank();

        // 1 WETH = 3000 USDC (6 decimals): rate scales 18-decimal input to 6-decimal output
        uniRouter.setRate(3000e6);
        quoter.setFeeTier(500, 3000e6, false);
        quoter.setFeeTier(3000, 2990e6, false);
        quoter.setFeeTier(10000, 2900e6, false);

        usdc.mint(address(uniRouter), 10_000_000e6);
        vm.deal(address(this), 100 ether);
        weth.deposit{ value: 100 ether }();
        weth.transfer(address(uniRouter), 100 ether);

        vm.deal(user, 10 ether);
    }

    function test_EthToUsdc_ViaSwap() public {
        bytes memory dexData = abi.encode(false, abi.encode(uint24(500)));
        uint256 expectedOut = ((AMOUNT_IN - FEE) * 3000e6) / 1e18;

        vm.prank(user);
        uint256 amountOut = router.swap{ value: AMOUNT_IN }(
            address(0), address(usdc), AMOUNT_IN, expectedOut, UNISWAP_V3_ID, dexData, _deadline()
        );

        assertEq(amountOut, expectedOut);
        assertEq(usdc.balanceOf(user), expectedOut);
        assertEq(weth.balanceOf(deployer), FEE); // deployer is the fee recipient
        assertEq(uniRouter.lastRecipient(), address(router));
        _assertNothingStuck();
    }

    function test_UsdcToEth_ViaSwap() public {
        uniRouter.setRate(uint256(1e30) / 3000); // 3000 USDC (6 decimals) -> ~1 ETH (18 decimals)
        uint256 usdcIn = 3000e6;
        usdc.mint(user, usdcIn);
        uint256 ethBefore = user.balance;

        vm.startPrank(user);
        usdc.approve(address(router), usdcIn);
        uint256 amountOut = router.swap(
            address(usdc),
            address(0),
            usdcIn,
            0,
            UNISWAP_V3_ID,
            abi.encode(false, abi.encode(uint24(3000))),
            _deadline()
        );
        vm.stopPrank();

        uint256 usdcFee = (usdcIn * 5) / 10000;
        assertEq(amountOut, ((usdcIn - usdcFee) * uniRouter.rate()) / 1e18);
        assertEq(user.balance, ethBefore + amountOut);
        assertEq(usdc.balanceOf(deployer), usdcFee);
        _assertNothingStuck();
    }

    function test_SwapExactInput_UsesBestFeeTierFromQuoter() public {
        vm.prank(user);
        uint256 amountOut =
            router.swapExactInput{ value: AMOUNT_IN }(address(0), address(usdc), AMOUNT_IN, 0, _deadline());

        assertEq(uniRouter.lastFee(), 500);
        assertEq(amountOut, ((AMOUNT_IN - FEE) * 3000e6) / 1e18);
        _assertNothingStuck();
    }

    function test_RevertWhen_SlippageExceededEndToEnd() public {
        bytes memory dexData = abi.encode(false, abi.encode(uint24(500)));
        uint256 tooHigh = (AMOUNT_IN * 3000e6) / 1e18; // ignores the router fee, so it cannot be met

        vm.expectRevert(bytes("Too little received"));
        vm.prank(user);
        router.swap{ value: AMOUNT_IN }(
            address(0), address(usdc), AMOUNT_IN, tooHigh, UNISWAP_V3_ID, dexData, _deadline()
        );
    }

    function _deadline() internal view returns (uint256) {
        return block.timestamp + 20 minutes;
    }

    function _assertNothingStuck() internal view {
        assertEq(weth.balanceOf(address(router)), 0, "router WETH");
        assertEq(usdc.balanceOf(address(router)), 0, "router USDC");
        assertEq(address(router).balance, 0, "router ETH");
        assertEq(weth.balanceOf(address(adapter)), 0, "adapter WETH");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter USDC");
        assertEq(address(adapter).balance, 0, "adapter ETH");
    }
}
