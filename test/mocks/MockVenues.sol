// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ISwapRouter, IQuoterV2 } from "../../src/adapters/UniswapV3Adapter.sol";
import { IBalancerVault } from "../../src/adapters/BalancerAdapter.sol";
import { IV4Router, Currency } from "../../src/adapters/UniswapV4Adapter.sol";
import { IAggregationRouterV6 } from "../../src/adapters/OneInchAdapter.sol";

/// @title MockVenue
/// @notice Shared pricing and slippage switches for the mock DEX venues below
/// @dev Venues pay `amountIn * rate / 1e18` of the output token from their own balance,
///      so tests must fund them before swapping.
abstract contract MockVenue {
    uint256 public rate = 1e18;
    bool public enforceMinOut = true;

    function setRate(uint256 _rate) external {
        rate = _rate;
    }

    /// @notice Disable the venue's own slippage check so the adapter's check can be tested
    function setEnforceMinOut(bool enforce) external {
        enforceMinOut = enforce;
    }

    function _quote(uint256 amountIn) internal view returns (uint256) {
        return (amountIn * rate) / 1e18;
    }
}

/// @title MockUniswapV3Router
/// @notice Mimics Uniswap V3 SwapRouter exactInputSingle / exactInput
contract MockUniswapV3Router is MockVenue {
    using SafeERC20 for IERC20;

    uint256 public swapCount;
    uint24 public lastFee;
    address public lastRecipient;
    uint256 public lastAmountIn;
    uint256 public lastAmountOutMinimum;
    bytes public lastPath;

    function exactInputSingle(ISwapRouter.ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        swapCount++;
        lastFee = params.fee;
        lastRecipient = params.recipient;
        lastAmountIn = params.amountIn;
        lastAmountOutMinimum = params.amountOutMinimum;

        amountOut = _settle(params.tokenIn, params.tokenOut, params.amountIn, params.amountOutMinimum, params.recipient);
    }

    function exactInput(ISwapRouter.ExactInputParams calldata params) external payable returns (uint256 amountOut) {
        swapCount++;
        lastRecipient = params.recipient;
        lastAmountIn = params.amountIn;
        lastAmountOutMinimum = params.amountOutMinimum;
        lastPath = params.path;

        // Path layout: tokenIn (20) | fee (3) | token (20) | ... | tokenOut (20)
        address tokenIn = address(bytes20(params.path[:20]));
        address tokenOut = address(bytes20(params.path[params.path.length - 20:]));

        amountOut = _settle(tokenIn, tokenOut, params.amountIn, params.amountOutMinimum, params.recipient);
    }

    function _settle(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address recipient)
        internal
        returns (uint256 amountOut)
    {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        amountOut = _quote(amountIn);
        require(!enforceMinOut || amountOut >= minOut, "Too little received");
        IERC20(tokenOut).safeTransfer(recipient, amountOut);
    }
}

/// @title MockQuoterV2
/// @notice Mimics Uniswap V3 QuoterV2 with a configurable rate per fee tier
contract MockQuoterV2 {
    mapping(uint24 => uint256) public rateForFee;
    mapping(uint24 => bool) public revertForFee;

    function setFeeTier(uint24 fee, uint256 rate, bool shouldRevert) external {
        rateForFee[fee] = rate;
        revertForFee[fee] = shouldRevert;
    }

    function quoteExactInputSingle(IQuoterV2.QuoteExactInputSingleParams calldata params)
        external
        view
        returns (uint256 amountOut, uint160, uint32, uint256)
    {
        require(!revertForFee[params.fee], "No pool");
        amountOut = (params.amountIn * rateForFee[params.fee]) / 1e18;
        return (amountOut, 0, 0, 0);
    }
}

/// @title MockUniswapV2Router
/// @notice Mimics Uniswap V2 Router02 swapExactTokensForTokens / getAmountsOut
contract MockUniswapV2Router is MockVenue {
    using SafeERC20 for IERC20;

    bool public revertOnQuote;
    uint256 public lastDeadline;
    address public lastTo;
    uint256 public lastAmountOutMin;

    function setRevertOnQuote(bool shouldRevert) external {
        revertOnQuote = shouldRevert;
    }

    function swapExactTokensForTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external returns (uint256[] memory amounts) {
        require(deadline >= block.timestamp, "UniswapV2Router: EXPIRED");
        lastDeadline = deadline;
        lastTo = to;
        lastAmountOutMin = amountOutMin;

        IERC20(path[0]).safeTransferFrom(msg.sender, address(this), amountIn);
        uint256 amountOut = _quote(amountIn);
        require(!enforceMinOut || amountOut >= amountOutMin, "UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT");
        IERC20(path[path.length - 1]).safeTransfer(to, amountOut);

        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        amounts[path.length - 1] = amountOut;
    }

    function getAmountsOut(uint256 amountIn, address[] calldata path) external view returns (uint256[] memory amounts) {
        require(!revertOnQuote, "UniswapV2Library: INSUFFICIENT_LIQUIDITY");
        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        amounts[path.length - 1] = _quote(amountIn);
    }
}

/// @title MockBalancerVault
/// @notice Mimics Balancer V2 Vault single swaps (GIVEN_IN only)
contract MockBalancerVault is MockVenue {
    using SafeERC20 for IERC20;

    bytes32 public lastPoolId;
    uint8 public lastKind;
    address public lastSender;
    address public lastRecipient;
    uint256 public lastLimit;
    uint256 public lastDeadline;

    function swap(
        IBalancerVault.SingleSwap calldata singleSwap,
        IBalancerVault.FundManagement calldata funds,
        uint256 limit,
        uint256 deadline
    ) external returns (uint256 amountOut) {
        require(block.timestamp <= deadline, "BAL#508"); // SWAP_DEADLINE
        lastPoolId = singleSwap.poolId;
        lastKind = singleSwap.kind;
        lastSender = funds.sender;
        lastRecipient = funds.recipient;
        lastLimit = limit;
        lastDeadline = deadline;

        IERC20(singleSwap.assetIn).safeTransferFrom(funds.sender, address(this), singleSwap.amount);
        amountOut = _quote(singleSwap.amount);
        require(!enforceMinOut || amountOut >= limit, "BAL#507"); // SWAP_LIMIT
        IERC20(singleSwap.assetOut).safeTransfer(funds.recipient, amountOut);
    }

    bool public revertOnQuery;

    function setRevertOnQuery(bool shouldRevert) external {
        revertOnQuery = shouldRevert;
    }

    /// @notice Mimics Vault.queryBatchSwap for a single GIVEN_IN step: [+amountIn, -amountOut]
    function queryBatchSwap(
        uint8 kind,
        IBalancerVault.BatchSwapStep[] calldata swaps,
        address[] calldata assets,
        IBalancerVault.FundManagement calldata
    ) external view returns (int256[] memory deltas) {
        require(!revertOnQuery, "BAL#500");
        require(kind == 0 && swaps.length == 1 && assets.length == 2, "unsupported query");
        deltas = new int256[](2);
        deltas[swaps[0].assetInIndex] = int256(swaps[0].amount);
        deltas[swaps[0].assetOutIndex] = -int256(_quote(swaps[0].amount));
    }
}

/// @title MockCurvePool
/// @notice Mimics a Curve plain pool exchange / get_dy
contract MockCurvePool is MockVenue {
    using SafeERC20 for IERC20;

    address[] public coins;
    bool public revertOnQuote;
    int128 public lastI;
    int128 public lastJ;
    uint256 public lastMinDy;

    constructor(address[] memory _coins) {
        coins = _coins;
    }

    function setRevertOnQuote(bool shouldRevert) external {
        revertOnQuote = shouldRevert;
    }

    function exchange(int128 i, int128 j, uint256 dx, uint256 min_dy) external returns (uint256 dy) {
        lastI = i;
        lastJ = j;
        lastMinDy = min_dy;

        IERC20(coins[uint128(i)]).safeTransferFrom(msg.sender, address(this), dx);
        dy = _quote(dx);
        require(!enforceMinOut || dy >= min_dy, "Exchange resulted in fewer coins than expected");
        IERC20(coins[uint128(j)]).safeTransfer(msg.sender, dy);
    }

    function get_dy(int128, int128, uint256 dx) external view returns (uint256) {
        require(!revertOnQuote, "get_dy failed");
        return _quote(dx);
    }
}

/// @title MockV4Router
/// @notice Mimics a Uniswap V4 router exact-input single swap that pays the caller
contract MockV4Router is MockVenue {
    using SafeERC20 for IERC20;

    bool public lastZeroForOne;
    uint24 public lastFee;
    uint256 public lastAmountOutMinimum;

    function swapExactInputSingle(IV4Router.ExactInputSingleParams calldata params)
        external
        payable
        returns (uint256 amountOut)
    {
        lastZeroForOne = params.zeroForOne;
        lastFee = params.poolKey.fee;
        lastAmountOutMinimum = params.amountOutMinimum;

        address currency0 = Currency.unwrap(params.poolKey.currency0);
        address currency1 = Currency.unwrap(params.poolKey.currency1);
        (address tokenIn, address tokenOut) = params.zeroForOne ? (currency0, currency1) : (currency1, currency0);

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        amountOut = _quote(params.amountIn);
        require(!enforceMinOut || amountOut >= params.amountOutMinimum, "V4TooLittleReceived");
        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
    }
}

/// @title MockOneInchRouter
/// @notice Mimics 1inch AggregationRouterV6.swap using the swap description only
contract MockOneInchRouter is MockVenue {
    using SafeERC20 for IERC20;

    address public lastExecutor;
    uint256 public lastValue;
    bytes public lastData;

    function swap(address executor, IAggregationRouterV6.SwapDescription calldata desc, bytes calldata data)
        external
        payable
        returns (uint256 returnAmount, uint256 spentAmount)
    {
        lastExecutor = executor;
        lastValue = msg.value;
        lastData = data;

        if (desc.srcToken == address(0)) {
            require(msg.value == desc.amount, "Invalid msg.value");
        } else {
            IERC20(desc.srcToken).safeTransferFrom(msg.sender, address(this), desc.amount);
        }

        returnAmount = _quote(desc.amount);
        require(!enforceMinOut || returnAmount >= desc.minReturnAmount, "Return amount is not enough");
        IERC20(desc.dstToken).safeTransfer(desc.dstReceiver, returnAmount);
        spentAmount = desc.amount;
    }
}
