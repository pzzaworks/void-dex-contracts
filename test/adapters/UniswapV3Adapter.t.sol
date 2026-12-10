// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { UniswapV3Adapter } from "../../src/adapters/UniswapV3Adapter.sol";
import { MockERC20, MockWETH } from "../mocks/MockTokens.sol";
import { MockUniswapV3Router, MockQuoterV2 } from "../mocks/MockVenues.sol";

/// @title UniswapV3AdapterTest
/// @notice Unit tests for UniswapV3Adapter against mock SwapRouter and QuoterV2
contract UniswapV3AdapterTest is Test {
    UniswapV3Adapter internal adapter;
    MockUniswapV3Router internal swapRouter;
    MockQuoterV2 internal quoter;
    MockWETH internal weth;
    MockERC20 internal usdc;
    MockERC20 internal dai;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");

    uint256 internal constant AMOUNT_IN = 100e18;

    function setUp() public {
        weth = new MockWETH();
        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai", "DAI", 18);
        swapRouter = new MockUniswapV3Router();
        quoter = new MockQuoterV2();

        vm.prank(owner);
        adapter = new UniswapV3Adapter(address(swapRouter), address(quoter), address(weth));

        // Venue liquidity
        dai.mint(address(swapRouter), 1_000_000e18);
        usdc.mint(address(swapRouter), 1_000_000e18);
        vm.deal(address(this), 1_000 ether);
        weth.deposit{ value: 1_000 ether }();
        weth.transfer(address(swapRouter), 1_000 ether);

        usdc.mint(caller, 1_000_000e18);
        vm.prank(caller);
        usdc.approve(address(adapter), type(uint256).max);
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.swapRouter()), address(swapRouter));
        assertEq(address(adapter.quoter()), address(quoter));
        assertEq(address(adapter.weth()), address(weth));
        assertEq(adapter.owner(), owner);
        assertTrue(adapter.supportedTokens(address(0)));
        assertTrue(adapter.supportedTokens(address(weth)));
        assertEq(adapter.FEE_LOW(), 500);
        assertEq(adapter.FEE_MEDIUM(), 3000);
        assertEq(adapter.FEE_HIGH(), 10000);

        (string memory name, address dexRouter) = adapter.getDexInfo();
        assertEq(name, "Uniswap V3");
        assertEq(dexRouter, address(swapRouter));
    }

    function test_RevertWhen_ConstructedWithZeroRouter() public {
        vm.expectRevert(UniswapV3Adapter.InvalidRouter.selector);
        new UniswapV3Adapter(address(0), address(quoter), address(weth));
    }

    // ============ Swaps ============

    function test_Swap_SingleHop_PaysCallerDirectly() public {
        bytes memory extraData = abi.encode(false, abi.encode(uint24(500)));

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(usdc), address(dai), AMOUNT_IN, AMOUNT_IN, extraData);

        assertEq(amountOut, AMOUNT_IN);
        assertEq(dai.balanceOf(caller), AMOUNT_IN);
        assertEq(swapRouter.lastFee(), 500);
        assertEq(swapRouter.lastRecipient(), caller);
        assertEq(swapRouter.lastAmountOutMinimum(), AMOUNT_IN);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_Swap_MultiHop_UsesEncodedPath() public {
        bytes memory path = abi.encodePacked(address(usdc), uint24(500), address(weth), uint24(3000), address(dai));
        bytes memory extraData = abi.encode(true, abi.encode(path));
        swapRouter.setRate(2e18);

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(usdc), address(dai), AMOUNT_IN, 0, extraData);

        assertEq(amountOut, AMOUNT_IN * 2);
        assertEq(dai.balanceOf(caller), AMOUNT_IN * 2);
        assertEq(swapRouter.lastPath(), path);
        assertEq(swapRouter.lastRecipient(), caller);
    }

    function test_Swap_EthInput_WrapsMsgValue() public {
        bytes memory extraData = abi.encode(false, abi.encode(uint24(3000)));
        vm.deal(caller, AMOUNT_IN);

        vm.prank(caller);
        uint256 amountOut = adapter.swap{ value: AMOUNT_IN }(address(0), address(dai), AMOUNT_IN, 0, extraData);

        assertEq(amountOut, AMOUNT_IN);
        assertEq(dai.balanceOf(caller), AMOUNT_IN);
        assertEq(weth.balanceOf(address(swapRouter)), 1_000 ether + AMOUNT_IN);
    }

    function test_Swap_EthOutput_UnwrapsAndSendsEth() public {
        bytes memory extraData = abi.encode(false, abi.encode(uint24(3000)));
        uint256 callerEthBefore = caller.balance;

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(usdc), address(0), AMOUNT_IN, 0, extraData);

        assertEq(amountOut, AMOUNT_IN);
        // Router pays the adapter, which unwraps and forwards ETH
        assertEq(swapRouter.lastRecipient(), address(adapter));
        assertEq(caller.balance, callerEthBefore + AMOUNT_IN);
        assertEq(weth.balanceOf(address(adapter)), 0);
        assertEq(address(adapter).balance, 0);
    }

    function test_RevertWhen_VenueRejectsSlippage() public {
        bytes memory extraData = abi.encode(false, abi.encode(uint24(3000)));

        vm.expectRevert(bytes("Too little received"));
        vm.prank(caller);
        adapter.swap(address(usdc), address(dai), AMOUNT_IN, AMOUNT_IN + 1, extraData);
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        // Venue skips its own check, so the adapter's post-swap check must catch it
        swapRouter.setEnforceMinOut(false);
        bytes memory extraData = abi.encode(false, abi.encode(uint24(3000)));

        vm.expectRevert(UniswapV3Adapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(usdc), address(dai), AMOUNT_IN, AMOUNT_IN + 1, extraData);
    }

    function test_RevertWhen_CallerHasNotApproved() public {
        bytes memory extraData = abi.encode(false, abi.encode(uint24(3000)));
        usdc.mint(attacker, AMOUNT_IN);

        vm.expectRevert();
        vm.prank(attacker);
        adapter.swap(address(usdc), address(dai), AMOUNT_IN, 0, extraData);
    }

    // ============ Quotes ============

    function test_GetQuote_PicksBestFeeTier() public {
        quoter.setFeeTier(500, 0.99e18, false);
        quoter.setFeeTier(3000, 1.01e18, false);
        quoter.setFeeTier(10000, 0.5e18, false);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(usdc), address(dai), AMOUNT_IN);

        assertEq(amountOut, (AMOUNT_IN * 1.01e18) / 1e18);
        (bool isMultiHop, bytes memory swapData) = abi.decode(extraData, (bool, bytes));
        assertFalse(isMultiHop);
        assertEq(abi.decode(swapData, (uint24)), 3000);
    }

    function test_GetQuote_SkipsTiersWithoutLiquidity() public {
        quoter.setFeeTier(500, 5e18, true);
        quoter.setFeeTier(3000, 1e18, true);
        quoter.setFeeTier(10000, 0.9e18, false);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(usdc), address(dai), AMOUNT_IN);

        assertEq(amountOut, (AMOUNT_IN * 0.9e18) / 1e18);
        (, bytes memory swapData) = abi.decode(extraData, (bool, bytes));
        assertEq(abi.decode(swapData, (uint24)), 10000);
    }

    function test_GetQuote_ZeroWhenQuoterUnset() public {
        UniswapV3Adapter noQuoter = new UniswapV3Adapter(address(swapRouter), address(0), address(weth));
        (uint256 amountOut, bytes memory extraData) = noQuoter.getQuote(address(usdc), address(dai), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
    }

    // ============ Pair Support ============

    function test_IsPairSupported_RequiresBothTokensWhitelisted() public {
        assertFalse(adapter.isPairSupported(address(usdc), address(dai)));

        vm.startPrank(owner);
        adapter.setTokenSupport(address(usdc), true);
        assertFalse(adapter.isPairSupported(address(usdc), address(dai)));
        adapter.setTokenSupport(address(dai), true);
        vm.stopPrank();

        assertTrue(adapter.isPairSupported(address(usdc), address(dai)));
        // Native ETH is resolved to WETH
        assertTrue(adapter.isPairSupported(address(0), address(dai)));
    }

    function test_BatchSetTokenSupport() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(dai);
        bool[] memory flags = new bool[](2);
        flags[0] = true;
        flags[1] = true;

        vm.prank(owner);
        adapter.batchSetTokenSupport(tokens, flags);

        assertTrue(adapter.supportedTokens(address(usdc)));
        assertTrue(adapter.supportedTokens(address(dai)));
    }

    function test_RevertWhen_BatchSetTokenSupportLengthMismatch() public {
        address[] memory tokens = new address[](2);
        bool[] memory flags = new bool[](1);

        vm.expectRevert(bytes("Length mismatch"));
        vm.prank(owner);
        adapter.batchSetTokenSupport(tokens, flags);
    }

    // ============ Admin ============

    function test_SetContracts() public {
        address newRouter = makeAddr("newRouter");
        vm.prank(owner);
        adapter.setContracts(newRouter, address(0), address(weth));
        assertEq(address(adapter.swapRouter()), newRouter);
        assertEq(address(adapter.quoter()), address(0));
    }

    function test_RevertWhen_SetContractsZeroRouter() public {
        vm.expectRevert(UniswapV3Adapter.InvalidRouter.selector);
        vm.prank(owner);
        adapter.setContracts(address(0), address(quoter), address(weth));
    }

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        address[] memory tokens = new address[](0);
        bool[] memory flags = new bool[](0);

        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setContracts(attacker, attacker, attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(usdc), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.batchSetTokenSupport(tokens, flags);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(usdc), attacker, 1);
        vm.stopPrank();
    }

    function test_EmergencyWithdraw() public {
        usdc.mint(address(adapter), 7e6);
        vm.deal(address(adapter), 1 ether);

        vm.startPrank(owner);
        adapter.emergencyWithdraw(address(usdc), owner, 7e6);
        adapter.emergencyWithdraw(address(0), owner, 1 ether);
        vm.stopPrank();

        assertEq(usdc.balanceOf(owner), 7e6);
        assertEq(owner.balance, 1 ether);
    }
}
