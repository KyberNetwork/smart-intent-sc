// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.28;

import {IKSDeleverageHook} from '../../interfaces/hooks/IKSDeleverageHook.sol';
import {IKSSmartIntentHook} from '../../interfaces/hooks/IKSSmartIntentHook.sol';
import {ActionData} from '../../types/ActionData.sol';
import {IntentData} from '../../types/IntentData.sol';
import {BaseStatefulHook} from '../base/BaseStatefulHook.sol';

import {ManagementBase} from 'ks-common-sc/src/base/ManagementBase.sol';
import {ManagementPausable} from 'ks-common-sc/src/base/ManagementPausable.sol';
import {KSRoles} from 'ks-common-sc/src/libraries/KSRoles.sol';
import {CalldataDecoder} from 'ks-common-sc/src/libraries/calldata/CalldataDecoder.sol';
import {TokenHelper} from 'ks-common-sc/src/libraries/token/TokenHelper.sol';
import {
  IFlashLoanAdapter
} from 'ks-zap-aggregation-public-sc/src/interfaces/adapters/flashloan/IFlashLoanAdapter.sol';
import {
  IFlashLoanReceiver
} from 'ks-zap-aggregation-public-sc/src/interfaces/adapters/flashloan/IFlashLoanReceiver.sol';
import {CommonLibrary} from 'ks-zap-aggregation-public-sc/src/libraries/CommonLibrary.sol';
import {Address} from 'openzeppelin-contracts/contracts/utils/Address.sol';
import {Math} from 'openzeppelin-contracts/contracts/utils/math/Math.sol';

/// @title BaseDeleverageHook
/// @notice Base hook that repays debt of a lending position with a flash loan of its collateral
/// @dev Each hook runs its own flow in `beforeExecution` and `repayAndWithdrawCollateral`. This
/// contract holds the shared steps. `afterExecution` only forwards the fee that stays in the hook.
abstract contract BaseDeleverageHook is
  BaseStatefulHook,
  ManagementPausable,
  IKSDeleverageHook,
  IFlashLoanReceiver
{
  using TokenHelper for address;
  using Address for address;
  using CommonLibrary for address;
  using CalldataDecoder for bytes;

  /// @notice The denominator of the fee rate and the slippage
  uint256 public constant RATE_DENOMINATOR = 1e6;

  /// @inheritdoc IKSDeleverageHook
  address public immutable FLASH_LOAN_ADAPTER;

  /// @notice The address of the hook, also inside the delegatecall of the flash loan adapter
  address internal immutable SELF;

  /// @notice The hash of the callback data of the flash loan that runs now
  bytes32 private transient _callbackHash;

  constructor(
    address initialAdmin,
    address[] memory initialGuardians,
    address[] memory initialRouters,
    address flashLoanAdapter
  )
    BaseStatefulHook(initialRouters)
    ManagementBase(0, initialAdmin)
    checkAddress(flashLoanAdapter)
  {
    _batchGrantRole(KSRoles.GUARDIAN_ROLE, initialGuardians);

    FLASH_LOAN_ADAPTER = flashLoanAdapter;
    SELF = address(this);
  }

  modifier checkTokenLengths(ActionData calldata actionData) override {
    if (actionData.erc20Ids.length != 0) revert InvalidTokenData();
    if (actionData.erc721Ids.length != 0) revert InvalidTokenData();
    _;
  }

  /// @inheritdoc IFlashLoanReceiver
  function receiveFlashLoan(
    address[] calldata tokens,
    uint256[] calldata owedAmounts,
    bytes calldata ownerData,
    bytes calldata solverData
  ) external override {
    // The flash loan adapter delegatecalls this function, so `address(this)` is the adapter and
    // only immutables and constants are usable.
    if (address(this) != FLASH_LOAN_ADAPTER) revert NotFlashLoanAdapter();

    // Each hook encodes its callback as a static struct that starts with DeleverageCallback.
    DeleverageCallback calldata callback = _decodeCallback(ownerData);
    if (tokens.length != 1 || tokens[0] != callback.collateralToken) revert InvalidLoanToken();

    uint256 swapAmountIn = _swap(callback.collateralToken, callback.swapTarget, solverData);

    // The flash loan adapter repays the lender from its balance after this call returns.
    IKSDeleverageHook(SELF).repayAndWithdrawCollateral(ownerData, owedAmounts[0], swapAmountIn);
  }

  /// @inheritdoc IKSSmartIntentHook
  function afterExecution(
    bytes32,
    IntentData calldata,
    bytes calldata beforeExecutionData,
    bytes calldata
  )
    external
    override
    onlyWhitelistedRouter
    returns (
      address[] memory tokens,
      uint256[] memory fees,
      uint256[] memory amounts,
      address recipient
    )
  {
    address collateralToken = beforeExecutionData.decodeAddress(0);
    recipient = beforeExecutionData.decodeAddress(1);

    uint256 fee = collateralToken.selfBalance();
    if (fee == 0) {
      return (new address[](0), new uint256[](0), new uint256[](0), recipient);
    }

    collateralToken.safeTransfer(msg.sender, fee);

    tokens = new address[](1);
    fees = new uint256[](1);
    amounts = new uint256[](1);
    tokens[0] = collateralToken;
    fees[0] = fee;
  }

  /// @dev Reverts if the signed parameters or the action data of the operator are not valid
  function _validateParams(
    DeleverageParams calldata params,
    DeleverageActionData calldata deleverageActionData
  ) internal pure {
    if (params.triggerHF > params.minHF || params.minHF > params.maxHF) revert InvalidHFRange();

    if (deleverageActionData.feeRate > params.maxFeeRate) {
      revert FeeRateTooHigh(deleverageActionData.feeRate, params.maxFeeRate);
    }

    if (params.maxSlippage >= RATE_DENOMINATOR) revert InvalidMaxSlippage();

    if (params.recipient == address(0)) revert InvalidRecipient();
  }

  /// @dev Reverts if `hfBefore` is not below `triggerHF`
  function _checkTriggered(uint256 hfBefore, uint256 triggerHF) internal pure {
    if (hfBefore >= triggerHF) revert HealthFactorNotTriggered(hfBefore, triggerHF);
  }

  /// @dev Returns the protocol-agnostic part of the callback of the run
  function _buildCallback(
    bytes32 intentHash,
    address mainAddress,
    address collateralToken,
    address debtToken,
    uint256 hfBefore,
    DeleverageParams calldata params,
    DeleverageActionData calldata deleverageActionData
  ) internal pure returns (DeleverageCallback memory) {
    return DeleverageCallback({
      intentHash: intentHash,
      mainAddress: mainAddress,
      recipient: params.recipient,
      swapTarget: deleverageActionData.swapTarget,
      collateralToken: collateralToken,
      debtToken: debtToken,
      feeRate: deleverageActionData.feeRate,
      maxCollateralWithdraw: params.maxCollateralWithdraw,
      minHF: params.minHF,
      maxHF: params.maxHF,
      maxSlippage: params.maxSlippage,
      hfBefore: hfBefore
    });
  }

  /// @dev Reverts if `callbackData` is not the data of the run that is in progress, and clears the
  /// hash, so that the data is accepted once
  function _checkCallbackData(bytes calldata callbackData) internal {
    // The hash is set only during a run. A call other than the callback of the flash loan adapter
    // uses the hash up, and the callback then reverts.
    if (keccak256(callbackData) != _callbackHash) revert InvalidCallbackData();

    _callbackHash = bytes32(0);
  }

  /// @dev Runs the flash loan, with `callbackData` bound to this run by its hash
  function _flashLoan(bytes memory callbackData, DeleverageActionData calldata deleverageActionData)
    internal
  {
    // The flash loan adapter returns the same bytes to `repayAndWithdrawCollateral`. The hash
    // binds them, so that only this run can reach that function.
    _callbackHash = keccak256(callbackData);

    IFlashLoanAdapter(FLASH_LOAN_ADAPTER)
      .execute(
        abi.encode(SELF, callbackData),
        abi.encode(
          deleverageActionData.flashLoanSource,
          deleverageActionData.callbackCaller,
          deleverageActionData.flashLoanParams,
          deleverageActionData.swapData
        )
      );
  }

  /// @dev Swaps collateral for the debt token through `swapTarget`, and returns the collateral
  /// spent
  function _swap(address collateralToken, address swapTarget, bytes calldata swapData)
    internal
    returns (uint256 swapAmountIn)
  {
    // The swap target takes the collateral that the swap data names, under a maximum approval
    // that is reset after the call. The swap data must send the debt token to the hook. The hook
    // reads its own balance as the swap output.
    uint256 collateralBalanceBefore = collateralToken.selfBalance();

    collateralToken.forceApproveInf(swapTarget);
    swapTarget.functionCall(swapData);
    collateralToken.resetApproval(swapTarget);

    swapAmountIn = collateralBalanceBefore - collateralToken.selfBalance();
  }

  /// @dev Returns the result of the run with its first fields set, and the collateral that the hook
  /// owes the flash loan adapter
  function _initResult(
    DeleverageCallback calldata callback,
    uint256 flashLoanOwed,
    uint256 swapAmountIn
  ) internal view returns (DeleverageResult memory result, uint256 collateralOwed) {
    result.flashLoanOwed = flashLoanOwed;
    result.swapAmountIn = swapAmountIn;
    result.hfBefore = callback.hfBefore;
    result.swapAmountOut = callback.debtToken.selfBalance();

    // Collateral that stays in the flash loan adapter reduces what the hook must provide.
    collateralOwed =
      Math.saturatingSub(flashLoanOwed, callback.collateralToken.balanceOf(FLASH_LOAN_ADAPTER));
  }

  /// @dev Reverts if `swapAmountOut` is below `quoteAmountOut` less `maxSlippage`
  function _checkSwapOutput(uint256 quoteAmountOut, uint256 swapAmountOut, uint256 maxSlippage)
    internal
    pure
  {
    uint256 minSwapAmountOut;
    // `_validateParams` requires `maxSlippage < RATE_DENOMINATOR`, and the callback data binds it.
    unchecked {
      minSwapAmountOut =
        Math.mulDiv(quoteAmountOut, RATE_DENOMINATOR - maxSlippage, RATE_DENOMINATOR);
    }

    if (swapAmountOut < minSwapAmountOut) revert SwapOutputTooLow(swapAmountOut, minSwapAmountOut);
  }

  /// @dev Returns the fee and the collateral to withdraw, and reverts if it is above
  /// `maxCollateralWithdraw`
  function _computeWithdrawAmount(
    uint256 collateralOwed,
    uint256 feeRate,
    uint256 maxCollateralWithdraw
  ) internal pure returns (uint256 fee, uint256 withdrawAmount) {
    fee = Math.mulDiv(collateralOwed, feeRate, RATE_DENOMINATOR);
    withdrawAmount = collateralOwed + fee;

    if (withdrawAmount > maxCollateralWithdraw) {
      revert WithdrawExceedsMax(withdrawAmount, maxCollateralWithdraw);
    }
  }

  /// @dev Reverts if `hfAfter` is not in [`minHF`, `maxHF`]
  function _checkHealthFactorAfter(uint256 hfAfter, uint256 minHF, uint256 maxHF) internal pure {
    if (hfAfter < minHF || hfAfter > maxHF) revert HealthFactorOutOfRange(hfAfter, minHF, maxHF);
  }

  /// @dev Pays back the flash loan adapter, sends the debt token left except 1 wei to the
  /// recipient, and returns the debt repaid
  function _settle(
    DeleverageCallback calldata callback,
    uint256 collateralOwed,
    uint256 swapAmountOut
  ) internal returns (uint256 debtRepaid) {
    // The fee stays in the hook for `afterExecution`.
    callback.collateralToken.safeTransfer(FLASH_LOAN_ADAPTER, collateralOwed);

    uint256 debtTokenLeft = callback.debtToken.selfBalance();
    // `swapAmountOut` is the balance before the repay, and the repay only lowers the balance.
    unchecked {
      debtRepaid = swapAmountOut - debtTokenLeft;
    }

    // The hook keeps 1 wei of the debt token, so that its balance slot stays non-zero for later
    // runs.
    if (debtTokenLeft > 1) {
      unchecked {
        callback.debtToken.safeTransfer(callback.recipient, debtTokenLeft - 1);
      }
    }
  }

  /// @dev Equivalent to `abi.decode(data, (DeleverageActionData))`. DeleverageActionData is a
  /// dynamic struct, so the encoding starts with an offset.
  function _decodeActionData(bytes calldata data)
    internal
    pure
    returns (DeleverageActionData calldata deleverageActionData)
  {
    assembly ('memory-safe') {
      deleverageActionData := add(data.offset, calldataload(data.offset))
    }
  }

  /// @dev Reads the DeleverageCallback at the start of the callback struct of a hook. The callback
  /// structs of the hooks start with DeleverageCallback, which is static, so it is encoded in
  /// place.
  function _decodeCallback(bytes calldata data)
    internal
    pure
    returns (DeleverageCallback calldata callback)
  {
    assembly ('memory-safe') {
      callback := data.offset
    }
  }
}
