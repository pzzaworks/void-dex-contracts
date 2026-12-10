// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { VoidDexRouter } from "../src/core/VoidDexRouter.sol";
import { MockERC20, MockWETH } from "./mocks/MockTokens.sol";
import { MockDexAdapter } from "./mocks/MockDexAdapter.sol";
import { OneInchAdapter } from "../src/adapters/OneInchAdapter.sol";
import { UniswapV4Adapter } from "../src/adapters/UniswapV4Adapter.sol";

/// @title VoidDexRouterTest
/// @notice Unit tests for VoidDexRouter using mock tokens and mock adapters (no fork, no network)
contract VoidDexRouterTest is Test {
    // ============ Events (mirrored from VoidDexRouter) ============

    event SwapExecuted(
        bytes32 indexed operationId,
        address indexed user,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 fee,
        bytes32 dexId
    );
    event MultiRouteSwapExecuted(
        bytes32 indexed operationId,
        address indexed user,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 totalAmountOut,
        uint256 routeCount
    );
    event SequentialSwapExecuted(
        bytes32 indexed operationId,
        address indexed user,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 hopCount
    );
    event DexAdapterRegistered(bytes32 indexed dexId, address indexed adapter, string name);
    event DexAdapterRemoved(bytes32 indexed dexId);
    event FeeConfigUpdated(uint256 feeBps, address feeRecipient);
    event WETHUpdated(address indexed weth);

    // ============ Fixtures ============

    bytes32 internal constant DEX_A = keccak256("dex_a");
    bytes32 internal constant DEX_B = keccak256("dex_b");
    bytes32 internal constant DEX_UNKNOWN = keccak256("unknown");
    bytes32 internal constant DEX_ONEINCH = keccak256("oneinch");
    bytes32 internal constant DEX_V4 = keccak256("uniswap_v4");

    uint256 internal constant AMOUNT_IN = 1000e18;
    uint256 internal constant DEFAULT_FEE = (AMOUNT_IN * 5) / 10000; // 0.5e18
    uint256 internal constant AMOUNT_AFTER_FEE = AMOUNT_IN - DEFAULT_FEE; // 999.5e18

    VoidDexRouter internal router;
    MockWETH internal weth;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    MockERC20 internal tokenC;
    MockDexAdapter internal adapterA; // pays 2x
    MockDexAdapter internal adapterB; // pays 3x

    address internal admin = makeAddr("admin");
    address internal feeRecipient = makeAddr("feeRecipient");
    address internal user = makeAddr("user");
    address internal attacker = makeAddr("attacker");

    function setUp() public {
        weth = new MockWETH();
        tokenA = new MockERC20("Token A", "TKA", 18);
        tokenB = new MockERC20("Token B", "TKB", 18);
        tokenC = new MockERC20("Token C", "TKC", 18);

        adapterA = new MockDexAdapter("Dex A", 2e18);
        adapterB = new MockDexAdapter("Dex B", 3e18);

        vm.startPrank(admin);
        router = new VoidDexRouter(address(weth), feeRecipient);
        router.registerDexAdapter(DEX_A, address(adapterA));
        router.registerDexAdapter(DEX_B, address(adapterB));
        vm.stopPrank();

        // Liquidity for the mock adapters
        tokenB.mint(address(adapterA), 1_000_000e18);
        tokenB.mint(address(adapterB), 1_000_000e18);
        tokenC.mint(address(adapterB), 1_000_000e18);
        _fundWeth(address(adapterA), 10_000 ether);

        // User balances and approvals
        tokenA.mint(user, 1_000_000e18);
        vm.prank(user);
        tokenA.approve(address(router), type(uint256).max);
        vm.deal(user, 10_000 ether);
    }

    // ============ Deployment ============

    function test_Constructor_SetsInitialState() public view {
        assertEq(address(router.weth()), address(weth));
        assertEq(router.feeRecipient(), feeRecipient);
        assertEq(router.feeBps(), 5);
        assertEq(router.PERCENTAGE_BASE(), 10000);
        assertFalse(router.paused());
    }

    function test_Constructor_GrantsAllRolesToDeployer() public view {
        assertTrue(router.hasRole(router.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(router.hasRole(router.ADMIN_ROLE(), admin));
        assertTrue(router.hasRole(router.OPERATOR_ROLE(), admin));
        assertTrue(router.hasRole(router.GUARDIAN_ROLE(), admin));

        assertFalse(router.hasRole(router.DEFAULT_ADMIN_ROLE(), user));
        assertFalse(router.hasRole(router.ADMIN_ROLE(), user));
        assertFalse(router.hasRole(router.GUARDIAN_ROLE(), user));
    }

    function test_Constructor_StartsWithNoAdapters() public {
        VoidDexRouter fresh = new VoidDexRouter(address(weth), feeRecipient);
        (bytes32[] memory ids, address[] memory adapters) = fresh.getAllDexAdapters();
        assertEq(ids.length, 0);
        assertEq(adapters.length, 0);
    }

    // ============ Access Control ============

    function test_RevertWhen_NonAdminRegistersAdapter() public {
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.registerDexAdapter(DEX_UNKNOWN, address(adapterA));
    }

    function test_RevertWhen_NonAdminRemovesAdapter() public {
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.removeDexAdapter(DEX_A);
    }

    function test_RevertWhen_NonAdminSetsFeeConfig() public {
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.setFeeConfig(0, attacker);
    }

    function test_RevertWhen_NonAdminSetsFeeExemption() public {
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.setFeeExemption(attacker, true);
    }

    function test_RevertWhen_NonAdminSetsWeth() public {
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.setWETH(attacker);
    }

    function test_RevertWhen_NonAdminEmergencyWithdraws() public {
        tokenA.mint(address(router), 1e18);
        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.emergencyWithdraw(address(tokenA), attacker, 1e18);
    }

    function test_RevertWhen_NonGuardianPauses() public {
        _expectMissingRole(attacker, router.GUARDIAN_ROLE());
        vm.prank(attacker);
        router.pause();
    }

    function test_RevertWhen_NonAdminUnpauses() public {
        vm.prank(admin);
        router.pause();

        _expectMissingRole(attacker, router.ADMIN_ROLE());
        vm.prank(attacker);
        router.unpause();
    }

    function test_GuardianCanPauseButNotUnpause() public {
        address guardian = makeAddr("guardian");
        bytes32 guardianRole = router.GUARDIAN_ROLE();
        vm.prank(admin);
        router.grantRole(guardianRole, guardian);

        vm.prank(guardian);
        router.pause();
        assertTrue(router.paused());

        _expectMissingRole(guardian, router.ADMIN_ROLE());
        vm.prank(guardian);
        router.unpause();
    }

    function test_RevertWhen_NonDefaultAdminGrantsRole() public {
        bytes32 adminRole = router.ADMIN_ROLE();
        _expectMissingRole(attacker, router.DEFAULT_ADMIN_ROLE());
        vm.prank(attacker);
        router.grantRole(adminRole, attacker);
    }

    // ============ Adapter Registry ============

    function test_RegisterDexAdapter_StoresAndEmits() public {
        MockDexAdapter adapterC = new MockDexAdapter("Dex C", 1e18);
        bytes32 dexC = keccak256("dex_c");

        vm.expectEmit(true, true, false, true, address(router));
        emit DexAdapterRegistered(dexC, address(adapterC), "Dex C");
        vm.prank(admin);
        router.registerDexAdapter(dexC, address(adapterC));

        assertEq(router.dexAdapters(dexC), address(adapterC));
        assertEq(router.dexIds(2), dexC);
    }

    function test_RegisterDexAdapter_ReplacingDoesNotDuplicateId() public {
        MockDexAdapter replacement = new MockDexAdapter("Dex A v2", 1e18);
        vm.prank(admin);
        router.registerDexAdapter(DEX_A, address(replacement));

        (bytes32[] memory ids, address[] memory adapters) = router.getAllDexAdapters();
        assertEq(ids.length, 2);
        assertEq(ids[0], DEX_A);
        assertEq(adapters[0], address(replacement));
    }

    function test_RevertWhen_RegisteringZeroAdapter() public {
        vm.expectRevert(VoidDexRouter.InvalidAdapter.selector);
        vm.prank(admin);
        router.registerDexAdapter(DEX_UNKNOWN, address(0));
    }

    function test_RemoveDexAdapter_SwapsAndPops() public {
        vm.expectEmit(true, false, false, false, address(router));
        emit DexAdapterRemoved(DEX_A);
        vm.prank(admin);
        router.removeDexAdapter(DEX_A);

        assertEq(router.dexAdapters(DEX_A), address(0));
        (bytes32[] memory ids, address[] memory adapters) = router.getAllDexAdapters();
        assertEq(ids.length, 1);
        assertEq(ids[0], DEX_B);
        assertEq(adapters[0], address(adapterB));
    }

    function test_RevertWhen_RemovingUnknownAdapter() public {
        vm.expectRevert(VoidDexRouter.InvalidAdapter.selector);
        vm.prank(admin);
        router.removeDexAdapter(DEX_UNKNOWN);
    }

    function test_GetDexInfo() public view {
        (string memory name, address dexRouter) = router.getDexInfo(DEX_B);
        assertEq(name, "Dex B");
        assertEq(dexRouter, address(adapterB));

        (name, dexRouter) = router.getDexInfo(DEX_UNKNOWN);
        assertEq(name, "");
        assertEq(dexRouter, address(0));
    }

    // ============ Fee Configuration and Math ============

    function test_SetFeeConfig_UpdatesAndEmits() public {
        address newRecipient = makeAddr("newRecipient");
        vm.expectEmit(false, false, false, true, address(router));
        emit FeeConfigUpdated(100, newRecipient);
        vm.prank(admin);
        router.setFeeConfig(100, newRecipient);

        assertEq(router.feeBps(), 100);
        assertEq(router.feeRecipient(), newRecipient);
    }

    function test_RevertWhen_FeeAboveOnePercent() public {
        vm.expectRevert(VoidDexRouter.FeeTooHigh.selector);
        vm.prank(admin);
        router.setFeeConfig(101, feeRecipient);
    }

    function test_CalculateFee_DefaultAndExempt() public {
        assertEq(router.calculateFee(user, AMOUNT_IN), DEFAULT_FEE);

        vm.prank(admin);
        router.setFeeExemption(user, true);
        assertEq(router.calculateFee(user, AMOUNT_IN), 0);
    }

    function test_CalculateFee_RoundsDown() public view {
        // 1999 * 5 / 10000 = 0.9995 -> 0
        assertEq(router.calculateFee(user, 1999), 0);
        assertEq(router.calculateFee(user, 2000), 1);
    }

    function testFuzz_CalculateFee(uint256 feeBps, uint256 amount) public {
        feeBps = bound(feeBps, 0, 100);
        amount = bound(amount, 0, type(uint128).max);

        vm.prank(admin);
        router.setFeeConfig(feeBps, feeRecipient);

        uint256 fee = router.calculateFee(user, amount);
        assertEq(fee, (amount * feeBps) / 10000);
        assertLe(fee, amount / 100);
    }

    // ============ swap (single route) ============

    function test_Swap_ERC20ToERC20_ChargesFeeAndPaysUser() public {
        uint256 expectedOut = AMOUNT_AFTER_FEE * 2;

        vm.expectEmit(false, true, false, true, address(router));
        emit SwapExecuted(
            bytes32(0), user, address(tokenA), address(tokenB), AMOUNT_IN, expectedOut, DEFAULT_FEE, DEX_A
        );

        vm.prank(user);
        uint256 amountOut =
            router.swap(address(tokenA), address(tokenB), AMOUNT_IN, expectedOut, DEX_A, hex"beef", _deadline());

        assertEq(amountOut, expectedOut);
        assertEq(tokenB.balanceOf(user), expectedOut);
        assertEq(tokenA.balanceOf(feeRecipient), DEFAULT_FEE);
        assertEq(adapterA.lastAmountIn(), AMOUNT_AFTER_FEE);
        assertEq(adapterA.lastMinAmountOut(), expectedOut);
        assertEq(adapterA.lastExtraData(), hex"beef");
        _assertRouterHoldsNothing();
    }

    function test_Swap_FeeExemptPaysNoFee() public {
        vm.prank(admin);
        router.setFeeExemption(user, true);

        vm.prank(user);
        uint256 amountOut = router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());

        assertEq(amountOut, AMOUNT_IN * 2);
        assertEq(tokenA.balanceOf(feeRecipient), 0);
        assertEq(adapterA.lastAmountIn(), AMOUNT_IN);
    }

    function test_Swap_ZeroFeeBpsPaysNoFee() public {
        vm.prank(admin);
        router.setFeeConfig(0, feeRecipient);

        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());

        assertEq(tokenA.balanceOf(feeRecipient), 0);
        assertEq(adapterA.lastAmountIn(), AMOUNT_IN);
    }

    function test_Swap_FeeStaysInRouterWhenRecipientUnset() public {
        vm.prank(admin);
        router.setFeeConfig(5, address(0));

        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());

        assertEq(adapterA.lastAmountIn(), AMOUNT_AFTER_FEE);
        assertEq(tokenA.balanceOf(address(router)), DEFAULT_FEE);
    }

    function test_Swap_EthInput_WrapsAndChargesFeeInWeth() public {
        uint256 userEthBefore = user.balance;

        vm.prank(user);
        uint256 amountOut =
            router.swap{ value: AMOUNT_IN }(address(0), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());

        assertEq(amountOut, AMOUNT_AFTER_FEE * 2);
        assertEq(user.balance, userEthBefore - AMOUNT_IN);
        assertEq(weth.balanceOf(feeRecipient), DEFAULT_FEE);
        assertEq(adapterA.lastTokenIn(), address(weth));
        assertEq(tokenB.balanceOf(user), amountOut);
        _assertRouterHoldsNothing();
    }

    function test_Swap_EthOutput_UnwrapsAndSendsEth() public {
        adapterA.setRate(1e18);
        uint256 userEthBefore = user.balance;

        vm.prank(user);
        uint256 amountOut = router.swap(address(tokenA), address(0), AMOUNT_IN, 0, DEX_A, "", _deadline());

        assertEq(amountOut, AMOUNT_AFTER_FEE);
        assertEq(adapterA.lastTokenOut(), address(weth));
        assertEq(user.balance, userEthBefore + amountOut);
        assertEq(weth.balanceOf(user), 0);
        _assertRouterHoldsNothing();
    }

    function test_RevertWhen_SwapEthWithInsufficientValue() public {
        vm.expectRevert(VoidDexRouter.InsufficientValue.selector);
        vm.prank(user);
        router.swap{ value: AMOUNT_IN - 1 }(address(0), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());
    }

    function test_RevertWhen_SwapZeroAmount() public {
        vm.expectRevert(VoidDexRouter.InvalidAmount.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), 0, 0, DEX_A, "", _deadline());
    }

    function test_RevertWhen_SwapUnknownDex() public {
        vm.expectRevert(VoidDexRouter.InvalidAdapter.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_UNKNOWN, "", _deadline());
    }

    function test_RevertWhen_SwapOutputBelowMinimum() public {
        // Adapter does not enforce the minimum, so the router's own check must catch it
        adapterA.setEnforceMinOut(false);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_AFTER_FEE * 2 + 1, DEX_A, "", _deadline());
    }

    function test_RevertWhen_SwapWhilePaused() public {
        vm.prank(admin);
        router.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());
    }

    function test_Swap_WorksAgainAfterUnpause() public {
        vm.startPrank(admin);
        router.pause();
        router.unpause();
        vm.stopPrank();

        vm.prank(user);
        assertEq(
            router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline()), AMOUNT_AFTER_FEE * 2
        );
    }

    function test_RevertWhen_AdapterReentersRouter() public {
        adapterA.setReenterCalldata(
            abi.encodeCall(
                VoidDexRouter.swap, (address(tokenA), address(tokenB), 1e18, 0, DEX_A, bytes(""), _deadline())
            )
        );

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", _deadline());
    }

    function testFuzz_Swap_ConservesValue(uint256 amountIn, uint256 feeBps) public {
        amountIn = bound(amountIn, 1, 100_000e18);
        feeBps = bound(feeBps, 0, 100);
        vm.prank(admin);
        router.setFeeConfig(feeBps, feeRecipient);

        uint256 fee = (amountIn * feeBps) / 10000;

        vm.prank(user);
        uint256 amountOut = router.swap(address(tokenA), address(tokenB), amountIn, 0, DEX_A, "", _deadline());

        assertEq(tokenA.balanceOf(feeRecipient), fee);
        assertEq(adapterA.lastAmountIn(), amountIn - fee);
        assertEq(amountOut, (amountIn - fee) * 2);
        _assertRouterHoldsNothing();
    }

    // ============ Deadline ============

    function test_RevertWhen_SwapDeadlineExpired() public {
        vm.warp(1_000_000);

        vm.expectRevert(VoidDexRouter.DeadlineExpired.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", block.timestamp - 1);
    }

    function test_Swap_DeadlineAtExactBoundarySucceeds() public {
        vm.warp(1_000_000);

        vm.prank(user);
        uint256 amountOut = router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", block.timestamp);
        assertEq(amountOut, AMOUNT_AFTER_FEE * 2);
    }

    function test_Swap_FutureDeadlineSucceeds() public {
        // Literal timestamps: with via_ir, a deadline derived from block.timestamp can be re-read after vm.warp
        uint256 deadline = 1_000_000 + 20 minutes;

        // Still valid one second before the deadline, and exactly at it
        vm.warp(deadline - 1);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", deadline);

        vm.warp(deadline);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", deadline);

        vm.warp(deadline + 1);
        vm.expectRevert(VoidDexRouter.DeadlineExpired.selector);
        vm.prank(user);
        router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", deadline);
    }

    function test_RevertWhen_MultiRouteDeadlineExpired() public {
        vm.warp(1_000_000);
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](1);
        routes[0] = _route(DEX_A, 10000, 0);

        vm.expectRevert(VoidDexRouter.DeadlineExpired.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, block.timestamp - 1);
    }

    function test_RevertWhen_SequentialDeadlineExpired() public {
        vm.warp(1_000_000);
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](1);
        steps[0] = _hop(DEX_A, address(tokenB), 0);

        vm.expectRevert(VoidDexRouter.DeadlineExpired.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), AMOUNT_IN, 0, steps, block.timestamp - 1);
    }

    function test_RevertWhen_SwapExactInputDeadlineExpired() public {
        vm.warp(1_000_000);

        vm.expectRevert(VoidDexRouter.DeadlineExpired.selector);
        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, block.timestamp - 1);
    }

    function test_DeadlineCheckedBeforeAnyTransfer() public {
        vm.warp(1_000_000);
        uint256 balanceBefore = tokenA.balanceOf(user);

        vm.prank(user);
        try router.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, DEX_A, "", 0) {
            fail();
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), VoidDexRouter.DeadlineExpired.selector);
        }
        assertEq(tokenA.balanceOf(user), balanceBefore);
        assertEq(adapterA.swapCount(), 0);
    }

    // ============ swapMultiRoute (split routing) ============

    function test_SwapMultiRoute_SplitsByPercentage() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 6000, 0);
        routes[1] = _route(DEX_B, 4000, 0);

        uint256 splitA = (AMOUNT_AFTER_FEE * 6000) / 10000;
        uint256 splitB = (AMOUNT_AFTER_FEE * 4000) / 10000;
        uint256 expectedOut = splitA * 2 + splitB * 3;

        vm.expectEmit(false, true, false, true, address(router));
        emit MultiRouteSwapExecuted(bytes32(0), user, address(tokenA), address(tokenB), AMOUNT_IN, expectedOut, 2);

        vm.prank(user);
        uint256 totalOut =
            router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, expectedOut, routes, _deadline());

        assertEq(totalOut, expectedOut);
        assertEq(adapterA.lastAmountIn(), splitA);
        assertEq(adapterB.lastAmountIn(), splitB);
        assertEq(tokenB.balanceOf(user), expectedOut);
        assertEq(tokenA.balanceOf(feeRecipient), DEFAULT_FEE);
    }

    function test_SwapMultiRoute_SkipsZeroSplits() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 10000, 0);
        routes[1] = _route(DEX_B, 0, 0);

        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());

        assertEq(adapterA.swapCount(), 1);
        assertEq(adapterB.swapCount(), 0);
    }

    function test_SwapMultiRoute_LeavesRoundingDustInRouter() public {
        // 3 equal-ish splits of an amount that does not divide evenly
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](3);
        routes[0] = _route(DEX_A, 3333, 0);
        routes[1] = _route(DEX_A, 3333, 0);
        routes[2] = _route(DEX_B, 3334, 0);

        vm.prank(admin);
        router.setFeeExemption(user, true);

        uint256 amountIn = 10001;
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), amountIn, 0, routes, _deadline());

        uint256 routed = (amountIn * 3333) / 10000 * 2 + (amountIn * 3334) / 10000;
        assertEq(tokenA.balanceOf(address(router)), amountIn - routed);
    }

    function test_RevertWhen_MultiRoutePercentagesBelowTotal() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 5000, 0);
        routes[1] = _route(DEX_B, 4999, 0);

        vm.expectRevert(VoidDexRouter.InvalidPercentage.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRoutePercentagesAboveTotal() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 5000, 0);
        routes[1] = _route(DEX_B, 5001, 0);

        vm.expectRevert(VoidDexRouter.InvalidPercentage.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRouteHasNoRoutes() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](0);

        vm.expectRevert(VoidDexRouter.NoRoutes.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRouteZeroAmount() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](1);
        routes[0] = _route(DEX_A, 10000, 0);

        vm.expectRevert(VoidDexRouter.InvalidAmount.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), 0, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRouteUnknownDex() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 5000, 0);
        routes[1] = _route(DEX_UNKNOWN, 5000, 0);

        vm.expectRevert(VoidDexRouter.InvalidAdapter.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRouteStepBelowMinimum() public {
        adapterB.setEnforceMinOut(false);
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](2);
        routes[0] = _route(DEX_A, 5000, 0);
        routes[1] = _route(DEX_B, 5000, type(uint256).max);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    function test_RevertWhen_MultiRouteTotalBelowMinimum() public {
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](1);
        routes[0] = _route(DEX_A, 10000, 0);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapMultiRoute(
            address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_AFTER_FEE * 2 + 1, routes, _deadline()
        );
    }

    function test_RevertWhen_MultiRouteWhilePaused() public {
        vm.prank(admin);
        router.pause();
        VoidDexRouter.RouteStep[] memory routes = new VoidDexRouter.RouteStep[](1);
        routes[0] = _route(DEX_A, 10000, 0);

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(user);
        router.swapMultiRoute(address(tokenA), address(tokenB), AMOUNT_IN, 0, routes, _deadline());
    }

    // ============ swapSequential (multi-hop) ============

    function test_SwapSequential_ChainsHops() public {
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](2);
        steps[0] = _hop(DEX_A, address(tokenB), 0);
        steps[1] = _hop(DEX_B, address(tokenC), 0);

        uint256 expectedOut = AMOUNT_AFTER_FEE * 2 * 3;

        vm.expectEmit(false, true, false, true, address(router));
        emit SequentialSwapExecuted(bytes32(0), user, address(tokenA), address(tokenC), AMOUNT_IN, expectedOut, 2);

        vm.prank(user);
        uint256 finalOut = router.swapSequential(address(tokenA), AMOUNT_IN, expectedOut, steps, _deadline());

        assertEq(finalOut, expectedOut);
        assertEq(adapterB.lastTokenIn(), address(tokenB));
        assertEq(adapterB.lastAmountIn(), AMOUNT_AFTER_FEE * 2);
        assertEq(tokenC.balanceOf(user), expectedOut);
        assertEq(tokenA.balanceOf(feeRecipient), DEFAULT_FEE);
        _assertRouterHoldsNothing();
    }

    function test_RevertWhen_SequentialHasNoSteps() public {
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](0);

        vm.expectRevert(VoidDexRouter.NoRoutes.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), AMOUNT_IN, 0, steps, _deadline());
    }

    function test_RevertWhen_SequentialZeroAmount() public {
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](1);
        steps[0] = _hop(DEX_A, address(tokenB), 0);

        vm.expectRevert(VoidDexRouter.InvalidAmount.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), 0, 0, steps, _deadline());
    }

    function test_RevertWhen_SequentialUnknownDex() public {
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](2);
        steps[0] = _hop(DEX_A, address(tokenB), 0);
        steps[1] = _hop(DEX_UNKNOWN, address(tokenC), 0);

        vm.expectRevert(VoidDexRouter.InvalidAdapter.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), AMOUNT_IN, 0, steps, _deadline());
    }

    function test_RevertWhen_SequentialHopBelowMinimum() public {
        adapterA.setEnforceMinOut(false);
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](2);
        steps[0] = _hop(DEX_A, address(tokenB), AMOUNT_AFTER_FEE * 2 + 1);
        steps[1] = _hop(DEX_B, address(tokenC), 0);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), AMOUNT_IN, 0, steps, _deadline());
    }

    function test_RevertWhen_SequentialFinalBelowMinimum() public {
        VoidDexRouter.SequentialStep[] memory steps = new VoidDexRouter.SequentialStep[](2);
        steps[0] = _hop(DEX_A, address(tokenB), 0);
        steps[1] = _hop(DEX_B, address(tokenC), 0);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapSequential(address(tokenA), AMOUNT_IN, AMOUNT_AFTER_FEE * 6 + 1, steps, _deadline());
    }

    // ============ swapExactInput (on-chain best route) ============

    function test_SwapExactInput_PicksBestQuote() public {
        vm.expectEmit(false, true, false, true, address(router));
        emit SwapExecuted(
            bytes32(0), user, address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_AFTER_FEE * 3, DEFAULT_FEE, DEX_B
        );

        vm.prank(user);
        uint256 amountOut = router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, _deadline());

        assertEq(amountOut, AMOUNT_AFTER_FEE * 3);
        assertEq(adapterA.swapCount(), 0);
        assertEq(adapterB.swapCount(), 1);
        // The quote's extraData is forwarded to the winning adapter
        assertEq(adapterB.lastExtraData(), abi.encode("Dex B"));
    }

    function test_SwapExactInput_SkipsAdaptersWhoseQuoteReverts() public {
        adapterB.setRevertOnQuote(true);

        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, _deadline());

        assertEq(adapterA.swapCount(), 1);
        assertEq(adapterB.swapCount(), 0);
    }

    function test_RevertWhen_SwapExactInputQuoteBelowMinimum() public {
        // Best quote is on the gross amount: 1000e18 * 3
        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_IN * 3 + 1, _deadline());
    }

    function test_RevertWhen_SwapExactInputFilledBelowMinimum() public {
        // Quote passes (3000e18 gross) but the fee-reduced fill (2998.5e18) does not
        adapterB.setEnforceMinOut(false);

        vm.expectRevert(VoidDexRouter.InsufficientOutput.selector);
        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_IN * 3, _deadline());
    }

    function test_RevertWhen_SwapExactInputHasNoUsableAdapter() public {
        adapterA.setRevertOnQuote(true);
        adapterB.setRevertOnQuote(true);

        vm.expectRevert(VoidDexRouter.NoDexAdapters.selector);
        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, _deadline());
    }

    function test_RevertWhen_SwapExactInputZeroAmount() public {
        vm.expectRevert(VoidDexRouter.InvalidAmount.selector);
        vm.prank(user);
        router.swapExactInput(address(tokenA), address(tokenB), 0, 0, _deadline());
    }

    // ============ Quotes and Pair Support ============

    function test_GetBestRoute() public {
        VoidDexRouter.RouteResult memory best = router.getBestRoute(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(best.dexId, DEX_B);
        assertEq(best.dexAdapter, address(adapterB));
        assertEq(best.amountOut, AMOUNT_IN * 3);
    }

    function test_GetAllQuotes_LeavesFailedQuotesEmpty() public {
        adapterA.setRevertOnQuote(true);

        VoidDexRouter.RouteResult[] memory quotes = router.getAllQuotes(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(quotes.length, 2);
        assertEq(quotes[0].dexAdapter, address(0));
        assertEq(quotes[0].amountOut, 0);
        assertEq(quotes[1].dexId, DEX_B);
        assertEq(quotes[1].amountOut, AMOUNT_IN * 3);
    }

    function test_BestRoute_SkipsAdaptersWithoutOnchainQuotes() public {
        (OneInchAdapter oneInch, UniswapV4Adapter v4) = _registerAdaptersWithoutQuotes(router, admin);
        // Every real quote is below 1:1, the amount the old V4 and Balancer placeholders reported
        adapterA.setRate(0.5e18);
        adapterB.setRate(0.9e18);

        VoidDexRouter.RouteResult memory best = router.getBestRoute(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(best.dexId, DEX_B);
        assertEq(best.amountOut, (AMOUNT_IN * 0.9e18) / 1e18);

        VoidDexRouter.RouteResult[] memory quotes = router.getAllQuotes(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(quotes.length, 4);
        assertEq(quotes[2].dexAdapter, address(0), "1inch quote must be empty");
        assertEq(quotes[3].dexAdapter, address(0), "V4 quote must be empty");

        vm.prank(user);
        uint256 amountOut = router.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, _deadline());
        assertEq(amountOut, (AMOUNT_AFTER_FEE * 0.9e18) / 1e18);
        assertEq(adapterB.swapCount(), 1);
        assertEq(tokenA.balanceOf(address(oneInch)), 0);
        assertEq(tokenA.balanceOf(address(v4)), 0);
    }

    function test_RevertWhen_OnlyAdaptersWithoutOnchainQuotes() public {
        VoidDexRouter quoteless = new VoidDexRouter(address(weth), feeRecipient);
        _registerAdaptersWithoutQuotes(quoteless, address(this));

        VoidDexRouter.RouteResult memory best = quoteless.getBestRoute(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(best.dexAdapter, address(0));
        assertEq(best.amountOut, 0);

        vm.startPrank(user);
        tokenA.approve(address(quoteless), AMOUNT_IN);
        vm.expectRevert(VoidDexRouter.NoDexAdapters.selector);
        quoteless.swapExactInput(address(tokenA), address(tokenB), AMOUNT_IN, 0, _deadline());
        vm.stopPrank();
    }

    function test_IsPairSupported() public {
        adapterA.setPairSupported(false);
        adapterB.setPairSupported(false);
        assertFalse(router.isPairSupported(address(tokenA), address(tokenB)));

        // A reverting adapter is ignored rather than bubbling up
        adapterA.setRevertOnPairCheck(true);
        adapterB.setPairSupported(true);
        assertTrue(router.isPairSupported(address(tokenA), address(tokenB)));
    }

    // ============ Admin Utilities ============

    function test_SetWETH_UpdatesAndEmits() public {
        address newWeth = makeAddr("newWeth");
        vm.expectEmit(true, false, false, false, address(router));
        emit WETHUpdated(newWeth);
        vm.prank(admin);
        router.setWETH(newWeth);
        assertEq(address(router.weth()), newWeth);
    }

    function test_EmergencyWithdraw_Erc20AndEth() public {
        address treasury = makeAddr("treasury");
        tokenA.mint(address(router), 5e18);
        vm.deal(address(router), 2 ether);

        vm.startPrank(admin);
        router.emergencyWithdraw(address(tokenA), treasury, 5e18);
        router.emergencyWithdraw(address(0), treasury, 2 ether);
        vm.stopPrank();

        assertEq(tokenA.balanceOf(treasury), 5e18);
        assertEq(treasury.balance, 2 ether);
    }

    function test_RevertWhen_EmergencyWithdrawEthToRejectingReceiver() public {
        vm.deal(address(router), 1 ether);

        vm.expectRevert(VoidDexRouter.TransferFailed.selector);
        vm.prank(admin);
        // tokenA has no receive/fallback, so the ETH transfer fails
        router.emergencyWithdraw(address(0), address(tokenA), 1 ether);
    }

    // ============ Helpers ============

    /// @dev A deadline comfortably in the future, like the app default (now + 20 minutes)
    function _deadline() internal view returns (uint256) {
        return block.timestamp + 20 minutes;
    }

    function _route(bytes32 dexId, uint256 percentage, uint256 minAmountOut)
        internal
        pure
        returns (VoidDexRouter.RouteStep memory)
    {
        return
            VoidDexRouter.RouteStep({ dexId: dexId, percentage: percentage, minAmountOut: minAmountOut, dexData: "" });
    }

    function _hop(bytes32 dexId, address tokenOut, uint256 minAmountOut)
        internal
        pure
        returns (VoidDexRouter.SequentialStep memory)
    {
        return
            VoidDexRouter.SequentialStep({ dexId: dexId, tokenOut: tokenOut, minAmountOut: minAmountOut, dexData: "" });
    }

    function _expectMissingRole(address account, bytes32 role) internal {
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, role));
    }

    function _fundWeth(address to, uint256 amount) internal {
        vm.deal(address(this), amount);
        weth.deposit{ value: amount }();
        weth.transfer(to, amount);
    }

    /// @dev Registers the real 1inch and V4 adapters, whose getQuote reverts with QuoteUnsupported.
    ///      The V4 adapter gets a tokenA/tokenB pool so it would be a candidate if it quoted.
    function _registerAdaptersWithoutQuotes(VoidDexRouter target, address routerAdmin)
        internal
        returns (OneInchAdapter oneInch, UniswapV4Adapter v4)
    {
        oneInch = new OneInchAdapter(makeAddr("aggregationRouter"));
        v4 = new UniswapV4Adapter(makeAddr("poolManager"), makeAddr("v4Router"));
        v4.registerPool(address(tokenA), address(tokenB), 3000, 60, address(0));

        vm.startPrank(routerAdmin);
        target.registerDexAdapter(DEX_ONEINCH, address(oneInch));
        target.registerDexAdapter(DEX_V4, address(v4));
        vm.stopPrank();
    }

    function _assertRouterHoldsNothing() internal view {
        assertEq(tokenA.balanceOf(address(router)), 0, "router tokenA");
        assertEq(tokenB.balanceOf(address(router)), 0, "router tokenB");
        assertEq(tokenC.balanceOf(address(router)), 0, "router tokenC");
        assertEq(weth.balanceOf(address(router)), 0, "router WETH");
        assertEq(address(router).balance, 0, "router ETH");
    }
}
