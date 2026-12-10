// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import './DeleverageBase.t.sol';
import {IKSDeleverageHook} from 'src/interfaces/hooks/IKSDeleverageHook.sol';

import {KSDeleverageAaveV4Hook} from 'src/hooks/deleverage/KSDeleverageAaveV4Hook.sol';
import {IKSDeleverageAaveV4Hook} from 'src/interfaces/hooks/deleverage/IKSDeleverageAaveV4Hook.sol';

import {IHubBase} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/IHubBase.sol';
import {IPriceOracle} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/IPriceOracle.sol';
import {ISpoke} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/ISpoke.sol';
import {
  ITakerPositionManager
} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v4/ITakerPositionManager.sol';

/// @notice Aave V4 (main spoke on Ethereum) implementation of the abstract deleverage test: WETH
/// collateral, USDT debt
abstract contract DeleverageAaveV4Setup is DeleverageBaseTest {
  address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
  address internal constant HUB = 0xCca852Bc40e560adC3b1Cc58CA5b55638ce826c9;
  address internal constant SPOKE = 0x94e7A5dCbE816e498b89aB752661904E2F56c485;
  address internal constant GIVER_PM = 0x17A54b8d6D9C68e7fa1C7112AC998EA1BA51d11e;
  address internal constant TAKER_PM = 0x6c044c0D3801499bCAbfAd458B70880bc518e9F7;
  uint256 internal constant COLLATERAL_SUPPLY = 50 ether;

  using ArraysHelper for *;

  ISpoke internal spoke = ISpoke(SPOKE);

  function _forkBlock() internal pure override returns (uint256) {
    return 24_791_275;
  }

  function _colReserveId() internal view returns (uint256) {
    return spoke.getReserveId(HUB, IHubBase(HUB).getAssetId(WETH));
  }

  function _debtReserveId() internal view returns (uint256) {
    return spoke.getReserveId(HUB, IHubBase(HUB).getAssetId(USDT));
  }

  function _deployHook(address flAdapter_) internal override returns (address) {
    return address(
      new KSDeleverageAaveV4Hook(
        admin, [guardian].toMemoryArray(), [address(router)].toMemoryArray(), flAdapter_
      )
    );
  }

  function _protocolName() internal pure override returns (string memory) {
    return 'aaveV4';
  }

  function _collateralToken() internal pure override returns (address) {
    return WETH;
  }

  function _debtToken() internal pure override returns (address) {
    return USDT;
  }

  function _openPosition(address user, uint256 targetHF) internal override {
    uint256 colId = _colReserveId();
    uint256 debtId = _debtReserveId();
    deal(WETH, user, COLLATERAL_SUPPLY);
    vm.startPrank(user);
    IERC20(WETH).approve(SPOKE, type(uint256).max);
    spoke.supply(colId, COLLATERAL_SUPPLY, user);
    spoke.setUsingAsCollateral(colId, true, user);

    // debt value = collateral value * average collateral factor / target HF, in oracle units
    IPriceOracle oracle = IPriceOracle(spoke.ORACLE());
    uint256 collateralValue =
      COLLATERAL_SUPPLY * oracle.getReservePrice(colId) / 10 ** spoke.getReserve(colId).decimals;
    uint256 debtValue =
      collateralValue * spoke.getUserAccountData(user).avgCollateralFactor / targetHF;
    uint256 amount =
      debtValue * 10 ** spoke.getReserve(debtId).decimals / oracle.getReservePrice(debtId);
    spoke.borrow(debtId, amount, user);
    vm.stopPrank();
  }

  function _grantAuthority(address user) internal override {
    vm.startPrank(user);
    spoke.setUserPositionManager(GIVER_PM, true);
    spoke.setUserPositionManager(TAKER_PM, true);
    ITakerPositionManager(TAKER_PM).approveWithdraw(SPOKE, _colReserveId(), hook, type(uint256).max);
    vm.stopPrank();
  }

  function _encodeIntentData(IKSDeleverageHook.DeleverageParams memory params)
    internal
    view
    override
    returns (bytes memory)
  {
    return abi.encode(
      IKSDeleverageAaveV4Hook.AaveV4DeleverageIntentData({
        params: params,
        position: IKSDeleverageAaveV4Hook.AaveV4Position({
          spoke: SPOKE,
          giverPositionManager: GIVER_PM,
          takerPositionManager: TAKER_PM,
          colReserveId: _colReserveId(),
          debtReserveId: _debtReserveId()
        })
      })
    );
  }

  function _missingGrantRevertData() internal pure override returns (bytes memory) {
    return abi.encodeWithSelector(ISpoke.Unauthorized.selector);
  }

  function _oracleQuote(uint256 collateralAmount) internal view override returns (uint256) {
    IPriceOracle oracle = IPriceOracle(spoke.ORACLE());
    uint256 colId = _colReserveId();
    uint256 debtId = _debtReserveId();
    return Math.mulDiv(
      collateralAmount,
      oracle.getReservePrice(colId) * 10 ** spoke.getReserve(debtId).decimals,
      oracle.getReservePrice(debtId) * 10 ** spoke.getReserve(colId).decimals
    );
  }

  function _healthFactor(address user) internal view override returns (uint256) {
    return spoke.getUserAccountData(user).healthFactor;
  }

  function _debtOf(address user) internal view override returns (uint256) {
    return spoke.getUserTotalDebt(_debtReserveId(), user);
  }

  function _collateralOf(address user) internal view override returns (uint256) {
    return spoke.getUserSuppliedAssets(_colReserveId(), user);
  }

  function _eventTopic() internal pure override returns (bytes32) {
    return IKSDeleverageAaveV4Hook.DeleverageAaveV4.selector;
  }

  function _decodeEvent(Vm.Log memory log)
    internal
    view
    override
    returns (bytes32 intentHash, address user, IKSDeleverageHook.DeleverageResult memory r)
  {
    intentHash = log.topics[1];
    user = address(uint160(uint256(log.topics[2])));
    assertEq(address(uint160(uint256(log.topics[3]))), SPOKE, 'event spoke');
    uint256 colId;
    uint256 debtId;
    address x;
    address d;
    (colId, debtId, x, d, r) = abi.decode(
      log.data, (uint256, uint256, address, address, IKSDeleverageHook.DeleverageResult)
    );
    assertEq(colId, _colReserveId(), 'event colReserveId');
    assertEq(debtId, _debtReserveId(), 'event debtReserveId');
    assertEq(x, WETH, 'event collateralToken');
    assertEq(d, USDT, 'event debtToken');
  }
}

contract DeleverageAaveV4Test is DeleverageAaveV4Setup, DeleverageSharedTests {
  function testAaveV4MorphoFlashLoanSuccess() public {
    _testMorphoFlashLoanSuccess();
  }

  function testAaveV4MorphoFlashLoanWarmSuccess() public {
    _testMorphoFlashLoanWarmSuccess();
  }

  function testAaveV4AaveV3FlashLoanSuccess() public {
    _testAaveV3FlashLoanSuccess();
  }

  function testAaveV4ZeroFeeWithoutPartnerConfigSuccess() public {
    _testZeroFeeWithoutPartnerConfigSuccess();
  }

  function testAaveV4OverpaymentGoesToRecipientSuccess() public {
    _testOverpaymentGoesToRecipientSuccess();
  }

  function testAaveV4UnlistedSwapTargetSuccess() public {
    _testUnlistedSwapTargetSuccess();
  }

  function testRevert_AaveV4_HealthFactorNotTriggered() public {
    _testRevert_HealthFactorNotTriggered();
  }

  function testRevert_AaveV4_HealthFactorOutOfRange_TooHigh() public {
    _testRevert_HealthFactorOutOfRange_TooHigh();
  }

  function testRevert_AaveV4_HealthFactorOutOfRange_TooLow() public {
    _testRevert_HealthFactorOutOfRange_TooLow();
  }

  function testRevert_AaveV4_InvalidHFRange() public {
    _testRevert_InvalidHFRange();
  }

  function testRevert_AaveV4_FeeRateTooHigh() public {
    _testRevert_FeeRateTooHigh();
  }

  function testRevert_AaveV4_InvalidMaxSlippage() public {
    _testRevert_InvalidMaxSlippage();
  }

  function testRevert_AaveV4_InvalidRecipient() public {
    _testRevert_InvalidRecipient();
  }

  function testRevert_AaveV4_SwapOutputTooLow() public {
    _testRevert_SwapOutputTooLow();
  }

  function testRevert_AaveV4_WithdrawExceedsMax() public {
    _testRevert_WithdrawExceedsMax();
  }

  function testRevert_AaveV4_MissingUserGrant() public {
    _testRevert_MissingUserGrant();
  }

  function testRevert_AaveV4_MismatchedArrayLengths_EmptyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_EmptyPartnerConfigs();
  }

  function testRevert_AaveV4_MismatchedArrayLengths_TooManyPartnerConfigs() public {
    _testRevert_MismatchedArrayLengths_TooManyPartnerConfigs();
  }

  function testRevert_AaveV4_EnforcedPause() public {
    _testRevert_EnforcedPause();
  }
}
