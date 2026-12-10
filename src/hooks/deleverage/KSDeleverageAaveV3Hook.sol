// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {BaseDeleverageHook} from './BaseDeleverageHook.sol';

import {IKSDeleverageHook} from '../../interfaces/hooks/IKSDeleverageHook.sol';
import {IKSSmartIntentHook} from '../../interfaces/hooks/IKSSmartIntentHook.sol';
import {
  IKSDeleverageAaveV3Hook
} from '../../interfaces/hooks/deleverage/IKSDeleverageAaveV3Hook.sol';
import {ActionData} from '../../types/ActionData.sol';
import {IntentData} from '../../types/IntentData.sol';

import {AaveV3Actions} from 'ks-zap-aggregation-public-sc/src/libraries/lending/AaveV3Actions.sol';
import {IAaveOracle} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IAaveOracle.sol';
import {IPool} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IPool.sol';
import {
  IPoolAddressesProvider
} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IPoolAddressesProvider.sol';
import {
  IERC20Metadata
} from 'openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol';
import {Math} from 'openzeppelin-contracts/contracts/utils/math/Math.sol';

/// @title KSDeleverageAaveV3Hook
/// @notice Deleverage hook for Aave V3 positions
contract KSDeleverageAaveV3Hook is BaseDeleverageHook, IKSDeleverageAaveV3Hook {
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
    AaveV3DeleverageIntentData calldata
      aaveV3IntentData = _decodeIntentData(intentData.coreData.hookIntentData);
    DeleverageActionData calldata deleverageActionData =
      _decodeActionData(actionData.hookActionData);
    DeleverageParams calldata params = aaveV3IntentData.params;
    AaveV3Position calldata aaveV3Position = aaveV3IntentData.position;

    _validateParams(params, deleverageActionData);
    _validatePosition(aaveV3Position);

    address mainAddress = intentData.coreData.mainAddress;
    uint256 hfBefore = AaveV3Actions.getNormalizedHF(aaveV3Position.pool, mainAddress);
    _checkTriggered(hfBefore, params.triggerHF);

    bytes memory callbackData = abi.encode(
      AaveV3DeleverageCallback({
        common: _buildCallback(
          intentHash,
          mainAddress,
          aaveV3Position.collateralToken,
          aaveV3Position.debtToken,
          hfBefore,
          params,
          deleverageActionData
        ),
        position: aaveV3Position
      })
    );
    _flashLoan(callbackData, deleverageActionData);

    fees = new uint256[](0);
    beforeExecutionData = abi.encode(aaveV3Position.collateralToken, params.recipient);
  }

  /// @inheritdoc IKSDeleverageHook
  function repayAndWithdrawCollateral(
    bytes calldata callbackData,
    uint256 flashLoanOwed,
    uint256 swapAmountIn
  ) external override {
    _checkCallbackData(callbackData);

    AaveV3DeleverageCallback calldata aaveV3Callback = _decodeHookCallback(callbackData);
    DeleverageCallback calldata callback = aaveV3Callback.common;
    AaveV3Position calldata aaveV3Position = aaveV3Callback.position;

    (DeleverageResult memory result, uint256 collateralOwed) =
      _initResult(callback, flashLoanOwed, swapAmountIn);

    _checkSwapOutput(
      _quote(aaveV3Position, collateralOwed), result.swapAmountOut, callback.maxSlippage
    );

    (result.fee, result.collateralWithdrawn) =
      _computeWithdrawAmount(collateralOwed, callback.feeRate, callback.maxCollateralWithdraw);

    AaveV3Actions.repayAndWithdrawCollateral(
      aaveV3Position.pool,
      aaveV3Position.debtToken,
      result.swapAmountOut,
      aaveV3Position.collateralToken,
      result.collateralWithdrawn,
      callback.mainAddress
    );

    result.hfAfter = AaveV3Actions.getNormalizedHF(aaveV3Position.pool, callback.mainAddress);
    _checkHealthFactorAfter(result.hfAfter, callback.minHF, callback.maxHF);

    result.debtRepaid = _settle(callback, collateralOwed, result.swapAmountOut);

    emit DeleverageAaveV3(
      callback.intentHash,
      callback.mainAddress,
      aaveV3Position.pool,
      aaveV3Position.collateralToken,
      aaveV3Position.debtToken,
      result
    );
  }

  /// @dev Reverts if the position is not valid
  function _validatePosition(AaveV3Position calldata aaveV3Position) private pure {
    if (
      aaveV3Position.pool == address(0) || aaveV3Position.collateralToken == address(0)
        || aaveV3Position.debtToken == address(0)
        || aaveV3Position.collateralToken == aaveV3Position.debtToken
    ) revert InvalidPosition();
  }

  /// @dev Returns the amount of debt token that equals `collateralAmount` at the oracle price
  function _quote(AaveV3Position calldata aaveV3Position, uint256 collateralAmount)
    private
    view
    returns (uint256)
  {
    IAaveOracle oracle = IAaveOracle(
      IPoolAddressesProvider(IPool(aaveV3Position.pool).ADDRESSES_PROVIDER()).getPriceOracle()
    );

    uint256 collateralPrice = oracle.getAssetPrice(aaveV3Position.collateralToken);
    uint256 debtPrice = oracle.getAssetPrice(aaveV3Position.debtToken);

    uint256 collateralDecimals = IERC20Metadata(aaveV3Position.collateralToken).decimals();
    uint256 debtDecimals = IERC20Metadata(aaveV3Position.debtToken).decimals();

    return Math.mulDiv(
      collateralAmount, collateralPrice * 10 ** debtDecimals, debtPrice * 10 ** collateralDecimals
    );
  }

  /// @dev Equivalent to `abi.decode(data, (AaveV3DeleverageIntentData))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeIntentData(bytes calldata data)
    private
    pure
    returns (AaveV3DeleverageIntentData calldata aaveV3IntentData)
  {
    assembly ('memory-safe') {
      aaveV3IntentData := data.offset
    }
  }

  /// @dev Equivalent to `abi.decode(data, (AaveV3DeleverageCallback))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeHookCallback(bytes calldata data)
    private
    pure
    returns (AaveV3DeleverageCallback calldata aaveV3Callback)
  {
    assembly ('memory-safe') {
      aaveV3Callback := data.offset
    }
  }
}
