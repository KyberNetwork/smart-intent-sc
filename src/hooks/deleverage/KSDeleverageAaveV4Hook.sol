// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {BaseDeleverageHook} from './BaseDeleverageHook.sol';

import {IKSDeleverageHook} from '../../interfaces/hooks/IKSDeleverageHook.sol';
import {IKSSmartIntentHook} from '../../interfaces/hooks/IKSSmartIntentHook.sol';
import {
  IKSDeleverageAaveV4Hook
} from '../../interfaces/hooks/deleverage/IKSDeleverageAaveV4Hook.sol';
import {ActionData} from '../../types/ActionData.sol';
import {IntentData} from '../../types/IntentData.sol';

import {AaveV4Actions} from 'ks-zap-aggregation-public-sc/src/libraries/lending/AaveV4Actions.sol';
import {IPriceOracle} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/IPriceOracle.sol';
import {ISpoke} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/ISpoke.sol';
import {Math} from 'openzeppelin-contracts/contracts/utils/math/Math.sol';

/// @title KSDeleverageAaveV4Hook
/// @notice Deleverage hook for Aave V4 positions
contract KSDeleverageAaveV4Hook is BaseDeleverageHook, IKSDeleverageAaveV4Hook {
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
    AaveV4DeleverageIntentData calldata
      aaveV4IntentData = _decodeIntentData(intentData.coreData.hookIntentData);
    DeleverageActionData calldata deleverageActionData =
      _decodeActionData(actionData.hookActionData);
    DeleverageParams calldata params = aaveV4IntentData.params;
    AaveV4Position calldata aaveV4Position = aaveV4IntentData.position;

    _validateParams(params, deleverageActionData);
    (address collateralToken, address debtToken, uint256 collateralDecimals, uint256 debtDecimals) =
      _validatePosition(aaveV4Position);

    address mainAddress = intentData.coreData.mainAddress;
    uint256 hfBefore = AaveV4Actions.getNormalizedHF(aaveV4Position.spoke, mainAddress);
    _checkTriggered(hfBefore, params.triggerHF);

    bytes memory callbackData = abi.encode(
      AaveV4DeleverageCallback({
        common: _buildCallback(
          intentHash,
          mainAddress,
          collateralToken,
          debtToken,
          hfBefore,
          params,
          deleverageActionData
        ),
        position: aaveV4Position,
        collateralDecimals: collateralDecimals,
        debtDecimals: debtDecimals
      })
    );
    _flashLoan(callbackData, deleverageActionData);

    fees = new uint256[](0);
    beforeExecutionData = abi.encode(collateralToken, params.recipient);
  }

  /// @inheritdoc IKSDeleverageHook
  function repayAndWithdrawCollateral(
    bytes calldata callbackData,
    uint256 flashLoanOwed,
    uint256 swapAmountIn
  ) external override {
    _checkCallbackData(callbackData);

    AaveV4DeleverageCallback calldata aaveV4Callback = _decodeHookCallback(callbackData);
    DeleverageCallback calldata callback = aaveV4Callback.common;
    AaveV4Position calldata aaveV4Position = aaveV4Callback.position;

    (DeleverageResult memory result, uint256 collateralOwed) =
      _initResult(callback, flashLoanOwed, swapAmountIn);

    _checkSwapOutput(
      _quote(
        aaveV4Position,
        aaveV4Callback.collateralDecimals,
        aaveV4Callback.debtDecimals,
        collateralOwed
      ),
      result.swapAmountOut,
      callback.maxSlippage
    );

    (result.fee, result.collateralWithdrawn) =
      _computeWithdrawAmount(collateralOwed, callback.feeRate, callback.maxCollateralWithdraw);

    AaveV4Actions.repayAndWithdrawCollateral(
      aaveV4Position.spoke,
      aaveV4Position.giverPositionManager,
      aaveV4Position.takerPositionManager,
      aaveV4Position.colReserveId,
      aaveV4Position.debtReserveId,
      callback.debtToken,
      result.swapAmountOut,
      result.collateralWithdrawn,
      callback.mainAddress
    );

    result.hfAfter = AaveV4Actions.getNormalizedHF(aaveV4Position.spoke, callback.mainAddress);
    _checkHealthFactorAfter(result.hfAfter, callback.minHF, callback.maxHF);

    result.debtRepaid = _settle(callback, collateralOwed, result.swapAmountOut);

    // forge-lint: disable-next-item(reentrancy-events)
    emit DeleverageAaveV4(
      callback.intentHash,
      callback.mainAddress,
      aaveV4Position.spoke,
      aaveV4Position.colReserveId,
      aaveV4Position.debtReserveId,
      callback.collateralToken,
      callback.debtToken,
      result
    );
  }

  /// @dev Reverts if the position is not valid, and returns the underlying tokens and decimals of
  /// its reserves
  function _validatePosition(AaveV4Position calldata aaveV4Position)
    private
    view
    returns (
      address collateralToken,
      address debtToken,
      uint256 collateralDecimals,
      uint256 debtDecimals
    )
  {
    if (
      aaveV4Position.spoke == address(0) || aaveV4Position.giverPositionManager == address(0)
        || aaveV4Position.takerPositionManager == address(0)
    ) revert InvalidPosition();

    ISpoke.Reserve memory collateralReserve =
      ISpoke(aaveV4Position.spoke).getReserve(aaveV4Position.colReserveId);
    ISpoke.Reserve memory debtReserve =
      ISpoke(aaveV4Position.spoke).getReserve(aaveV4Position.debtReserveId);

    collateralToken = collateralReserve.underlying;
    debtToken = debtReserve.underlying;
    collateralDecimals = collateralReserve.decimals;
    debtDecimals = debtReserve.decimals;

    if (collateralToken == address(0) || debtToken == address(0) || collateralToken == debtToken) {
      revert InvalidPosition();
    }
  }

  /// @dev Returns the amount of debt token that equals `collateralAmount` at the oracle price
  function _quote(
    AaveV4Position calldata aaveV4Position,
    uint256 collateralDecimals,
    uint256 debtDecimals,
    uint256 collateralAmount
  ) private view returns (uint256) {
    IPriceOracle oracle = IPriceOracle(ISpoke(aaveV4Position.spoke).ORACLE());
    uint256 collateralPrice = oracle.getReservePrice(aaveV4Position.colReserveId);
    uint256 debtPrice = oracle.getReservePrice(aaveV4Position.debtReserveId);

    return Math.mulDiv(
      collateralAmount,
      collateralPrice * (10 ** debtDecimals),
      debtPrice * (10 ** collateralDecimals)
    );
  }

  /// @dev Equivalent to `abi.decode(data, (AaveV4DeleverageIntentData))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeIntentData(bytes calldata data)
    private
    pure
    returns (AaveV4DeleverageIntentData calldata aaveV4IntentData)
  {
    assembly ('memory-safe') {
      aaveV4IntentData := data.offset
    }
  }

  /// @dev Equivalent to `abi.decode(data, (AaveV4DeleverageCallback))`. The struct is static,
  /// so its head is encoded in place.
  function _decodeHookCallback(bytes calldata data)
    private
    pure
    returns (AaveV4DeleverageCallback calldata aaveV4Callback)
  {
    assembly ('memory-safe') {
      aaveV4Callback := data.offset
    }
  }
}
