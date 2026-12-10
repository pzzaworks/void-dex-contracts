// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import {
    UniswapV4Adapter,
    PoolKey,
    Currency,
    IUniversalRouter,
    IV4Router
} from "../../src/adapters/UniswapV4Adapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockPermit2, MockUniversalRouter } from "../mocks/MockUniswapV4.sol";

/// @title UniswapV4AdapterTest
/// @notice Unit tests for UniswapV4Adapter: pool registry, Universal Router encoding, Permit2 approvals,
///         ERC20 and native ETH swaps, against a mock Universal Router and a mock Permit2 at the canonical address
contract UniswapV4AdapterTest is Test {
    event PoolRegistered(bytes32 indexed poolKeyHash, address currency0, address currency1, uint24 fee);

    UniswapV4Adapter internal adapter;
    MockUniversalRouter internal universalRouter;
    MockPermit2 internal permit2;
    MockERC20 internal token0;
    MockERC20 internal token1;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");
    address internal poolManager = makeAddr("poolManager");

    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 internal constant AMOUNT_IN = 10e18;

    function setUp() public {
        MockERC20 a = new MockERC20("Token A", "TKA", 18);
        MockERC20 b = new MockERC20("Token B", "TKB", 18);
        // Keep token0 < token1 so the expected swap direction is explicit
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);

        vm.etch(PERMIT2, address(new MockPermit2()).code);
        permit2 = MockPermit2(PERMIT2);
        universalRouter = new MockUniversalRouter();

        vm.prank(owner);
        adapter = new UniswapV4Adapter(poolManager, address(universalRouter));

        token0.mint(address(universalRouter), 1_000_000e18);
        token1.mint(address(universalRouter), 1_000_000e18);
        vm.deal(address(universalRouter), 1_000 ether);
        token0.mint(caller, 1_000_000e18);
        token1.mint(caller, 1_000_000e18);
        vm.deal(caller, 1_000 ether);
        vm.startPrank(caller);
        token0.approve(address(adapter), type(uint256).max);
        token1.approve(address(adapter), type(uint256).max);
        vm.stopPrank();
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.poolManager()), poolManager);
        assertEq(address(adapter.router()), address(universalRouter));
        assertEq(adapter.owner(), owner);
        assertEq(adapter.PERMIT2(), PERMIT2);

        (string memory name, address managerAddr) = adapter.getDexInfo();
        assertEq(name, "Uniswap V4");
        assertEq(managerAddr, poolManager);
    }

    function test_RevertWhen_ConstructedWithZeroPoolManager() public {
        vm.expectRevert(UniswapV4Adapter.InvalidPoolManager.selector);
        new UniswapV4Adapter(address(0), address(universalRouter));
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

    function test_RegisterPool_NativeEthPoolIsRecognised() public {
        _registerNativePool();

        assertTrue(adapter.isPairSupported(address(0), address(token1)));
        assertTrue(adapter.isPairSupported(address(token1), address(0)));
    }

    function test_IsPairSupported_FalseForUnregisteredPair() public view {
        assertFalse(adapter.isPairSupported(address(token0), address(token1)));
        assertFalse(adapter.isPairSupported(address(0), address(token1)));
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

    // ============ Universal Router Encoding ============

    function test_Swap_SendsExactUniversalRouterCalldata() public {
        _registerDefaultPool();
        PoolKey memory key = _key(address(token0), address(token1));
        uint256 minOut = 9e18;

        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, minOut, abi.encode(key, true));

        // Built independently of the adapter, following v4-periphery 545a5d2 / universal-router 2.1.2
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: true,
                amountIn: uint128(AMOUNT_IN),
                amountOutMinimum: uint128(minOut),
                minHopPriceX36: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(address(token0), AMOUNT_IN);
        params[2] = abi.encode(address(token1), minOut);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(hex"060c0f", params);

        bytes memory expected = abi.encodeCall(IUniversalRouter.execute, (hex"10", inputs, block.timestamp));
        assertEq(universalRouter.lastCalldata(), expected);
        assertEq(universalRouter.lastValue(), 0);
        assertEq(universalRouter.lastDeadline(), block.timestamp);
    }

    function test_Swap_OneForZero_EncodesReversedCurrencies() public {
        _registerDefaultPool();

        vm.prank(caller);
        adapter.swap(address(token1), address(token0), AMOUNT_IN, 0, _defaultSwapData(false));

        (,, bytes[] memory params) = _decodeLastExecute();
        IV4Router.ExactInputSingleParams memory swapParams = abi.decode(params[0], (IV4Router.ExactInputSingleParams));
        assertFalse(swapParams.zeroForOne);
        (address settleCurrency,) = abi.decode(params[1], (address, uint256));
        (address takeCurrency,) = abi.decode(params[2], (address, uint256));
        assertEq(settleCurrency, address(token1));
        assertEq(takeCurrency, address(token0));
    }

    // ============ ERC20 Swaps ============

    function test_Swap_Erc20_UsesPermit2AndForwardsOutput() public {
        _registerDefaultPool();
        universalRouter.setRate(2e18);

        uint256 before = token1.balanceOf(caller);
        vm.prank(caller);
        uint256 amountOut =
            adapter.swap(address(token0), address(token1), AMOUNT_IN, AMOUNT_IN * 2, _defaultSwapData(true));

        assertEq(amountOut, AMOUNT_IN * 2);
        assertEq(token1.balanceOf(caller) - before, AMOUNT_IN * 2);
        assertEq(token0.balanceOf(address(universalRouter)), 1_000_000e18 + AMOUNT_IN);
        _assertAdapterClean();
    }

    function test_Swap_Erc20_LeavesNoStandingApprovals() public {
        _registerDefaultPool();

        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, 0, _defaultSwapData(true));

        // ERC20 allowance to Permit2 and the Permit2 allowance to the router are both fully consumed
        assertEq(token0.allowance(address(adapter), PERMIT2), 0);
        (uint160 amount, uint48 expiration) =
            permit2.allowance(address(adapter), address(token0), address(universalRouter));
        assertEq(amount, 0);
        assertEq(expiration, block.timestamp);
    }

    function test_RevertWhen_Erc20SwapSendsEth() public {
        _registerDefaultPool();

        vm.expectRevert(UniswapV4Adapter.InvalidNativeAmount.selector);
        vm.prank(caller);
        adapter.swap{ value: 1 }(address(token0), address(token1), AMOUNT_IN, 0, _defaultSwapData(true));
    }

    // ============ Native ETH Swaps ============

    function test_Swap_NativeEthInput_ForwardsValue() public {
        _registerNativePool();
        universalRouter.setRate(3000e18);
        uint256 ethIn = 1 ether;

        uint256 before = token1.balanceOf(caller);
        vm.prank(caller);
        uint256 amountOut = adapter.swap{ value: ethIn }(
            address(0), address(token1), ethIn, 2900e18, abi.encode(_key(address(0), address(token1)), true)
        );

        assertEq(amountOut, 3000e18);
        assertEq(token1.balanceOf(caller) - before, 3000e18);
        assertEq(universalRouter.lastValue(), ethIn);
        (,, bytes[] memory params) = _decodeLastExecute();
        (address settleCurrency, uint256 maxIn) = abi.decode(params[1], (address, uint256));
        assertEq(settleCurrency, address(0));
        assertEq(maxIn, ethIn);
        _assertAdapterClean();
    }

    function test_Swap_NativeEthOutput_SendsEthToCaller() public {
        _registerNativePool();
        universalRouter.setRate(0.0005e18);

        uint256 ethBefore = caller.balance;
        vm.prank(caller);
        uint256 amountOut = adapter.swap(
            address(token1), address(0), 2000e18, 0.9 ether, abi.encode(_key(address(0), address(token1)), false)
        );

        assertEq(amountOut, 1 ether);
        assertEq(caller.balance - ethBefore, 1 ether);
        assertEq(universalRouter.lastValue(), 0);
        _assertAdapterClean();
    }

    function test_RevertWhen_NativeInputValueMismatch() public {
        _registerNativePool();
        bytes memory extraData = abi.encode(_key(address(0), address(token1)), true);

        vm.expectRevert(UniswapV4Adapter.InvalidNativeAmount.selector);
        vm.prank(caller);
        adapter.swap{ value: 1 ether - 1 }(address(0), address(token1), 1 ether, 0, extraData);
    }

    // ============ Validation and Slippage ============

    function test_RevertWhen_SwapUnregisteredPool() public {
        vm.expectRevert(UniswapV4Adapter.InvalidPool.selector);
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, 0, _defaultSwapData(true));
    }

    function test_RevertWhen_TokensDoNotMatchPoolDirection() public {
        _registerDefaultPool();

        // zeroForOne = true means token0 in, token1 out; the caller claims the reverse
        vm.expectRevert(UniswapV4Adapter.UnsupportedPair.selector);
        vm.prank(caller);
        adapter.swap(address(token1), address(token0), AMOUNT_IN, 0, _defaultSwapData(true));
    }

    function test_RevertWhen_UniversalRouterRejectsSlippage() public {
        _registerDefaultPool();

        vm.expectRevert(
            abi.encodeWithSelector(MockUniversalRouter.V4TooLittleReceived.selector, AMOUNT_IN + 1, AMOUNT_IN)
        );
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, AMOUNT_IN + 1, _defaultSwapData(true));
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        _registerDefaultPool();
        universalRouter.setEnforceMinOut(false);

        vm.expectRevert(UniswapV4Adapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), AMOUNT_IN, AMOUNT_IN + 1, _defaultSwapData(true));
    }

    function test_RevertWhen_AmountExceedsUint128() public {
        _registerDefaultPool();
        uint256 tooLarge = uint256(type(uint128).max) + 1;
        token0.mint(caller, tooLarge);

        vm.expectRevert();
        vm.prank(caller);
        adapter.swap(address(token0), address(token1), tooLarge, 0, _defaultSwapData(true));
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
        return abi.encode(_key(address(token0), address(token1)), zeroForOne);
    }

    /// @dev Hookless 0.3% pool key (currency0 must be the smaller address)
    function _key(address currency0, address currency1) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
    }

    function _registerNativePool() internal {
        vm.prank(owner);
        adapter.registerPool(address(0), address(token1), 3000, 60, address(0));
    }

    /// @dev Decodes the last execute() call the mock Universal Router received
    function _decodeLastExecute()
        internal
        view
        returns (bytes memory commands, bytes memory actions, bytes[] memory params)
    {
        bytes memory data = universalRouter.lastCalldata();
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = data[i + 4];
        }
        bytes[] memory inputs;
        (commands, inputs,) = abi.decode(args, (bytes, bytes[], uint256));
        (actions, params) = abi.decode(inputs[0], (bytes, bytes[]));
    }

    function _assertAdapterClean() internal view {
        assertEq(token0.balanceOf(address(adapter)), 0, "adapter token0");
        assertEq(token1.balanceOf(address(adapter)), 0, "adapter token1");
        assertEq(address(adapter).balance, 0, "adapter ETH");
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
