// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {IKSDeleverageHook} from '../IKSDeleverageHook.sol';

/// @title IKSDeleverageAaveV4Hook
/// @notice Interface of {KSDeleverageAaveV4Hook}
interface IKSDeleverageAaveV4Hook is IKSDeleverageHook {
  /// @notice The Aave V4 position
  struct AaveV4Position {
    address spoke;
    address giverPositionManager;
    address takerPositionManager;
    uint256 colReserveId;
    uint256 debtReserveId;
  }

  /// @notice Intent data of the user, encoded in `hookIntentData`
  struct AaveV4DeleverageIntentData {
    DeleverageParams params;
    AaveV4Position position;
  }

  /// @notice Data that the hook builds and binds with a transient hash during the flash loan
  /// @dev The tokens and decimals are read from the reserves of the spoke in `beforeExecution`
  struct AaveV4DeleverageCallback {
    DeleverageCallback common;
    AaveV4Position position;
    uint256 collateralDecimals;
    uint256 debtDecimals;
  }

  event DeleverageAaveV4(
    bytes32 indexed intentHash,
    address indexed mainAddress,
    address indexed spoke,
    uint256 colReserveId,
    uint256 debtReserveId,
    address collateralToken,
    address debtToken,
    DeleverageResult result
  );
}
