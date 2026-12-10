// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import 'openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol';

/// @notice Swap target with the interface of {MockDex} that attacks during the swap, then swaps
/// like {MockDex}
contract MockMaliciousSwapTarget {
  using SafeERC20 for IERC20;

  address public attackTarget;
  bytes public attackData;
  bool public swallow;
  bool public attacked;
  bool public attackOk;
  uint256 public amountOut;

  function setAttack(address target, bytes calldata data, bool swallowRevert) external {
    attackTarget = target;
    attackData = data;
    swallow = swallowRevert;
  }

  function setAmountOut(uint256 val) external {
    amountOut = val;
  }

  function execute(bytes calldata data) external returns (uint256) {
    if (attackTarget != address(0)) {
      (bool ok, bytes memory ret) = attackTarget.call(attackData);
      attacked = true;
      attackOk = ok;
      if (!ok && !swallow) {
        assembly ('memory-safe') {
          revert(add(ret, 32), mload(ret))
        }
      }
    }
    (address tokenIn, address tokenOut, address recipient, uint256 amountIn) =
      abi.decode(data, (address, address, address, uint256));
    recipient = recipient == address(0) ? msg.sender : recipient;
    IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
    IERC20(tokenOut).safeTransfer(recipient, amountOut);
    return amountOut;
  }
}
