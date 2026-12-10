// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { UniswapV2Adapter } from "../../src/adapters/UniswapV2Adapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockUniswapV2Router } from "../mocks/MockVenues.sol";

/// @title UniswapV2AdapterTest
/// @notice Unit tests for UniswapV2Adapter against a mock V2 router
contract UniswapV2AdapterTest is Test {
    UniswapV2Adapter internal adapter;
    MockUniswapV2Router internal v2Router;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenMid;
    MockERC20 internal tokenOut;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");

    uint256 internal constant AMOUNT_IN = 50e18;

    function setUp() public {
        tokenIn = new MockERC20("Token In", "TIN", 18);
        tokenMid = new MockERC20("Token Mid", "TMID", 18);
        tokenOut = new MockERC20("Token Out", "TOUT", 18);
        v2Router = new MockUniswapV2Router();

        vm.prank(owner);
        adapter = new UniswapV2Adapter(address(v2Router), "SushiSwap");

        tokenOut.mint(address(v2Router), 1_000_000e18);
        tokenIn.mint(caller, 1_000_000e18);
        vm.prank(caller);
        tokenIn.approve(address(adapter), type(uint256).max);
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.router()), address(v2Router));
        assertEq(adapter.dexName(), "SushiSwap");
        assertEq(adapter.owner(), owner);

        (string memory name, address routerAddr) = adapter.getDexInfo();
        assertEq(name, "SushiSwap");
        assertEq(routerAddr, address(v2Router));
    }

    function test_RevertWhen_ConstructedWithZeroRouter() public {
        vm.expectRevert(UniswapV2Adapter.InvalidRouter.selector);
        new UniswapV2Adapter(address(0), "Broken");
    }

    // ============ Swaps ============

    function test_Swap_PaysCallerWithFiveMinuteDeadline() public {
        v2Router.setRate(1.5e18);

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 75e18, _path2());

        assertEq(amountOut, 75e18);
        assertEq(tokenOut.balanceOf(caller), 75e18);
        assertEq(v2Router.lastTo(), caller);
        assertEq(v2Router.lastAmountOutMin(), 75e18);
        assertEq(v2Router.lastDeadline(), block.timestamp + 300);
        assertEq(tokenIn.balanceOf(address(adapter)), 0);
    }

    function test_Swap_MultiHopPath() public {
        address[] memory path = new address[](3);
        path[0] = address(tokenIn);
        path[1] = address(tokenMid);
        path[2] = address(tokenOut);

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 0, abi.encode(path));

        assertEq(amountOut, AMOUNT_IN);
        assertEq(tokenOut.balanceOf(caller), AMOUNT_IN);
    }

    function test_RevertWhen_PathTooShort() public {
        address[] memory path = new address[](1);
        path[0] = address(tokenIn);

        vm.expectRevert(bytes("Invalid path"));
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 0, abi.encode(path));
    }

    function test_RevertWhen_PathDoesNotStartWithTokenIn() public {
        address[] memory path = new address[](2);
        path[0] = address(tokenMid);
        path[1] = address(tokenOut);

        vm.expectRevert(bytes("Path must start with tokenIn"));
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 0, abi.encode(path));
    }

    function test_RevertWhen_PathDoesNotEndWithTokenOut() public {
        address[] memory path = new address[](2);
        path[0] = address(tokenIn);
        path[1] = address(tokenMid);

        vm.expectRevert(bytes("Path must end with tokenOut"));
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 0, abi.encode(path));
    }

    function test_RevertWhen_VenueRejectsSlippage() public {
        vm.expectRevert(bytes("UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT"));
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, AMOUNT_IN + 1, _path2());
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        v2Router.setEnforceMinOut(false);

        vm.expectRevert(UniswapV2Adapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, AMOUNT_IN + 1, _path2());
    }

    // ============ Quotes and Pair Support ============

    function test_GetQuote_DirectPath() public {
        v2Router.setRate(2e18);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(tokenIn), address(tokenOut), AMOUNT_IN);

        assertEq(amountOut, AMOUNT_IN * 2);
        address[] memory path = abi.decode(extraData, (address[]));
        assertEq(path.length, 2);
        assertEq(path[0], address(tokenIn));
        assertEq(path[1], address(tokenOut));
    }

    function test_GetQuote_ZeroWhenRouterReverts() public {
        v2Router.setRevertOnQuote(true);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(tokenIn), address(tokenOut), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
    }

    function test_IsPairSupported() public {
        assertFalse(adapter.isPairSupported(address(tokenIn), address(tokenOut)));

        vm.startPrank(owner);
        adapter.setTokenSupport(address(tokenIn), true);
        adapter.setTokenSupport(address(tokenOut), true);
        vm.stopPrank();

        assertTrue(adapter.isPairSupported(address(tokenIn), address(tokenOut)));
    }

    // ============ Admin ============

    function test_SetRouter() public {
        address newRouter = makeAddr("newRouter");
        vm.prank(owner);
        adapter.setRouter(newRouter, "PancakeSwap V2");

        assertEq(address(adapter.router()), newRouter);
        assertEq(adapter.dexName(), "PancakeSwap V2");
    }

    function test_RevertWhen_SetRouterZero() public {
        vm.expectRevert(UniswapV2Adapter.InvalidRouter.selector);
        vm.prank(owner);
        adapter.setRouter(address(0), "Broken");
    }

    function test_RevertWhen_BatchSetTokenSupportLengthMismatch() public {
        vm.expectRevert(bytes("Length mismatch"));
        vm.prank(owner);
        adapter.batchSetTokenSupport(new address[](1), new bool[](2));
    }

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setRouter(attacker, "Evil");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(tokenIn), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.batchSetTokenSupport(new address[](0), new bool[](0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(tokenIn), attacker, 1);
        vm.stopPrank();
    }

    // ============ Helpers ============

    function _path2() internal view returns (bytes memory) {
        address[] memory path = new address[](2);
        path[0] = address(tokenIn);
        path[1] = address(tokenOut);
        return abi.encode(path);
    }
}
