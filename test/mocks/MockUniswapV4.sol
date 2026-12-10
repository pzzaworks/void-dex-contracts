// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IV4Router, Currency } from "../../src/adapters/UniswapV4Adapter.sol";
import { MockVenue } from "./MockVenues.sol";

/// @title MockPermit2
/// @notice Minimal Permit2 AllowanceTransfer (approve + transferFrom), etched at the canonical address in tests
contract MockPermit2 {
    using SafeERC20 for IERC20;

    struct Allowance {
        uint160 amount;
        uint48 expiration;
    }

    // owner => token => spender => allowance
    mapping(address => mapping(address => mapping(address => Allowance))) public allowance;

    error AllowanceExpired(uint256 deadline);
    error InsufficientAllowance(uint256 amount);

    function approve(address token, address spender, uint160 amount, uint48 expiration) external {
        allowance[msg.sender][token][spender] = Allowance(amount, expiration);
    }

    function transferFrom(address from, address to, uint160 amount, address token) external {
        Allowance storage allowed = allowance[from][token][msg.sender];
        if (block.timestamp > allowed.expiration) revert AllowanceExpired(allowed.expiration);
        if (amount > allowed.amount) revert InsufficientAllowance(allowed.amount);
        allowed.amount -= amount;
        IERC20(token).safeTransferFrom(from, to, amount);
    }
}

/// @title MockUniversalRouter
/// @notice Decodes and executes a single V4_SWAP (SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL) the way
///         Universal Router 2.1.2 does, paying `amountIn * rate / 1e18` from its own balance
contract MockUniversalRouter is MockVenue {
    using SafeERC20 for IERC20;

    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    bytes public lastCalldata;
    uint256 public lastValue;
    uint256 public lastDeadline;
    uint256 public executeCount;

    error TransactionDeadlinePassed();
    error UnexpectedCommands();
    error UnexpectedActions();
    error CurrencyMismatch();
    error V4TooMuchRequested(uint256 maxAmountIn, uint256 amountIn);
    error V4TooLittleReceived(uint256 minAmountOut, uint256 amountOut);

    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable {
        if (block.timestamp > deadline) revert TransactionDeadlinePassed();
        if (keccak256(commands) != keccak256(hex"10") || inputs.length != 1) revert UnexpectedCommands();

        executeCount++;
        lastCalldata = msg.data;
        lastValue = msg.value;
        lastDeadline = deadline;

        (bytes memory actions, bytes[] memory params) = abi.decode(inputs[0], (bytes, bytes[]));
        if (keccak256(actions) != keccak256(hex"060c0f") || params.length != 3) revert UnexpectedActions();

        IV4Router.ExactInputSingleParams memory swapParams = abi.decode(params[0], (IV4Router.ExactInputSingleParams));
        (Currency settleCurrency, uint256 maxAmountIn) = abi.decode(params[1], (Currency, uint256));
        (Currency takeCurrency, uint256 minAmountOut) = abi.decode(params[2], (Currency, uint256));

        (Currency currencyIn, Currency currencyOut) = swapParams.zeroForOne
            ? (swapParams.poolKey.currency0, swapParams.poolKey.currency1)
            : (swapParams.poolKey.currency1, swapParams.poolKey.currency0);
        if (
            Currency.unwrap(settleCurrency) != Currency.unwrap(currencyIn)
                || Currency.unwrap(takeCurrency) != Currency.unwrap(currencyOut)
        ) revert CurrencyMismatch();

        uint256 amountIn = swapParams.amountIn;
        if (amountIn > maxAmountIn) revert V4TooMuchRequested(maxAmountIn, amountIn);

        // SETTLE_ALL: native input comes with the call, ERC20 input is pulled through Permit2
        if (Currency.unwrap(currencyIn) == address(0)) {
            require(msg.value == amountIn, "native value mismatch");
        } else {
            MockPermit2(PERMIT2).transferFrom(msg.sender, address(this), uint160(amountIn), Currency.unwrap(currencyIn));
        }

        uint256 amountOut = _quote(amountIn);
        if (enforceMinOut) {
            if (amountOut < swapParams.amountOutMinimum) {
                revert V4TooLittleReceived(swapParams.amountOutMinimum, amountOut);
            }
            if (amountOut < minAmountOut) revert V4TooLittleReceived(minAmountOut, amountOut);
        }

        // TAKE_ALL pays msgSender (the caller of execute)
        if (Currency.unwrap(currencyOut) == address(0)) {
            (bool sent,) = msg.sender.call{ value: amountOut }("");
            require(sent, "native payout failed");
        } else {
            IERC20(Currency.unwrap(currencyOut)).safeTransfer(msg.sender, amountOut);
        }
    }

    receive() external payable { }
}
