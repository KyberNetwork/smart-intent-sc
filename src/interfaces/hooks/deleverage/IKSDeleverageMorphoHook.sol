// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import {IKSDeleverageHook} from '../IKSDeleverageHook.sol';

import {MarketParams} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/IMorpho.sol';

/// @title IKSDeleverageMorphoHook
/// @notice Interface of {KSDeleverageMorphoHook}
interface IKSDeleverageMorphoHook is IKSDeleverageHook {
  /// @notice The Morpho position
  struct MorphoPosition {
    address morpho;
    MarketParams marketParams;
  }

  /// @notice Intent data of the user, encoded in `hookIntentData`
  struct MorphoDeleverageIntentData {
    DeleverageParams params;
    MorphoPosition position;
  }

  /// @notice Data that the hook builds and binds with a transient hash during the flash loan
  struct MorphoDeleverageCallback {
    DeleverageCallback common;
    MorphoPosition position;
  }

  event DeleverageMorpho(
    bytes32 indexed intentHash,
    address indexed mainAddress,
    bytes32 indexed marketId,
    address morpho,
    address collateralToken,
    address loanToken,
    DeleverageResult result
  );
}
