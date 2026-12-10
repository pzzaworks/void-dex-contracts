// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { CurveAdapter } from "../../src/adapters/CurveAdapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockCurvePool } from "../mocks/MockVenues.sol";

/// @title CurveAdapterTest
/// @notice Unit tests for CurveAdapter against a mock Curve plain pool
contract CurveAdapterTest is Test {
    event PoolRegistered(address indexed pool, address tokenA, address tokenB);

    CurveAdapter internal adapter;
    MockCurvePool internal pool;
    MockERC20 internal dai;
    MockERC20 internal usdc;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");

    uint256 internal constant AMOUNT_IN = 1_000e18;

    function setUp() public {
        dai = new MockERC20("Dai", "DAI", 18);
        usdc = new MockERC20("USD Coin", "USDC", 18);

        address[] memory coins = new address[](2);
        coins[0] = address(dai);
        coins[1] = address(usdc);
        pool = new MockCurvePool(coins);

        vm.prank(owner);
        adapter = new CurveAdapter();

        dai.mint(address(pool), 1_000_000e18);
        usdc.mint(address(pool), 1_000_000e18);
        dai.mint(caller, 1_000_000e18);
        vm.prank(caller);
        dai.approve(address(adapter), type(uint256).max);
    }

    // ============ Deployment ============

    function test_Constructor_SetsOwnerAndInfo() public view {
        assertEq(adapter.owner(), owner);
        (string memory name, address router) = adapter.getDexInfo();
        assertEq(name, "Curve");
        assertEq(router, address(0));
    }

    // ============ Swaps ============

    function test_Swap_ExchangesAndForwardsOutput() public {
        pool.setRate(0.999e18);
        uint256 expectedOut = (AMOUNT_IN * 0.999e18) / 1e18;

        vm.prank(caller);
        uint256 amountOut = adapter.swap(
            address(dai), address(usdc), AMOUNT_IN, expectedOut, abi.encode(address(pool), int128(0), int128(1))
        );

        assertEq(amountOut, expectedOut);
        assertEq(usdc.balanceOf(caller), expectedOut);
        assertEq(pool.lastI(), 0);
        assertEq(pool.lastJ(), 1);
        assertEq(pool.lastMinDy(), expectedOut);
        assertEq(dai.balanceOf(address(adapter)), 0);
        assertEq(usdc.balanceOf(address(adapter)), 0);
    }

    function test_RevertWhen_SwapZeroPool() public {
        vm.expectRevert(CurveAdapter.InvalidPool.selector);
        vm.prank(caller);
        adapter.swap(address(dai), address(usdc), AMOUNT_IN, 0, abi.encode(address(0), int128(0), int128(1)));
    }

    function test_RevertWhen_PoolRejectsSlippage() public {
        vm.expectRevert(bytes("Exchange resulted in fewer coins than expected"));
        vm.prank(caller);
        adapter.swap(
            address(dai), address(usdc), AMOUNT_IN, AMOUNT_IN + 1, abi.encode(address(pool), int128(0), int128(1))
        );
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        pool.setEnforceMinOut(false);

        vm.expectRevert(CurveAdapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(
            address(dai), address(usdc), AMOUNT_IN, AMOUNT_IN + 1, abi.encode(address(pool), int128(0), int128(1))
        );
    }

    // ============ Pool Registry and Quotes ============

    function test_RegisterPool_StoresMirroredIndices() public {
        vm.prank(owner);
        adapter.registerPool(address(dai), address(usdc), address(pool), 0, 1);

        assertTrue(adapter.isPairSupported(address(dai), address(usdc)));
        assertTrue(adapter.isPairSupported(address(usdc), address(dai)));

        (, bytes memory forward) = adapter.getQuote(address(dai), address(usdc), AMOUNT_IN);
        (address p, int128 i, int128 j) = abi.decode(forward, (address, int128, int128));
        assertEq(p, address(pool));
        assertEq(i, 0);
        assertEq(j, 1);

        (, bytes memory reverse) = adapter.getQuote(address(usdc), address(dai), AMOUNT_IN);
        (, i, j) = abi.decode(reverse, (address, int128, int128));
        assertEq(i, 1);
        assertEq(j, 0);
    }

    function test_GetQuote_UsesGetDy() public {
        vm.prank(owner);
        adapter.registerPool(address(dai), address(usdc), address(pool), 0, 1);
        pool.setRate(0.997e18);

        (uint256 amountOut,) = adapter.getQuote(address(dai), address(usdc), AMOUNT_IN);
        assertEq(amountOut, (AMOUNT_IN * 0.997e18) / 1e18);
    }

    function test_GetQuote_ZeroWhenGetDyReverts() public {
        vm.prank(owner);
        adapter.registerPool(address(dai), address(usdc), address(pool), 0, 1);
        pool.setRevertOnQuote(true);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(dai), address(usdc), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
    }

    function test_GetQuote_ZeroForUnregisteredPair() public view {
        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(dai), address(usdc), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
    }

    function test_RevertWhen_RegisterZeroPool() public {
        vm.expectRevert(CurveAdapter.InvalidPool.selector);
        vm.prank(owner);
        adapter.registerPool(address(dai), address(usdc), address(0), 0, 1);
    }

    function test_BatchRegisterPools_RegistersEveryPool() public {
        address usdt = makeAddr("usdt");
        (address[] memory as_, address[] memory bs, address[] memory pools, int128[] memory ia, int128[] memory ib) =
            _batchArgs(usdt, address(pool));

        vm.expectEmit(true, false, false, true, address(adapter));
        emit PoolRegistered(address(pool), address(dai), address(usdc));
        vm.expectEmit(true, false, false, true, address(adapter));
        emit PoolRegistered(address(pool), address(dai), usdt);
        vm.prank(owner);
        adapter.batchRegisterPools(as_, bs, pools, ia, ib);

        assertTrue(adapter.isPairSupported(address(usdc), address(dai)));
        (address p, int128 i, int128 j) = adapter.poolInfo(keccak256(abi.encodePacked(usdt, address(dai))));
        assertEq(p, address(pool));
        assertEq(i, 2);
        assertEq(j, 0);
    }

    function test_RevertWhen_NonOwnerBatchRegistersPools() public {
        (address[] memory as_, address[] memory bs, address[] memory pools, int128[] memory ia, int128[] memory ib) =
            _batchArgs(makeAddr("usdt"), address(pool));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vm.prank(attacker);
        adapter.batchRegisterPools(as_, bs, pools, ia, ib);
    }

    function test_RevertWhen_BatchRegisterPoolsHasZeroPool() public {
        (address[] memory as_, address[] memory bs, address[] memory pools, int128[] memory ia, int128[] memory ib) =
            _batchArgs(makeAddr("usdt"), address(0));

        vm.expectRevert(CurveAdapter.InvalidPool.selector);
        vm.prank(owner);
        adapter.batchRegisterPools(as_, bs, pools, ia, ib);
    }

    function test_RevertWhen_BatchRegisterPoolsLengthMismatch() public {
        vm.expectRevert(bytes("Length mismatch"));
        vm.prank(owner);
        adapter.batchRegisterPools(
            new address[](2), new address[](2), new address[](2), new int128[](2), new int128[](1)
        );
    }

    /// @dev dai/usdc on the mock pool, plus dai/usdt on `secondPool` (indices 0 and 2)
    function _batchArgs(address usdt, address secondPool)
        internal
        view
        returns (
            address[] memory as_,
            address[] memory bs,
            address[] memory pools,
            int128[] memory ia,
            int128[] memory ib
        )
    {
        as_ = new address[](2);
        bs = new address[](2);
        pools = new address[](2);
        ia = new int128[](2);
        ib = new int128[](2);
        as_[0] = address(dai);
        bs[0] = address(usdc);
        pools[0] = address(pool);
        ib[0] = 1;
        as_[1] = address(dai);
        bs[1] = usdt;
        pools[1] = secondPool;
        ib[1] = 2;
    }

    // ============ Admin ============

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.registerPool(address(dai), address(usdc), address(pool), 0, 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(dai), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(dai), attacker, 1);
        vm.stopPrank();
    }
}
