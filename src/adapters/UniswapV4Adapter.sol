// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IDexAdapter} from "../interfaces/IDexAdapter.sol";

// Uniswap V4 integration through the Universal Router.
//
// The swap encoding below mirrors these pinned Uniswap sources, which match the verified source of
// Universal Router 2.1.2 on Sepolia (0x7E4f6c5e954Da5c61B3423D81E2277431Ac043f3):
// - Uniswap/universal-router tag 2.1.2 (commit 802fe4c18f47300e0f183e2a42e9146ec2ea9fc3):
//   contracts/interfaces/IUniversalRouter.sol (execute) and contracts/libraries/Commands.sol (V4_SWAP = 0x10)
// - Uniswap/v4-periphery commit 545a5d2a87228167edde48f3b9eda122d1e3c4d6 (universal-router's lib/v4-periphery):
//   src/interfaces/IV4Router.sol (ExactInputSingleParams), src/libraries/Actions.sol
//   (SWAP_EXACT_IN_SINGLE = 0x06, SETTLE_ALL = 0x0c, TAKE_ALL = 0x0f), src/libraries/CalldataDecoder.sol
// The original Sepolia Universal Router (0x3A9D48AB9751398BbFa63ad67599Bb04e4BdF98b) predates the
// `minHopPriceX36` field and is NOT compatible with this encoding; point `router` at a 2.1.x deployment.
//
// Official Sepolia addresses (Uniswap docs, content/protocols/v4/deployments.mdx in Uniswap/docs at
// commit aba1af90d5b85ac6b088c0c891f066460c3ba48f): PoolManager 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543,
// Universal Router 2.1.2 0x7E4f6c5e954Da5c61B3423D81E2277431Ac043f3, Permit2 0x000000000022D473030F116dDEE9F6B43aC78BA3,
// V4Quoter 0x68aFa8b853cAa7a2D40B0F6AEE5C4DbC147C8244.

/// @title Currency
/// @notice Currency type for native ETH (address(0)) and ERC20 tokens
type Currency is address;

/// @title PoolKey
/// @notice Pool identification struct for Uniswap V4
struct PoolKey {
    Currency currency0;
    Currency currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// @title IPoolManager
/// @notice Interface for Uniswap V4 PoolManager (singleton)
interface IPoolManager {
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function swap(
        PoolKey memory key,
        SwapParams memory params,
        bytes calldata hookData
    ) external returns (int256, int256);

    function unlock(bytes calldata data) external returns (bytes memory);
}

/// @title IUniversalRouter
/// @notice Uniswap Universal Router entry point (universal-router 2.1.2)
interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @title IV4Router
/// @notice V4 action parameters decoded by the Universal Router (v4-periphery 545a5d2)
interface IV4Router {
    struct ExactInputSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint256 minHopPriceX36; // 0 disables the per-hop price check
        bytes hookData;
    }
}

/// @title IPermit2
/// @notice Permit2 allowance transfer approval used by the Universal Router to pull ERC20 input
interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @title UniswapV4Adapter
/// @notice Adapter for Uniswap V4 pools, swapping through the Uniswap Universal Router
/// @dev One V4_SWAP command with SWAP_EXACT_IN_SINGLE, SETTLE_ALL and TAKE_ALL. ERC20 input is paid through
///      Permit2 with an allowance of exactly `amountIn` that expires in the same block; native ETH input and
///      output use pools whose currency0 is address(0).
contract UniswapV4Adapter is IDexAdapter, Ownable {
    using SafeERC20 for IERC20;

    /// @notice Canonical Permit2 deployment (same address on every chain)
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    // Universal Router command and V4 action identifiers (see pinned sources above)
    uint8 internal constant V4_SWAP = 0x10;
    uint8 internal constant SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 internal constant SETTLE_ALL = 0x0c;
    uint8 internal constant TAKE_ALL = 0x0f;

    IPoolManager public poolManager;
    IUniversalRouter public router;

    // Pool registry: keccak256(currency0, currency1, fee, tickSpacing, hooks) => PoolKey
    mapping(bytes32 => PoolKey) public poolKeys;

    // Supported tokens
    mapping(address => bool) public supportedTokens;

    // Events
    event SwapExecuted(
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        bytes32 indexed poolKeyHash
    );
    event PoolRegistered(
        bytes32 indexed poolKeyHash,
        address currency0,
        address currency1,
        uint24 fee
    );
    event PoolManagerUpdated(address indexed newPoolManager);
    event RouterUpdated(address indexed newRouter);
    event TokenSupportUpdated(address indexed token, bool supported);

    // Errors
    error InvalidPoolManager();
    error InvalidRouter();
    error InvalidPool();
    error SwapFailed();
    error InsufficientOutput();
    error UnsupportedPair();
    error QuoteUnsupported();
    error InvalidNativeAmount();

    /// @param _poolManager Uniswap V4 PoolManager (reported by getDexInfo)
    /// @param _router Uniswap Universal Router 2.1.x
    constructor(address _poolManager, address _router) Ownable(msg.sender) {
        if (_poolManager == address(0)) revert InvalidPoolManager();
        if (_router == address(0)) revert InvalidRouter();
        poolManager = IPoolManager(_poolManager);
        router = IUniversalRouter(_router);
    }

    /// @inheritdoc IDexAdapter
    /// @dev extraData is abi.encode(PoolKey, zeroForOne) for a registered pool. tokenIn and tokenOut must be
    ///      the pool's input and output currencies for that direction (address(0) for native ETH).
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes calldata extraData
    ) external payable override returns (uint256 amountOut) {
        if (address(router) == address(0)) revert InvalidRouter();

        (PoolKey memory key, bool zeroForOne) = abi.decode(extraData, (PoolKey, bool));

        bytes32 poolKeyHash = getPoolKeyHash(key);
        if (!_isRegistered(poolKeyHash)) revert InvalidPool();

        (Currency currencyIn, Currency currencyOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        if (Currency.unwrap(currencyIn) != tokenIn || Currency.unwrap(currencyOut) != tokenOut) {
            revert UnsupportedPair();
        }

        uint256 nativeValue = _pullInput(tokenIn, amountIn);
        uint256 balanceBefore = _balanceOf(tokenOut);

        router.execute{value: nativeValue}(
            abi.encodePacked(V4_SWAP),
            _encodeV4Swap(key, zeroForOne, currencyIn, currencyOut, amountIn, minAmountOut),
            // VoidDexRouter enforces the caller's deadline before calling this adapter
            block.timestamp
        );

        amountOut = _balanceOf(tokenOut) - balanceBefore;
        if (amountOut < minAmountOut) revert InsufficientOutput();

        // TAKE_ALL pays this adapter; forward the output to the caller
        if (tokenOut == address(0)) {
            (bool sent,) = msg.sender.call{value: amountOut}("");
            if (!sent) revert SwapFailed();
        } else {
            IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
        }

        emit SwapExecuted(tokenIn, tokenOut, amountIn, amountOut, poolKeyHash);
        return amountOut;
    }

    /// @inheritdoc IDexAdapter
    /// @dev Not supported on-chain. Uniswap's V4Quoter (v4-periphery 545a5d2, src/lens/V4Quoter.sol) states its
    ///      quote functions "are also not gas efficient and should not be called on-chain". Quote off-chain via
    ///      eth_call to the V4Quoter and pass abi.encode(PoolKey, zeroForOne) as extraData to swap.
    ///      Reverting keeps VoidDexRouter's best-route search from picking this adapter on a made-up amount.
    function getQuote(address, address, uint256) external pure override returns (uint256, bytes memory) {
        revert QuoteUnsupported();
    }


    /// @inheritdoc IDexAdapter
    function getDexInfo()
        external
        view
        override
        returns (string memory name, address managerAddr)
    {
        return ("Uniswap V4", address(poolManager));
    }

    /// @inheritdoc IDexAdapter
    function isPairSupported(
        address tokenIn,
        address tokenOut
    ) external view override returns (bool supported) {
        (PoolKey memory key, ) = findPoolKey(tokenIn, tokenOut);
        bytes32 poolKeyHash = getPoolKeyHash(key);
        return _isRegistered(poolKeyHash);
    }

    // ============ Admin Functions ============

    /// @notice Register a Uniswap V4 pool
    function registerPool(
        address currency0,
        address currency1,
        uint24 fee,
        int24 tickSpacing,
        address hooks
    ) external onlyOwner {
        _registerPool(currency0, currency1, fee, tickSpacing, hooks);
    }

    /// @notice Batch register pools
    function batchRegisterPools(
        address[] calldata currency0s,
        address[] calldata currency1s,
        uint24[] calldata fees,
        int24[] calldata tickSpacings,
        address[] calldata hooksAddrs
    ) external onlyOwner {
        require(currency0s.length == currency1s.length, "Length mismatch");
        require(currency0s.length == fees.length, "Length mismatch");
        require(currency0s.length == tickSpacings.length, "Length mismatch");
        require(currency0s.length == hooksAddrs.length, "Length mismatch");

        for (uint256 i = 0; i < currency0s.length; i++) {
            _registerPool(
                currency0s[i],
                currency1s[i],
                fees[i],
                tickSpacings[i],
                hooksAddrs[i]
            );
        }
    }

    /// @notice Update pool manager address
    function setPoolManager(address _poolManager) external onlyOwner {
        if (_poolManager == address(0)) revert InvalidPoolManager();
        poolManager = IPoolManager(_poolManager);
        emit PoolManagerUpdated(_poolManager);
    }

    /// @notice Update router address
    function setRouter(address _router) external onlyOwner {
        if (_router == address(0)) revert InvalidRouter();
        router = IUniversalRouter(_router);
        emit RouterUpdated(_router);
    }

    /// @notice Set token support
    function setTokenSupport(address token, bool supported) external onlyOwner {
        supportedTokens[token] = supported;
        emit TokenSupportUpdated(token, supported);
    }

    /// @notice Emergency withdraw (supports both ETH and ERC20)
    function emergencyWithdraw(
        address token,
        address to,
        uint256 amount
    ) external onlyOwner {
        if (token == address(0)) {
            (bool sent,) = to.call{value: amount}("");
            require(sent, "ETH transfer failed");
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    // ============ Internal Functions ============

    /// @notice Store a pool key, shared by registerPool and batchRegisterPools
    /// @dev Internal so batch registration keeps the owner as msg.sender
    function _registerPool(
        address currency0,
        address currency1,
        uint24 fee,
        int24 tickSpacing,
        address hooks
    ) internal {
        // Ensure currency0 < currency1
        if (currency0 >= currency1) {
            (currency0, currency1) = (currency1, currency0);
        }

        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: hooks
        });

        bytes32 poolKeyHash = getPoolKeyHash(key);
        poolKeys[poolKeyHash] = key;

        emit PoolRegistered(poolKeyHash, currency0, currency1, fee);
    }

    /// @notice Get pool key hash for storage lookup
    function getPoolKeyHash(PoolKey memory key) internal pure returns (bytes32) {
        return
            keccak256(
                abi.encodePacked(
                    Currency.unwrap(key.currency0),
                    Currency.unwrap(key.currency1),
                    key.fee,
                    key.tickSpacing,
                    key.hooks
                )
            );
    }

    /// @notice Find pool key for a token pair (tries multiple fees)
    function findPoolKey(
        address tokenIn,
        address tokenOut
    ) internal view returns (PoolKey memory key, bool zeroForOne) {
        // Determine swap direction
        address currency0 = tokenIn < tokenOut ? tokenIn : tokenOut;
        address currency1 = tokenIn < tokenOut ? tokenOut : tokenIn;
        zeroForOne = tokenIn == currency0;

        // Try common fee tiers (3000 = 0.3%, 500 = 0.05%, 10000 = 1%)
        uint24[3] memory commonFees = [uint24(3000), uint24(500), uint24(10000)];

        for (uint256 i = 0; i < commonFees.length; i++) {
            PoolKey memory testKey = PoolKey({
                currency0: Currency.wrap(currency0),
                currency1: Currency.wrap(currency1),
                fee: commonFees[i],
                tickSpacing: getTickSpacingForFee(commonFees[i]),
                hooks: address(0)
            });

            bytes32 poolKeyHash = getPoolKeyHash(testKey);
            if (_isRegistered(poolKeyHash)) {
                return (poolKeys[poolKeyHash], zeroForOne);
            }
        }

        // Return empty key if no pool found
        return (key, zeroForOne);
    }

    /// @notice Get tick spacing for fee tier
    function getTickSpacingForFee(uint24 fee) internal pure returns (int24) {
        if (fee == 500) return 10;
        if (fee == 3000) return 60;
        if (fee == 10000) return 200;
        return 60; // Default
    }

    /// @notice Whether a pool key hash is registered
    /// @dev Checks currency1: native ETH pools legitimately have currency0 == address(0),
    ///      while currency1 is always the larger, non-zero address of a registered pool
    function _isRegistered(bytes32 poolKeyHash) internal view returns (bool) {
        return Currency.unwrap(poolKeys[poolKeyHash].currency1) != address(0);
    }

    /// @notice Collect the swap input and approve the Universal Router to spend it
    /// @return nativeValue ETH to forward with execute (non-zero only for native input)
    function _pullInput(address tokenIn, uint256 amountIn) internal returns (uint256 nativeValue) {
        if (tokenIn == address(0)) {
            if (msg.value != amountIn) revert InvalidNativeAmount();
            return amountIn;
        }
        if (msg.value != 0) revert InvalidNativeAmount();

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        // The Universal Router pulls ERC20 input through Permit2: approve Permit2 on the token, then the
        // router on Permit2, both for exactly amountIn and expiring this block, so no allowance lingers
        IERC20(tokenIn).forceApprove(PERMIT2, amountIn);
        IPermit2(PERMIT2).approve(
            tokenIn, address(router), SafeCast.toUint160(amountIn), SafeCast.toUint48(block.timestamp)
        );
        return 0;
    }

    /// @notice Build the V4_SWAP input: SWAP_EXACT_IN_SINGLE, SETTLE_ALL (pay input), TAKE_ALL (receive output)
    /// @dev Layout follows v4-periphery 545a5d2: inputs[0] = abi.encode(bytes actions, bytes[] params),
    ///      SETTLE_ALL and TAKE_ALL params are abi.encode(Currency, uint256)
    function _encodeV4Swap(
        PoolKey memory key,
        bool zeroForOne,
        Currency currencyIn,
        Currency currencyOut,
        uint256 amountIn,
        uint256 minAmountOut
    ) internal pure returns (bytes[] memory inputs) {
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            IV4Router.ExactInputSingleParams({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: SafeCast.toUint128(amountIn),
                amountOutMinimum: SafeCast.toUint128(minAmountOut),
                minHopPriceX36: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(currencyIn, amountIn); // SETTLE_ALL: max amount to pay
        params[2] = abi.encode(currencyOut, minAmountOut); // TAKE_ALL: min amount to receive

        inputs = new bytes[](1);
        inputs[0] = abi.encode(abi.encodePacked(SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL), params);
    }

    /// @notice Balance of this adapter in `token` (address(0) for native ETH)
    function _balanceOf(address token) internal view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    /// @notice Receive native ETH paid out by the Universal Router (TAKE_ALL on a native pool)
    receive() external payable {}
}
