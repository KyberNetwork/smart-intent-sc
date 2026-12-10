// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import './DeleverageBase.t.sol';
import {IKSDeleverageHook} from 'src/interfaces/hooks/IKSDeleverageHook.sol';

import {KSDeleverageMorphoHook} from 'src/hooks/deleverage/KSDeleverageMorphoHook.sol';
import {IKSDeleverageMorphoHook} from 'src/interfaces/hooks/deleverage/IKSDeleverageMorphoHook.sol';

import {ErrorsLib} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/ErrorsLib.sol';
import {IMorpho, MarketParams} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/IMorpho.sol';
import {IOracle} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/IOracle.sol';
import {
  MarketParamsLib,
  MorphoBalancesLib,
  MorphoLib
} from 'ks-zap-aggregation-public-sc/src/vendors/morpho/MorphoBalancesLib.sol';

/// @notice Morpho Blue (Ethereum) implementation of the abstract deleverage test: WBTC collateral,
/// USDC debt
abstract contract DeleverageMorphoSetup is DeleverageBaseTest {
  using ArraysHelper for *;
  using MarketParamsLib for MarketParams;
  using MorphoBalancesLib for IMorpho;
  using MorphoLib for IMorpho;

  address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
  address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
  bytes32 internal constant MARKET_ID =
    0x3a85e619751152991742810df6ec69ce473daef99e28a64ab2340d7b7ccfee49;
  uint256 internal constant COLLATERAL_SUPPLY = 10e8;
  uint256 internal constant LENDER_SUPPLY = 100_000_000e6;

  IMorpho internal morpho = IMorpho(MORPHO_BLUE);

  function _forkBlock() internal pure override returns (uint256) {
    return 23_589_262;
  }

  function _deployHook(address flAdapter_) internal override returns (address) {
    return address(
      new KSDeleverageMorphoHook(
        admin, [guardian].toMemoryArray(), [address(router)].toMemoryArray(), flAdapter_
      )
    );
  }

  function _protocolName() internal pure override returns (string memory) {
    return 'morpho';
  }

  function _collateralToken() internal pure override returns (address) {
    return WBTC;
  }

  function _debtToken() internal pure override returns (address) {
    return USDC;
  }

  function _params() internal view returns (MarketParams memory) {
    return morpho.idToMarketParams(MARKET_ID);
  }

  function _openPosition(address user, uint256 targetHF) internal override {
    MarketParams memory mp = _params();

    // a lender makes sure the market has the liquidity to borrow
    address lender = makeAddr('lender');
    deal(USDC, lender, LENDER_SUPPLY);
    vm.startPrank(lender);
    IERC20(USDC).approve(MORPHO_BLUE, type(uint256).max);
    morpho.supply(mp, LENDER_SUPPLY, 0, lender, '');
    vm.stopPrank();

    deal(WBTC, user, COLLATERAL_SUPPLY);
    vm.startPrank(user);
    IERC20(WBTC).approve(MORPHO_BLUE, type(uint256).max);
    morpho.supplyCollateral(mp, COLLATERAL_SUPPLY, user, '');
    uint256 maxBorrow =
      Math.mulDiv(Math.mulDiv(COLLATERAL_SUPPLY, IOracle(mp.oracle).price(), 1e36), mp.lltv, 1e18);
    morpho.borrow(mp, maxBorrow * 1e18 / targetHF, 0, user, user);
    vm.stopPrank();
  }

  function _grantAuthority(address user) internal override {
    vm.prank(user);
    morpho.setAuthorization(hook, true);
  }

  function _encodeIntentData(IKSDeleverageHook.DeleverageParams memory params)
    internal
    view
    override
    returns (bytes memory)
  {
    return abi.encode(
      IKSDeleverageMorphoHook.MorphoDeleverageIntentData({
        params: params,
        position: IKSDeleverageMorphoHook.MorphoPosition({
          morpho: MORPHO_BLUE, marketParams: _params()
        })
      })
    );
  }

  function _missingGrantRevertData() internal pure override returns (bytes memory) {
    return abi.encodeWithSignature('Error(string)', ErrorsLib.UNAUTHORIZED);
  }

  function _oracleQuote(uint256 collateralAmount) internal view override returns (uint256) {
    return Math.mulDiv(collateralAmount, IOracle(_params().oracle).price(), 1e36);
  }

  function _healthFactor(address user) internal view override returns (uint256) {
    MarketParams memory mp = _params();
    uint256 borrowed = morpho.expectedBorrowAssets(mp, user);
    if (borrowed == 0) return type(uint256).max;
    uint256 maxBorrow = Math.mulDiv(
      Math.mulDiv(_collateralOf(user), IOracle(mp.oracle).price(), 1e36), mp.lltv, 1e18
    );
    return Math.mulDiv(maxBorrow, 1e18, borrowed);
  }

  function _debtOf(address user) internal view override returns (uint256) {
    return morpho.expectedBorrowAssets(_params(), user);
  }

  function _collateralOf(address user) internal view override returns (uint256) {
    return morpho.collateral(MARKET_ID, user);
  }

  function _eventTopic() internal pure override returns (bytes32) {
    return IKSDeleverageMorphoHook.DeleverageMorpho.selector;
  }

  function _decodeEvent(Vm.Log memory log)
    internal
    view
    override
    returns (bytes32 intentHash, address user, IKSDeleverageHook.DeleverageResult memory r)
  {
    intentHash = log.topics[1];
    user = address(uint160(uint256(log.topics[2])));
    assertEq(log.topics[3], MARKET_ID, 'event marketId');
    address m;
    address x;
    address d;
    (m, x, d, r) =
      abi.decode(log.data, (address, address, address, IKSDeleverageHook.DeleverageResult));
    assertEq(m, address(morpho), 'event morpho');
    assertEq(x, WBTC, 'event collateralToken');
    assertEq(d, USDC, 'event loanToken');
  }
}

contract DeleverageMorphoTest is DeleverageMorphoSetup, DeleverageSharedTests {
  function testMorphoMorphoFlashLoanSuccess() public {
    _testMorphoFlashLoanSuccess();
  }

  function testMorphoMorphoFlashLoanWarmSuccess() public {
    _testMorphoFlashLoanWarmSuccess();
  }

  function testMorphoAaveV3FlashLoanSuccess() public {
    _testAaveV3FlashLoanSuccess();
  }

  function testMorphoZeroFeeWithoutPartnerConfigSuccess() public {
    _testZeroFeeWithoutPartnerConfigSuccess();
  }

  function testMorphoOverpaymentGoesToRecipientSuccess() public {
    _testOverpaymentGoesToRecipientSuccess();
  }

  function testMorphoUnlistedSwapTargetSuccess() public {
    _testUnlistedSwapTargetSuccess();
  }

  function testRevert_Morpho_HealthFactorNotTriggered() public {
    _testRevert_HealthFactorNotTriggered();
  }

  function testRevert_Morpho_HealthFactorOutOfRange_TooHigh() public {
    _testRevert_HealthFactorOutOfRange_TooHigh();
  }

  function testRevert_Morpho_HealthFactorOutOfRange_TooLow() public {
    _testRevert_HealthFactorOutOfRange_TooLow();
  }

  function testRevert_Morpho_InvalidHFRange() public {
    _testRevert_InvalidHFRange();
  }

  function testRevert_Morpho_FeeRateTooHigh() public {
    _testRevert_FeeRateTooHigh();
  }

  function testRevert_Morpho_InvalidMaxSlippage() public {
    _testRevert_InvalidMaxSlippage();
  }

  function testRevert_Morpho_InvalidRecipient() public {
    _testRevert_InvalidRecipient();
  }

  function testRevert_Morpho_SwapOutputTooLow() public {
    _testRevert_SwapOutputTooLow();
  }

  function testRevert_Morpho_WithdrawExceedsMax() public {
    _testRevert_WithdrawExceedsMax();
  }

  function testRevert_Morpho_MissingUserGrant() public {
    _testRevert_MissingUserGrant();
  }

  function testRevert_Morpho_MismatchedArrayLengths_EmptyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_EmptyPartnerConfigs();
  }

  function testRevert_Morpho_MismatchedArrayLengths_TooManyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_TooManyPartnerConfigs();
  }

  function testRevert_Morpho_EnforcedPause() public {
    _testRevert_EnforcedPause();
  }
}
