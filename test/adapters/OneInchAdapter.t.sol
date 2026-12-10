// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { OneInchAdapter, IAggregationRouterV6 } from "../../src/adapters/OneInchAdapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockOneInchRouter } from "../mocks/MockVenues.sol";

/// @title OneInchAdapterTest
/// @notice Unit tests for OneInchAdapter against a mock AggregationRouterV6
contract OneInchAdapterTest is Test {
    event RouterUpdated(address indexed oldRouter, address indexed newRouter);

    OneInchAdapter internal adapter;
    MockOneInchRouter internal aggregator;
    MockERC20 internal tokenIn;
    MockERC20 internal tokenOut;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");
    address internal executor = makeAddr("executor");

    uint256 internal constant AMOUNT_IN = 5e18;

    function setUp() public {
        tokenIn = new MockERC20("Token In", "TIN", 18);
        tokenOut = new MockERC20("Token Out", "TOUT", 18);
        aggregator = new MockOneInchRouter();

        vm.prank(owner);
        adapter = new OneInchAdapter(address(aggregator));

        tokenOut.mint(address(aggregator), 1_000_000e18);
        tokenIn.mint(caller, 1_000_000e18);
        vm.prank(caller);
        tokenIn.approve(address(adapter), type(uint256).max);
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.aggregationRouter()), address(aggregator));
        assertEq(adapter.owner(), owner);
        assertTrue(adapter.supportedTokens(address(0)));

        (string memory name, address router) = adapter.getDexInfo();
        assertEq(name, "1inch");
        assertEq(router, address(aggregator));
    }

    function test_RevertWhen_ConstructedWithZeroRouter() public {
        vm.expectRevert(OneInchAdapter.InvalidRouter.selector);
        new OneInchAdapter(address(0));
    }

    // ============ Swaps ============

    function test_Swap_Erc20_DeliversToDescribedReceiver() public {
        aggregator.setRate(3e18);
        bytes memory extraData = _extraData(address(tokenIn), caller, AMOUNT_IN, AMOUNT_IN * 3);

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, AMOUNT_IN * 3, extraData);

        assertEq(amountOut, AMOUNT_IN * 3);
        assertEq(tokenOut.balanceOf(caller), AMOUNT_IN * 3);
        assertEq(aggregator.lastExecutor(), executor);
        assertEq(aggregator.lastData(), hex"c0ffee");
        assertEq(tokenIn.balanceOf(address(adapter)), 0);
    }

    function test_Swap_Eth_ForwardsValue() public {
        bytes memory extraData = _extraData(address(0), caller, AMOUNT_IN, 0);
        vm.deal(caller, AMOUNT_IN);

        vm.prank(caller);
        uint256 amountOut = adapter.swap{ value: AMOUNT_IN }(address(0), address(tokenOut), AMOUNT_IN, 0, extraData);

        assertEq(amountOut, AMOUNT_IN);
        assertEq(aggregator.lastValue(), AMOUNT_IN);
        assertEq(address(aggregator).balance, AMOUNT_IN);
    }

    function test_RevertWhen_AggregatorRejectsSlippage() public {
        bytes memory extraData = _extraData(address(tokenIn), caller, AMOUNT_IN, AMOUNT_IN + 1);

        vm.expectRevert(bytes("Return amount is not enough"));
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, 0, extraData);
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        bytes memory extraData = _extraData(address(tokenIn), caller, AMOUNT_IN, 0);

        vm.expectRevert(OneInchAdapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(tokenIn), address(tokenOut), AMOUNT_IN, AMOUNT_IN + 1, extraData);
    }

    // ============ Quotes and Pair Support ============

    function test_RevertWhen_GetQuote_NoOnchainQuoter() public {
        vm.expectRevert(OneInchAdapter.QuoteUnsupported.selector);
        adapter.getQuote(address(tokenIn), address(tokenOut), AMOUNT_IN);
    }

    function test_IsPairSupported() public {
        assertFalse(adapter.isPairSupported(address(tokenIn), address(tokenOut)));

        address[] memory tokens = new address[](2);
        tokens[0] = address(tokenIn);
        tokens[1] = address(tokenOut);
        bool[] memory flags = new bool[](2);
        flags[0] = true;
        flags[1] = true;
        vm.prank(owner);
        adapter.batchSetTokenSupport(tokens, flags);

        assertTrue(adapter.isPairSupported(address(tokenIn), address(tokenOut)));
        assertTrue(adapter.isPairSupported(address(0), address(tokenOut)));
    }

    // ============ Admin ============

    function test_SetRouter_EmitsOldAndNew() public {
        address newRouter = makeAddr("newRouter");

        vm.expectEmit(true, true, false, false, address(adapter));
        emit RouterUpdated(address(aggregator), newRouter);
        vm.prank(owner);
        adapter.setRouter(newRouter);

        assertEq(address(adapter.aggregationRouter()), newRouter);
    }

    function test_RevertWhen_SetZeroRouter() public {
        vm.expectRevert(OneInchAdapter.InvalidRouter.selector);
        vm.prank(owner);
        adapter.setRouter(address(0));
    }

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setRouter(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(tokenIn), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.batchSetTokenSupport(new address[](0), new bool[](0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(tokenIn), attacker, 1);
        vm.stopPrank();
    }

    // ============ Helpers ============

    function _extraData(address srcToken, address receiver, uint256 amount, uint256 minReturn)
        internal
        view
        returns (bytes memory)
    {
        IAggregationRouterV6.SwapDescription memory desc = IAggregationRouterV6.SwapDescription({
            srcToken: srcToken,
            dstToken: address(tokenOut),
            srcReceiver: payable(executor),
            dstReceiver: payable(receiver),
            amount: amount,
            minReturnAmount: minReturn,
            flags: 0
        });
        return abi.encode(executor, desc, hex"c0ffee");
    }
}
