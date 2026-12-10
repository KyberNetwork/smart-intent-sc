// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {BaseDeleverageHook} from './BaseDeleverageHook.sol';

import {IKSDeleverageHook} from '../../interfaces/hooks/IKSDeleverageHook.sol';
import {IKSSmartIntentHook} from '../../interfaces/hooks/IKSSmartIntentHook.sol';
import {
  IKSDeleverageMorphoHook
} from '../../interfaces/hooks/deleverage/IKSDeleverageMorphoHook.sol';
import {ActionData} from '../../types/ActionData.sol';
import {IntentData} from '../../types/IntentData.sol';

import {MorphoActions} from 'ks-zap-aggregation-public-sc/src/libraries/lending/MorphoActions.sol';
import {IOracle} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/IOracle.sol';
import {MarketParamsLib} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/MarketParamsLib.sol';
import {Math} from 'openzeppelin-contracts/contracts/utils/math/Math.sol';

/// @title KSDeleverageMorphoHook
/// @notice Deleverage hook for Morpho Blue positions
contract KSDeleverageMorphoHook is BaseDeleverageHook, IKSDeleverageMorphoHook {
  constructor(
    address initialAdmin,
    address[] memory initialGuardians,
    address[] memory initialRouters,
    address flashLoanAdapter
  ) BaseDeleverageHook(initialAdmin, initialGuardians, initialRouters, flashLoanAdapter) {}

  /// @inheritdoc IKSSmartIntentHook
  function beforeExecution(
    bytes32 intentHash,
    IntentData calldata intentData,
    ActionData calldata actionData
  )
    external
    override
    onlyWhitelistedRouter
    whenNotPaused
    checkTokenLengths(actionData)
    returns (uint256[] memory fees, bytes memory beforeExecutionData)
  {
    MorphoDeleverageIntentData calldata
      morphoIntentData = _decodeIntentData(intentData.coreData.hookIntentData);
    DeleverageActionData calldata deleverageActionData =
      _decodeActionData(actionData.hookActionData);
    DeleverageParams calldata params = morphoIntentData.params;
    MorphoPosition calldata morphoPosition = morphoIntentData.position;

    _validateParams(params, deleverageActionData);
    _validatePosition(morphoPosition);

    address mainAddress = intentData.coreData.mainAddress;
    uint256 hfBefore = MorphoActions.getNormalizedHF(
      morphoPosition.morpho, morphoPosition.marketParams, mainAddress
    );
    _checkTriggered(hfBefore, params.triggerHF);

    bytes memory callbackData = abi.encode(
      MorphoDeleverageCallback({
        common: _buildCallback(
          intentHash,
          mainAddress,
          morphoPosition.marketParams.collateralToken,
          morphoPosition.marketParams.loanToken,
          hfBefore,
          params,
          deleverageActionData
        ),
        position: morphoPosition
      })
    );
    _flashLoan(callbackData, deleverageActionData);

    fees = new uint256[](0);
    beforeExecutionData = abi.encode(morphoPosition.marketParams.collateralToken, params.recipient);
  }

  /// @inheritdoc IKSDeleverageHook
  function repayAndWithdrawCollateral(
    bytes calldata callbackData,
    uint256 flashLoanOwed,
    uint256 swapAmountIn
  ) external override {
    _checkCallbackData(callbackData);

    MorphoDeleverageCallback calldata morphoCallback = _decodeHookCallback(callbackData);
    DeleverageCallback calldata callback = morphoCallback.common;
    MorphoPosition calldata morphoPosition = morphoCallback.position;

    (DeleverageResult memory result, uint256 collateralOwed) =
      _initResult(callback, flashLoanOwed, swapAmountIn);

    _checkSwapOutput(
      _quote(morphoPosition, collateralOwed), result.swapAmountOut, callback.maxSlippage
    );

    (result.fee, result.collateralWithdrawn) =
      _computeWithdrawAmount(collateralOwed, callback.feeRate, callback.maxCollateralWithdraw);

    MorphoActions.repayAndWithdrawCollateral(
      morphoPosition.morpho,
      morphoPosition.marketParams,
      result.swapAmountOut,
      result.collateralWithdrawn,
      callback.mainAddress
    );

    result.hfAfter = MorphoActions.getNormalizedHF(
      morphoPosition.morpho, morphoPosition.marketParams, callback.mainAddress
    );
    _checkHealthFactorAfter(result.hfAfter, callback.minHF, callback.maxHF);

    result.debtRepaid = _settle(callback, collateralOwed, result.swapAmountOut);

    emit DeleverageMorpho(
      callback.intentHash,
      callback.mainAddress,
      MarketParamsLib.id(morphoPosition.marketParams),
      morphoPosition.morpho,
      callback.collateralToken,
      callback.debtToken,
      result
    );
  }

  /// @dev Reverts if the position is not valid
  function _validatePosition(MorphoPosition calldata morphoPosition) private pure {
    if (
      morphoPosition.morpho == address(0)
        || morphoPosition.marketParams.collateralToken == address(0)
        || morphoPosition.marketParams.loanToken == address(0)
        || morphoPosition.marketParams.collateralToken == morphoPosition.marketParams.loanToken
    ) revert InvalidPosition();
  }

  /// @dev Returns the amount of debt token that equals `collateralAmount` at the oracle price
  function _quote(MorphoPosition calldata morphoPosition, uint256 collateralAmount)
    private
    view
    returns (uint256)
  {
    return Math.mulDiv(collateralAmount, IOracle(morphoPosition.marketParams.oracle).price(), 1e36);
  }

  /// @dev Equivalent to `abi.decode(data, (MorphoDeleverageIntentData))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeIntentData(bytes calldata data)
    private
    pure
    returns (MorphoDeleverageIntentData calldata morphoIntentData)
  {
    assembly ('memory-safe') {
      morphoIntentData := data.offset
    }
  }

  /// @dev Equivalent to `abi.decode(data, (MorphoDeleverageCallback))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeHookCallback(bytes calldata data)
    private
    pure
    returns (MorphoDeleverageCallback calldata morphoCallback)
  {
    assembly ('memory-safe') {
      morphoCallback := data.offset
    }
  }
}
