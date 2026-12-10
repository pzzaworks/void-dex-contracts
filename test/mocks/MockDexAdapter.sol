// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IDexAdapter } from "../../src/interfaces/IDexAdapter.sol";

/// @title MockDexAdapter
/// @notice Deterministic IDexAdapter used to exercise VoidDexRouter in isolation
/// @dev Pays out `amountIn * rate / 1e18` of tokenOut from its own balance
contract MockDexAdapter is IDexAdapter {
    using SafeERC20 for IERC20;

    string public name;
    uint256 public rate;

    // Behaviour switches
    bool public enforceMinOut = true;
    bool public revertOnQuote;
    bool public revertOnPairCheck;
    bool public pairSupported = true;
    bytes public reenterCalldata;

    // Last swap observed
    uint256 public swapCount;
    address public lastTokenIn;
    address public lastTokenOut;
    uint256 public lastAmountIn;
    uint256 public lastMinAmountOut;
    bytes public lastExtraData;

    error QuoteFailed();
    error PairCheckFailed();
    error MockInsufficientOutput();

    constructor(string memory _name, uint256 _rate) {
        name = _name;
        rate = _rate;
    }

    function setRate(uint256 _rate) external {
        rate = _rate;
    }

    function setEnforceMinOut(bool enforce) external {
        enforceMinOut = enforce;
    }

    function setRevertOnQuote(bool shouldRevert) external {
        revertOnQuote = shouldRevert;
    }

    function setRevertOnPairCheck(bool shouldRevert) external {
        revertOnPairCheck = shouldRevert;
    }

    function setPairSupported(bool supported) external {
        pairSupported = supported;
    }

    /// @notice Calldata to send back to the caller during swap (reentrancy test)
    function setReenterCalldata(bytes calldata data) external {
        reenterCalldata = data;
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, bytes calldata extraData)
        external
        payable
        override
        returns (uint256 amountOut)
    {
        if (reenterCalldata.length > 0) {
            (bool ok, bytes memory ret) = msg.sender.call(reenterCalldata);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }

        swapCount++;
        lastTokenIn = tokenIn;
        lastTokenOut = tokenOut;
        lastAmountIn = amountIn;
        lastMinAmountOut = minAmountOut;
        lastExtraData = extraData;

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);

        amountOut = (amountIn * rate) / 1e18;
        if (enforceMinOut && amountOut < minAmountOut) revert MockInsufficientOutput();

        IERC20(tokenOut).safeTransfer(msg.sender, amountOut);
    }

    function getQuote(address, address, uint256 amountIn)
        external
        view
        override
        returns (uint256 amountOut, bytes memory extraData)
    {
        if (revertOnQuote) revert QuoteFailed();
        amountOut = (amountIn * rate) / 1e18;
        extraData = abi.encode(name);
    }

    function getDexInfo() external view override returns (string memory, address) {
        return (name, address(this));
    }

    function isPairSupported(address, address) external view override returns (bool) {
        if (revertOnPairCheck) revert PairCheckFailed();
        return pairSupported;
    }
}
