// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title KSNoOpAction
/// @notice Router action for intents whose work happens in the hook, so the action does nothing
contract KSNoOpAction {
  /// @notice Does nothing
  function noop(bytes calldata) external {}
}
