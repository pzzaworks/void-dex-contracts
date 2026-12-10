// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { UniswapV4Adapter, PoolKey, Currency } from "../../src/adapters/UniswapV4Adapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockV4Router } from "../mocks/MockVenues.sol";

/// @title UniswapV4AdapterTest
/// @notice Unit tests for UniswapV4Adapter pool registry and swap path against a mock V4 router
contract UniswapV4AdapterTest is Test {
    event PoolRegistered(bytes32 indexed poolKeyHash, address currency0, address currency1, uint24 fee);

    UniswapV4Adapter internal adapter;
    MockV4Router internal v4Router;
    MockERC20 internal token0;
    MockERC20 internal token1;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");
    address internal poolManager = makeAddr("poolManager");

    uint256 internal constant AMOUNT_IN = 10e18;

    function setUp() public {
        MockERC20 a = new MockERC20("Token A", "TKA", 18);
        MockERC20 b = new MockERC20("Token B", "TKB", 18);
        // Keep token0 < token1 so the expected swap direction is explicit
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        v4Router = new MockV4Router();

        vm.prank(owner);
        adapter = new UniswapV4Adapter(poolManager, address(v4Router));

        token0.mint(address(v4Router), 1_000_000e18);
        token1.mint(address(v4Router), 1_000_000e18);
        token0.mint(caller, 1_000_000e18);
        token1.mint(caller, 1_000_000e18);
        vm.startPrank(caller);
        token0.approve(address(adapter), type(uint256).max);
        token1.approve(address(adapter), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.poolManager()), poolManager);
        assertEq(address(adapter.router()), address(v4Router));
        assertEq(adapter.owner(), owner);

        (string memory name, address managerAddr) = adapter.getDexInfo();
        assertEq(name, "Uniswap V4");
        assertEq(managerAddr, poolManager);
    }

    function test_RevertWhen_ConstructedWithZeroPoolManager() public {
        vm.expectRevert(UniswapV4Adapter.InvalidPoolManager.selector);
        new UniswapV4Adapter(address(0), address(v4Router));
    }

    function test_RevertWhen_ConstructedWithZeroRouter() public {
        vm.expectRevert(UniswapV4Adapter.InvalidRouter.selector);
        new UniswapV4Adapter(poolManager, address(0));
    }

    // ============ Pool Registry ============

    function test_RegisterPool_SortsCurrencies() public {
        vm.prank(owner);
        // Registered in reverse order on purpose
        adapter.registerPool(address(token1), address(token0), 3000, 60, address(0));

        assertTrue(adapter.isPairSupported(address(token0), address(token1)));
        assertTrue(adapter.isPairSupported(address(token1), address(token0)));
    }

    function test_IsPairSupported_FalseForUnregisteredPair() public view {
        assertFalse(adapter.isPairSupported(address(token0), address(token1)));
    }

    function test_RevertWhen_GetQuoteForRegisteredPool() public {
        _registerDefaultPool();

        vm.expectRevert(UniswapV4Adapter.QuoteUnsupported.selector);
        adapter.getQuote(address(token0), address(token1), AMOUNT_IN);
    }

    function test_RevertWhen_GetQuoteForUnregisteredPair() public {
        vm.expectRevert(UniswapV4Adapter.QuoteUnsupported.selector);
        adapter.getQuote(address(token0), address(token1), AMOUNT_IN);
    }

    // ============ Swaps ============

    function test_Swap_ZeroForOne_ForwardsOutputToCaller() public {
        _registerDefaultPool();
        v4Router.setRate(2e18);
        bytes memory extraData = _defaultSwapData(true);

        uint256 before = token1.balanceOf(caller);
        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(token0), address(token1), AMOUNT_IN, AMOUNT_IN * 2, extraData);

        assertEq(amountOut, AMOUNT_IN * 2);
        assertEq(token1.balanceOf(caller) - before, AMOUNT_IN * 2);
        assertTrue(v4Router.lastZeroForOne());
        assertEq(v4Router.lastFee(), 3000);
        assertEq(v4Router.lastAmountOutMinimum(), AMOUNT_IN * 2);
        assertEq(token0.balanceOf(address(adapter)), 0);
        assertEq(token1.balanceOf(address(adapter)), 0);
    }

    function test_RevertWhen_SwapUnregisteredPool() public {
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });

        vm.expectRevert(UniswapV4Adapter.InvalidPool.selector);
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, 0, abi.encode(key, true));
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        _registerDefaultPool();
        v4Router.setEnforceMinOut(false);
        bytes memory extraData = _defaultSwapData(true);

        vm.expectRevert(UniswapV4Adapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, AMOUNT_IN + 1, extraData);
    }

    // ============ Admin ============

    function test_SetPoolManagerAndRouter() public {
        address newManager = makeAddr("newManager");
        address newRouter = makeAddr("newRouter");

        vm.startPrank(owner);
        adapter.setPoolManager(newManager);
        adapter.setRouter(newRouter);
        vm.stopPrank();

        assertEq(address(adapter.poolManager()), newManager);
        assertEq(address(adapter.router()), newRouter);
    }

    function test_RevertWhen_SetZeroPoolManagerOrRouter() public {
        vm.startPrank(owner);
        vm.expectRevert(UniswapV4Adapter.InvalidPoolManager.selector);
        adapter.setPoolManager(address(0));
        vm.expectRevert(UniswapV4Adapter.InvalidRouter.selector);
        adapter.setRouter(address(0));
        vm.stopPrank();
    }

    function test_BatchRegisterPools_RegistersEveryPool() public {
        MockERC20 tokenC = new MockERC20("Token C", "TKC", 18);
        (
            address[] memory c0,
            address[] memory c1,
            uint24[] memory fees,
            int24[] memory spacings,
            address[] memory hooks
        ) = _batchArgs(address(tokenC));

        vm.expectEmit(false, false, false, true, address(adapter));
        emit PoolRegistered(bytes32(0), address(token0), address(token1), 3000);
        vm.prank(owner);
        adapter.batchRegisterPools(c0, c1, fees, spacings, hooks);

        assertTrue(adapter.isPairSupported(address(token0), address(token1)));
        assertTrue(adapter.isPairSupported(address(tokenC), address(token1)));
    }

    function test_RevertWhen_NonOwnerBatchRegistersPools() public {
        (
            address[] memory c0,
            address[] memory c1,
            uint24[] memory fees,
            int24[] memory spacings,
            address[] memory hooks
        ) = _batchArgs(makeAddr("tokenC"));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vm.prank(attacker);
        adapter.batchRegisterPools(c0, c1, fees, spacings, hooks);
    }

    function test_RevertWhen_BatchRegisterPoolsLengthMismatch() public {
        vm.expectRevert(bytes("Length mismatch"));
        vm.prank(owner);
        adapter.batchRegisterPools(
            new address[](2), new address[](1), new uint24[](2), new int24[](2), new address[](2)
        );
    }

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.registerPool(address(token0), address(token1), 3000, 60, address(0));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setPoolManager(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setRouter(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(token0), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(token0), attacker, 1);
        vm.stopPrank();
    }

    // ============ Helpers ============

    /// @dev extraData for the default 0.3% pool, built off-chain style since getQuote does not provide it
    function _defaultSwapData(bool zeroForOne) internal view returns (bytes memory) {
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
        return abi.encode(key, zeroForOne);
    }

    /// @dev Two pools: token0/token1 at 0.3% and tokenC/token1 at 0.05% (tick spacing 10)
    function _batchArgs(address tokenC)
        internal
        view
        returns (
            address[] memory c0,
            address[] memory c1,
            uint24[] memory fees,
            int24[] memory spacings,
            address[] memory hooks
        )
    {
        c0 = new address[](2);
        c1 = new address[](2);
        fees = new uint24[](2);
        spacings = new int24[](2);
        hooks = new address[](2);
        c0[0] = address(token0);
        c1[0] = address(token1);
        fees[0] = 3000;
        spacings[0] = 60;
        c0[1] = tokenC;
        c1[1] = address(token1);
        fees[1] = 500;
        spacings[1] = 10;
    }

    function _registerDefaultPool() internal {
        vm.prank(owner);
        adapter.registerPool(address(token0), address(token1), 3000, 60, address(0));
    }
}
