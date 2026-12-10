// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';

/// @notice A lender that ignores the data of the adapter and calls back with a forged payload
contract MockFakeMorphoLender {
  bytes public forgedPayload;

  function setForgedPayload(bytes calldata payload) external {
    forgedPayload = payload;
  }

  function flashLoan(address token, uint256 amount, bytes calldata) external {
    IERC20(token).transfer(msg.sender, amount);
    (bool ok, bytes memory ret) = msg.sender
      .call(
        abi.encodeWithSignature(
          'onMorphoFlashLoan(uint256,bytes)', amount, abi.encode(token, forgedPayload)
        )
      );
    if (!ok) {
      assembly ('memory-safe') {
        revert(add(ret, 32), mload(ret))
      }
    }
  }
}
