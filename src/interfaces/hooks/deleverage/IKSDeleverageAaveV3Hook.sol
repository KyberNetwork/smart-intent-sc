// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {IKSDeleverageHook} from '../IKSDeleverageHook.sol';

/// @title IKSDeleverageAaveV3Hook
/// @notice Interface of {KSDeleverageAaveV3Hook}
interface IKSDeleverageAaveV3Hook is IKSDeleverageHook {
  /// @notice The Aave V3 position
  struct AaveV3Position {
    address pool;
    address collateralToken;
    address debtToken;
  }

  /// @notice Intent data of the user, encoded in `hookIntentData`
  struct AaveV3DeleverageIntentData {
    DeleverageParams params;
    AaveV3Position position;
  }

  /// @notice Data that the hook builds and binds with a transient hash during the flash loan
  struct AaveV3DeleverageCallback {
    DeleverageCallback common;
    AaveV3Position position;
  }

  event DeleverageAaveV3(
    bytes32 indexed intentHash,
    address indexed mainAddress,
    address indexed pool,
    address collateralToken,
    address debtToken,
    DeleverageResult result
  );
}
