// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { BalancerAdapter } from "../../src/adapters/BalancerAdapter.sol";
import { MockERC20 } from "../mocks/MockTokens.sol";
import { MockBalancerVault } from "../mocks/MockVenues.sol";

/// @title BalancerAdapterTest
/// @notice Unit tests for BalancerAdapter against a mock Balancer V2 Vault
contract BalancerAdapterTest is Test {
    event PoolRegistered(bytes32 indexed poolId, address tokenA, address tokenB);

    BalancerAdapter internal adapter;
    MockBalancerVault internal vault;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    address internal owner = makeAddr("owner");
    address internal caller = makeAddr("caller");
    address internal attacker = makeAddr("attacker");

    bytes32 internal constant POOL_ID = keccak256("balancer-pool");
    uint256 internal constant AMOUNT_IN = 20e18;

    function setUp() public {
        tokenA = new MockERC20("Token A", "TKA", 18);
        tokenB = new MockERC20("Token B", "TKB", 18);
        vault = new MockBalancerVault();

        vm.prank(owner);
        adapter = new BalancerAdapter(address(vault));

        tokenB.mint(address(vault), 1_000_000e18);
        tokenA.mint(caller, 1_000_000e18);
        vm.prank(caller);
        tokenA.approve(address(adapter), type(uint256).max);
    }

    // ============ Deployment ============

    function test_Constructor_SetsState() public view {
        assertEq(address(adapter.vault()), address(vault));
        assertEq(adapter.owner(), owner);

        (string memory name, address vaultAddr) = adapter.getDexInfo();
        assertEq(name, "Balancer");
        assertEq(vaultAddr, address(vault));
    }

    function test_RevertWhen_ConstructedWithZeroVault() public {
        vm.expectRevert(BalancerAdapter.InvalidVault.selector);
        new BalancerAdapter(address(0));
    }

    // ============ Swaps ============

    function test_Swap_GivenInWithLimitAndDeadline() public {
        vault.setRate(0.98e18);
        uint256 expectedOut = (AMOUNT_IN * 0.98e18) / 1e18;

        vm.prank(caller);
        uint256 amountOut = adapter.swap(address(tokenA), address(tokenB), AMOUNT_IN, expectedOut, abi.encode(POOL_ID));

        assertEq(amountOut, expectedOut);
        assertEq(tokenB.balanceOf(caller), expectedOut);
        assertEq(vault.lastPoolId(), POOL_ID);
        assertEq(vault.lastKind(), 0); // GIVEN_IN
        assertEq(vault.lastSender(), address(adapter));
        assertEq(vault.lastRecipient(), caller);
        assertEq(vault.lastLimit(), expectedOut);
        assertEq(vault.lastDeadline(), block.timestamp + 300);
        assertEq(tokenA.balanceOf(address(adapter)), 0);
    }

    function test_RevertWhen_SwapZeroPoolId() public {
        vm.expectRevert(BalancerAdapter.InvalidPool.selector);
        vm.prank(caller);
        adapter.swap(address(tokenA), address(tokenB), AMOUNT_IN, 0, abi.encode(bytes32(0)));
    }

    function test_RevertWhen_VaultRejectsLimit() public {
        vm.expectRevert(bytes("BAL#507"));
        vm.prank(caller);
        adapter.swap(address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_IN + 1, abi.encode(POOL_ID));
    }

    function test_RevertWhen_OutputBelowMinimum() public {
        vault.setEnforceMinOut(false);

        vm.expectRevert(BalancerAdapter.InsufficientOutput.selector);
        vm.prank(caller);
        adapter.swap(address(tokenA), address(tokenB), AMOUNT_IN, AMOUNT_IN + 1, abi.encode(POOL_ID));
    }

    // ============ Pool Registry and Quotes ============

    function test_RegisterPool_BothDirections() public {
        vm.prank(owner);
        adapter.registerPool(address(tokenA), address(tokenB), POOL_ID);

        assertTrue(adapter.isPairSupported(address(tokenA), address(tokenB)));
        assertTrue(adapter.isPairSupported(address(tokenB), address(tokenA)));

        (, bytes memory extraData) = adapter.getQuote(address(tokenB), address(tokenA), AMOUNT_IN);
        assertEq(abi.decode(extraData, (bytes32)), POOL_ID);
    }

    function test_GetQuote_UsesVaultQueryBatchSwap() public {
        vm.prank(owner);
        adapter.registerPool(address(tokenA), address(tokenB), POOL_ID);
        vault.setRate(0.97e18);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(tokenA), address(tokenB), AMOUNT_IN);

        assertEq(amountOut, (AMOUNT_IN * 0.97e18) / 1e18);
        assertEq(abi.decode(extraData, (bytes32)), POOL_ID);
    }

    function test_GetQuote_MatchesSwapOutput() public {
        vm.prank(owner);
        adapter.registerPool(address(tokenA), address(tokenB), POOL_ID);
        vault.setRate(1.25e18);

        (uint256 quoted, bytes memory extraData) = adapter.getQuote(address(tokenA), address(tokenB), AMOUNT_IN);
        vm.prank(caller);
        uint256 swapped = adapter.swap(address(tokenA), address(tokenB), AMOUNT_IN, quoted, extraData);

        assertEq(swapped, quoted);
    }

    function test_GetQuote_ZeroWhenVaultQueryReverts() public {
        vm.prank(owner);
        adapter.registerPool(address(tokenA), address(tokenB), POOL_ID);
        vault.setRevertOnQuery(true);

        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
    }

    function test_GetQuote_ZeroForUnregisteredPair() public {
        (uint256 amountOut, bytes memory extraData) = adapter.getQuote(address(tokenA), address(tokenB), AMOUNT_IN);
        assertEq(amountOut, 0);
        assertEq(extraData.length, 0);
        assertFalse(adapter.isPairSupported(address(tokenA), address(tokenB)));
    }

    function test_RevertWhen_RegisterZeroPoolId() public {
        vm.expectRevert(BalancerAdapter.InvalidPool.selector);
        vm.prank(owner);
        adapter.registerPool(address(tokenA), address(tokenB), bytes32(0));
    }

    function test_BatchRegisterPools_RegistersEveryPool() public {
        address tokenC = makeAddr("tokenC");
        bytes32 poolC = keccak256("balancer-pool-c");
        (address[] memory as_, address[] memory bs, bytes32[] memory ids) = _batchArgs(tokenC, poolC);

        vm.expectEmit(true, false, false, true, address(adapter));
        emit PoolRegistered(POOL_ID, address(tokenA), address(tokenB));
        vm.expectEmit(true, false, false, true, address(adapter));
        emit PoolRegistered(poolC, address(tokenA), tokenC);
        vm.prank(owner);
        adapter.batchRegisterPools(as_, bs, ids);

        assertEq(adapter.poolIds(keccak256(abi.encodePacked(address(tokenB), address(tokenA)))), POOL_ID);
        assertEq(adapter.poolIds(keccak256(abi.encodePacked(tokenC, address(tokenA)))), poolC);
    }

    function test_RevertWhen_NonOwnerBatchRegistersPools() public {
        (address[] memory as_, address[] memory bs, bytes32[] memory ids) =
            _batchArgs(makeAddr("tokenC"), keccak256("balancer-pool-c"));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        vm.prank(attacker);
        adapter.batchRegisterPools(as_, bs, ids);
    }

    function test_RevertWhen_BatchRegisterPoolsHasZeroPoolId() public {
        (address[] memory as_, address[] memory bs, bytes32[] memory ids) = _batchArgs(makeAddr("tokenC"), bytes32(0));

        vm.expectRevert(BalancerAdapter.InvalidPool.selector);
        vm.prank(owner);
        adapter.batchRegisterPools(as_, bs, ids);
    }

    function test_RevertWhen_BatchRegisterPoolsLengthMismatch() public {
        vm.expectRevert(bytes("Length mismatch"));
        vm.prank(owner);
        adapter.batchRegisterPools(new address[](2), new address[](2), new bytes32[](1));
    }

    function _batchArgs(address tokenC, bytes32 poolC)
        internal
        view
        returns (address[] memory as_, address[] memory bs, bytes32[] memory ids)
    {
        as_ = new address[](2);
        bs = new address[](2);
        ids = new bytes32[](2);
        as_[0] = address(tokenA);
        bs[0] = address(tokenB);
        ids[0] = POOL_ID;
        as_[1] = address(tokenA);
        bs[1] = tokenC;
        ids[1] = poolC;
    }

    // ============ Admin ============

    function test_SetVault() public {
        address newVault = makeAddr("newVault");
        vm.prank(owner);
        adapter.setVault(newVault);
        assertEq(address(adapter.vault()), newVault);
    }

    function test_RevertWhen_SetZeroVault() public {
        vm.expectRevert(BalancerAdapter.InvalidVault.selector);
        vm.prank(owner);
        adapter.setVault(address(0));
    }

    function test_RevertWhen_NonOwnerCallsAdminFunctions() public {
        vm.startPrank(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.registerPool(address(tokenA), address(tokenB), POOL_ID);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setVault(attacker);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.setTokenSupport(address(tokenA), true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, attacker));
        adapter.emergencyWithdraw(address(tokenA), attacker, 1);
        vm.stopPrank();
    }
}
