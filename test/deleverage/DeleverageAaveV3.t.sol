// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import './DeleverageBase.t.sol';
import {IKSDeleverageHook} from 'src/interfaces/hooks/IKSDeleverageHook.sol';

import {KSDeleverageAaveV3Hook} from 'src/hooks/deleverage/KSDeleverageAaveV3Hook.sol';
import {IKSDeleverageAaveV3Hook} from 'src/interfaces/hooks/deleverage/IKSDeleverageAaveV3Hook.sol';

import {CustomRevert} from 'ks-common-sc/src/libraries/CustomRevert.sol';
import {IAaveOracle} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IAaveOracle.sol';
import {IPool} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IPool.sol';
import {IERC20Errors} from 'openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol';
import {
  IERC20Metadata
} from 'openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol';

/// @notice Aave V3 (Ethereum core market) implementation of the abstract deleverage test: WETH
/// collateral, USDT debt
abstract contract DeleverageAaveV3Setup is DeleverageBaseTest {
  address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
  uint256 internal constant COLLATERAL_SUPPLY = 100 ether;

  using ArraysHelper for *;

  IPool internal pool = IPool(AAVE_V3_POOL);

  function _forkBlock() internal pure override returns (uint256) {
    return 23_589_262;
  }

  function _deployHook(address flAdapter_) internal override returns (address) {
    return address(
      new KSDeleverageAaveV3Hook(
        admin, [guardian].toMemoryArray(), [address(router)].toMemoryArray(), flAdapter_
      )
    );
  }

  function _protocolName() internal pure override returns (string memory) {
    return 'aaveV3';
  }

  function _collateralToken() internal pure override returns (address) {
    return WETH;
  }

  function _debtToken() internal pure override returns (address) {
    return USDT;
  }

  function _openPosition(address user, uint256 targetHF) internal override {
    deal(WETH, user, COLLATERAL_SUPPLY);
    vm.startPrank(user);
    IERC20(WETH).approve(address(pool), type(uint256).max);
    pool.supply(WETH, COLLATERAL_SUPPLY, user, 0);

    (uint256 collateralBase,,, uint256 liquidationThreshold,,) = pool.getUserAccountData(user);
    uint256 debtBase = collateralBase * liquidationThreshold / 10_000 * 1e18 / targetHF;
    uint256 priceD = _oracle().getAssetPrice(USDT);
    pool.borrow(USDT, debtBase * 10 ** IERC20Metadata(USDT).decimals() / priceD, 2, 0, user);
    vm.stopPrank();
  }

  function _grantAuthority(address user) internal override {
    address aToken = pool.getReserveAToken(WETH);
    vm.prank(user);
    IERC20(aToken).approve(hook, type(uint256).max);
  }

  function _encodeIntentData(IKSDeleverageHook.DeleverageParams memory params)
    internal
    view
    override
    returns (bytes memory)
  {
    return abi.encode(
      IKSDeleverageAaveV3Hook.AaveV3DeleverageIntentData({
        params: params,
        position: IKSDeleverageAaveV3Hook.AaveV3Position({
          pool: address(pool), collateralToken: WETH, debtToken: USDT
        })
      })
    );
  }

  function _missingGrantRevertData() internal view override returns (bytes memory) {
    Scenario memory s = _defaultScenario();
    uint256 owed = s.flashAmount + s.flashPremium;
    uint256 withdrawAmount = owed + owed * s.feeRate / RATE_DENOMINATOR;
    // The Aave V3 library pulls one wei more than the withdrawal from the aToken
    return abi.encodeWithSelector(
      CustomRevert.WrappedError.selector,
      pool.getReserveAToken(WETH),
      IERC20.transferFrom.selector,
      abi.encodeWithSelector(
        IERC20Errors.ERC20InsufficientAllowance.selector, hook, 0, withdrawAmount + 1
      ),
      abi.encodeWithSelector(TokenHelper.ERC20TransferFailed.selector)
    );
  }

  function _oracle() internal view returns (IAaveOracle) {
    return IAaveOracle(pool.ADDRESSES_PROVIDER().getPriceOracle());
  }

  function _oracleQuote(uint256 collateralAmount) internal view override returns (uint256) {
    IAaveOracle oracle = _oracle();
    return Math.mulDiv(
      collateralAmount,
      oracle.getAssetPrice(WETH) * 10 ** IERC20Metadata(USDT).decimals(),
      oracle.getAssetPrice(USDT) * 10 ** IERC20Metadata(WETH).decimals()
    );
  }

  function _healthFactor(address user) internal view override returns (uint256 hf) {
    (,,,,, hf) = pool.getUserAccountData(user);
  }

  function _debtOf(address user) internal view override returns (uint256) {
    return IERC20(pool.getReserveVariableDebtToken(USDT)).balanceOf(user);
  }

  function _collateralOf(address user) internal view override returns (uint256) {
    return IERC20(pool.getReserveAToken(WETH)).balanceOf(user);
  }

  function _eventTopic() internal pure override returns (bytes32) {
    return IKSDeleverageAaveV3Hook.DeleverageAaveV3.selector;
  }

  function _decodeEvent(Vm.Log memory log)
    internal
    view
    override
    returns (bytes32 intentHash, address user, IKSDeleverageHook.DeleverageResult memory r)
  {
    intentHash = log.topics[1];
    user = address(uint160(uint256(log.topics[2])));
    assertEq(address(uint160(uint256(log.topics[3]))), address(pool), 'event pool');
    address x;
    address d;
    (x, d, r) = abi.decode(log.data, (address, address, IKSDeleverageHook.DeleverageResult));
    assertEq(x, WETH, 'event collateralToken');
    assertEq(d, USDT, 'event debtToken');
  }
}

contract DeleverageAaveV3Test is DeleverageAaveV3Setup, DeleverageSharedTests {
  function testAaveV3MorphoFlashLoanSuccess() public {
    _testMorphoFlashLoanSuccess();
  }

  function testAaveV3MorphoFlashLoanWarmSuccess() public {
    _testMorphoFlashLoanWarmSuccess();
  }

  function testAaveV3AaveV3FlashLoanSuccess() public {
    _testAaveV3FlashLoanSuccess();
  }

  function testAaveV3ZeroFeeWithoutPartnerConfigSuccess() public {
    _testZeroFeeWithoutPartnerConfigSuccess();
  }

  function testAaveV3OverpaymentGoesToRecipientSuccess() public {
    _testOverpaymentGoesToRecipientSuccess();
  }

  function testAaveV3UnlistedSwapTargetSuccess() public {
    _testUnlistedSwapTargetSuccess();
  }

  function testRevert_AaveV3_HealthFactorNotTriggered() public {
    _testRevert_HealthFactorNotTriggered();
  }

  function testRevert_AaveV3_HealthFactorOutOfRange_TooHigh() public {
    _testRevert_HealthFactorOutOfRange_TooHigh();
  }

  function testRevert_AaveV3_HealthFactorOutOfRange_TooLow() public {
    _testRevert_HealthFactorOutOfRange_TooLow();
  }

  function testRevert_AaveV3_InvalidHFRange() public {
    _testRevert_InvalidHFRange();
  }

  function testRevert_AaveV3_FeeRateTooHigh() public {
    _testRevert_FeeRateTooHigh();
  }

  function testRevert_AaveV3_InvalidMaxSlippage() public {
    _testRevert_InvalidMaxSlippage();
  }

  function testRevert_AaveV3_InvalidRecipient() public {
    _testRevert_InvalidRecipient();
  }

  function testRevert_AaveV3_SwapOutputTooLow() public {
    _testRevert_SwapOutputTooLow();
  }

  function testRevert_AaveV3_WithdrawExceedsMax() public {
    _testRevert_WithdrawExceedsMax();
  }

  function testRevert_AaveV3_MissingUserGrant() public {
    _testRevert_MissingUserGrant();
  }

  function testRevert_AaveV3_MismatchedArrayLengths_EmptyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_EmptyPartnerConfigs();
  }

  function testRevert_AaveV3_MismatchedArrayLengths_TooManyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_TooManyPartnerConfigs();
  }

  function testRevert_AaveV3_EnforcedPause() public {
    _testRevert_EnforcedPause();
  }
}
