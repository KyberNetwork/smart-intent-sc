// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

/// @title IKSDeleverageHook
/// @notice Interface of {BaseDeleverageHook}
interface IKSDeleverageHook {
  /**
   * @notice Common intent parameters of the user, signed inside each hook's intent data
   * @param recipient The receiver of the leftovers; not zero
   * @param triggerHF The hook runs only if the health factor before is below this value (WAD)
   * @param minHF The minimum health factor after the run
   * @param maxHF The maximum health factor after the run
   * @param maxCollateralWithdraw The cap on the collateral withdrawn in one run, fee included
   * @param maxFeeRate The maximum fee rate, with 1e6 as denominator
   * @param maxSlippage The maximum loss against the oracle quote, with 1e6 as denominator. It
   * includes the swap slippage and the flash loan premium.
   */
  struct DeleverageParams {
    address recipient;
    uint256 triggerHF;
    uint256 minHF;
    uint256 maxHF;
    uint256 maxCollateralWithdraw;
    uint256 maxFeeRate;
    uint256 maxSlippage;
  }

  /**
   * @notice Action data of the operator, encoded in `hookActionData`
   * @param feeRate The fee rate, with 1e6 as denominator; at most `maxFeeRate`
   * @param flashLoanSource The flash loan source, as `IFlashLoanAdapter.FlashLoanSource`
   * @param callbackCaller The address that calls back the flash loan adapter
   * @param swapTarget The contract that swaps the collateral to the debt token
   * @param flashLoanParams The parameters of the flash loan source
   * @param swapData The calldata of the swap
   */
  struct DeleverageActionData {
    uint256 feeRate;
    uint256 flashLoanSource;
    address callbackCaller;
    address swapTarget;
    bytes flashLoanParams;
    bytes swapData;
  }

  /// @notice The protocol-agnostic part of the callback; each hook's callback struct starts with it
  struct DeleverageCallback {
    bytes32 intentHash;
    address mainAddress;
    address recipient;
    address swapTarget;
    address collateralToken;
    address debtToken;
    uint256 feeRate;
    uint256 maxCollateralWithdraw;
    uint256 minHF;
    uint256 maxHF;
    uint256 maxSlippage;
    uint256 hfBefore;
  }

  /// @notice The amounts and health factors of one deleverage run
  struct DeleverageResult {
    uint256 flashLoanOwed;
    uint256 swapAmountIn;
    uint256 swapAmountOut;
    uint256 debtRepaid;
    uint256 collateralWithdrawn;
    uint256 fee;
    uint256 hfBefore;
    uint256 hfAfter;
  }

  error InvalidHFRange();
  error FeeRateTooHigh(uint256 feeRate, uint256 maxFeeRate);
  error InvalidMaxSlippage();
  error InvalidRecipient();
  error InvalidPosition();
  error HealthFactorNotTriggered(uint256 hf, uint256 triggerHF);
  error HealthFactorOutOfRange(uint256 hf, uint256 minHF, uint256 maxHF);
  error SwapOutputTooLow(uint256 amountOut, uint256 minAmountOut);
  error WithdrawExceedsMax(uint256 withdrawAmount, uint256 maxWithdraw);
  error NotFlashLoanAdapter();
  error InvalidCallbackData();
  error InvalidLoanToken();

  /// @notice The flash loan adapter that the hook uses
  function FLASH_LOAN_ADAPTER() external view returns (address);

  /**
   * @notice Repays the debt and withdraws the collateral. It accepts only the callback data of the
   * flash loan in progress, once.
   * @param callbackData The encoded callback struct of the hook
   * @param flashLoanOwed The amount of collateral that the flash loan adapter owes the lender
   * @param swapAmountIn The amount of collateral that the swap spent
   */
  function repayAndWithdrawCollateral(
    bytes calldata callbackData,
    uint256 flashLoanOwed,
    uint256 swapAmountIn
  ) external;
}
