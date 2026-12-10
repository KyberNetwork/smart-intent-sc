// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import 'test/Base.t.sol';

import {BaseDeleverageHook} from 'src/hooks/deleverage/BaseDeleverageHook.sol';
import {IKSDeleverageHook} from 'src/interfaces/hooks/IKSDeleverageHook.sol';

import {ManagementPausable} from 'ks-common-sc/src/base/ManagementPausable.sol';
import {ICommon} from 'ks-common-sc/src/interfaces/ICommon.sol';
import {
  BoolAddress as ZapBoolAddress,
  toBoolAddress as zapToBoolAddress
} from 'ks-zap-aggregation-public-sc/src/types/BoolAddress.sol';
import {IPool} from 'ks-zap-aggregation-public-sc/src/vendors/aave-v3/IPool.sol';
import {IERC20} from 'openzeppelin-contracts/contracts/token/ERC20/IERC20.sol';
import {Pausable} from 'openzeppelin-contracts/contracts/utils/Pausable.sol';
import {Math} from 'openzeppelin-contracts/contracts/utils/math/Math.sol';

/**
 * @notice Reusable helpers of the deleverage hook tests. A protocol test implements the abstract
 * functions at the bottom; the shared scenarios live in {DeleverageSharedTests}.
 */
abstract contract DeleverageBaseTest is BaseTest {
  using TokenHelper for address;
  using ArraysHelper for *;

  address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
  address internal constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
  address internal constant AAVE_V3_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;

  string internal constant FL_ADAPTER_ARTIFACT =
    'lib/ks-zap-aggregation-public-sc/out/FlashLoanAdapter.sol/FlashLoanAdapter.json';

  uint256 internal constant SOURCE_AAVE_V3 = 0;
  uint256 internal constant SOURCE_MORPHO_BLUE = 2;

  uint256 internal constant START_HF = 1.05e18;
  uint256 internal constant TRIGGER_HF = 1.1e18;
  uint256 internal constant MIN_HF = 1.15e18;
  uint256 internal constant MAX_HF = 1.6e18;
  uint256 internal constant FEE_RATE = 1000; // 0.1%
  uint256 internal constant MAX_FEE_RATE = 5000;
  uint256 internal constant MAX_SLIPPAGE = 10_000; // 1%
  uint24 internal constant PARTNER_FEE = 300_000; // 30% of the fee
  uint256 internal constant RATE_DENOMINATOR = 1e6;

  /// @dev One run of the hook: the intent of the user and the action of the operator
  struct Scenario {
    uint256 flashAmount;
    uint256 flashSource;
    uint256 flashPremium;
    uint256 triggerHF;
    uint256 minHF;
    uint256 maxHF;
    uint256 maxCollateralWithdraw;
    uint256 feeRate;
    uint256 maxFeeRate;
    uint256 maxSlippage;
    uint256 swapOut;
    address swapTarget;
    address extraActionContract;
    address fakeLender; // when set: Morpho source naming this lender and callback caller
    address leftoverRecipient;
    bytes swapData; // when non-empty: replaces the swap data of the default swap
    FeeConfig[][] partnerFeeConfigs;
  }

  struct Before {
    uint256 debt;
    uint256 collateral;
    uint256 hf;
    uint256 recipientX;
    uint256 recipientD;
    uint256 protocolX;
    uint256 partnerX;
  }

  address internal flAdapter;
  address internal hook;
  address internal victim;

  /// @dev The debt token that the hook holds before the run
  uint256 internal hookDebtSeed;

  function _selectFork() public virtual override {
    vm.createSelectFork('mainnet', _forkBlock());
  }

  function setUp() public virtual override {
    super.setUp();

    victim = makeAddr('victim');

    address predictedHook = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
    flAdapter = deployCode(FL_ADAPTER_ARTIFACT, abi.encode(WETH, predictedHook));
    hook = _deployHook(flAdapter);
    assertEq(hook, predictedHook, 'hook address');
  }

  // ---------------------------------------------------------------------------------------------
  // Abstract protocol specifics
  // ---------------------------------------------------------------------------------------------

  /// @dev The mainnet block of the fork
  function _forkBlock() internal view virtual returns (uint256);

  /// @dev Deploys the hook of the protocol with `flAdapter`, admin `admin`, guardian `guardian`
  /// and the router as the only router
  function _deployHook(address flAdapter_) internal virtual returns (address);

  /// @dev The name of the protocol in the gas snapshot entries
  function _protocolName() internal pure virtual returns (string memory);

  function _collateralToken() internal view virtual returns (address);

  function _debtToken() internal view virtual returns (address);

  /// @dev Opens a position of `user` with a health factor near `targetHF`
  function _openPosition(address user, uint256 targetHF) internal virtual;

  /// @dev Grants the hook the authority on the position of `user`
  function _grantAuthority(address user) internal virtual;

  /// @dev The encoded `<Protocol>DeleverageIntentData` of the intent, with `params` and the
  /// position of the protocol
  function _encodeIntentData(IKSDeleverageHook.DeleverageParams memory params)
    internal
    view
    virtual
    returns (bytes memory);

  /// @dev The revert data of the execution when the user has not granted the hook
  function _missingGrantRevertData() internal view virtual returns (bytes memory);

  /// @dev The amount of debt token that `collateralAmount` is worth at the oracle of the hook
  function _oracleQuote(uint256 collateralAmount) internal view virtual returns (uint256);

  /// @dev The health factor of `user`, normalized to WAD
  function _healthFactor(address user) internal view virtual returns (uint256);

  function _debtOf(address user) internal view virtual returns (uint256);

  function _collateralOf(address user) internal view virtual returns (uint256);

  /// @dev The topic0 of the per-hook event
  function _eventTopic() internal view virtual returns (bytes32);

  /// @dev Decodes the per-hook event, and asserts its protocol specific fields
  function _decodeEvent(Vm.Log memory log)
    internal
    view
    virtual
    returns (bytes32 intentHash, address user, IKSDeleverageHook.DeleverageResult memory r);

  // ---------------------------------------------------------------------------------------------
  // Position
  // ---------------------------------------------------------------------------------------------

  function _openAndGrant(address user) internal {
    _openPosition(user, START_HF);
    _grantAuthority(user);
  }

  // ---------------------------------------------------------------------------------------------
  // Flash loan sources
  // ---------------------------------------------------------------------------------------------

  /// @dev Morpho Blue flash loan of `amount` of `token`; the adapter approves Morpho to pull.
  /// Morpho charges no premium.
  function _morphoSource(address token, uint256 amount)
    internal
    pure
    returns (uint256 source, address callbackCaller, bytes memory params, uint256 premium)
  {
    source = SOURCE_MORPHO_BLUE;
    callbackCaller = MORPHO_BLUE;
    params = abi.encode(MORPHO_BLUE, zapToBoolAddress(true, token), amount);
    premium = 0;
  }

  /// @dev Aave V3 flash loan of `amount` of `token`; the premium is owed on top
  function _aaveSource(address token, uint256 amount)
    internal
    view
    returns (uint256 source, address callbackCaller, bytes memory params, uint256 premium)
  {
    source = SOURCE_AAVE_V3;
    callbackCaller = AAVE_V3_POOL;
    ZapBoolAddress[] memory infos = new ZapBoolAddress[](1);
    infos[0] = zapToBoolAddress(true, token);
    params = abi.encode(AAVE_V3_POOL, infos, [amount].toMemoryArray());
    premium = Math.mulDiv(
      amount, IPool(AAVE_V3_POOL).FLASHLOAN_PREMIUM_TOTAL(), 10_000, Math.Rounding.Ceil
    );
  }

  function _flashSource(uint256 source, address token, uint256 amount)
    internal
    view
    returns (address callbackCaller, bytes memory params, uint256 premium)
  {
    if (source == SOURCE_MORPHO_BLUE) {
      (, callbackCaller, params, premium) = _morphoSource(token, amount);
    } else {
      (, callbackCaller, params, premium) = _aaveSource(token, amount);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Scenario building
  // ---------------------------------------------------------------------------------------------

  function _defaultFeeConfigs() internal view returns (FeeConfig[][] memory configs) {
    configs = new FeeConfig[][](1);
    configs[0] = new FeeConfig[](1);
    configs[0][0] = _buildFeeConfig(PARTNER_FEE, partnerRecipient, false);
  }

  /// @dev Flash loan of 30% of the collateral of the main address from Morpho Blue; the swap
  /// target pays the oracle quote of the amount owed. Needs an open position.
  function _defaultScenario() internal view returns (Scenario memory s) {
    s.flashAmount = _collateralOf(mainAddress) * 30 / 100 / 1e4 * 1e4;
    s.triggerHF = TRIGGER_HF;
    s.minHF = MIN_HF;
    s.maxHF = MAX_HF;
    s.maxCollateralWithdraw = _collateralOf(mainAddress) / 2;
    s.feeRate = FEE_RATE;
    s.maxFeeRate = MAX_FEE_RATE;
    s.maxSlippage = MAX_SLIPPAGE;
    s.swapTarget = address(mockDex);
    s.leftoverRecipient = recipient;
    s.partnerFeeConfigs = _defaultFeeConfigs();
    _setSource(s, SOURCE_MORPHO_BLUE);
  }

  /// @dev Switches the flash loan source and the swap output that follows from its premium
  function _setSource(Scenario memory s, uint256 source) internal view {
    (,, uint256 premium) = _flashSource(source, _collateralToken(), s.flashAmount);
    s.flashSource = source;
    s.flashPremium = premium;
    s.swapOut = _oracleQuote(s.flashAmount + premium);
  }

  function _buildIntent(Scenario memory s) internal view returns (IntentData memory it) {
    it.coreData.mainAddress = mainAddress;
    it.coreData.signatureVerifier = address(0);
    it.coreData.delegatedKey = delegatedPublicKey;

    uint256 n = s.extraActionContract == address(0) ? 2 : 3;
    it.coreData.actionContracts = new address[](n);
    it.coreData.actionSelectors = new bytes4[](n);
    it.coreData.actionContracts[0] = address(mockActionContract);
    it.coreData.actionSelectors[0] = MockActionContract.execute.selector;
    it.coreData.actionContracts[1] = address(mockDex);
    it.coreData.actionSelectors[1] = MockDex.execute.selector;
    if (n == 3) {
      it.coreData.actionContracts[2] = s.extraActionContract;
      it.coreData.actionSelectors[2] = MockDex.execute.selector;
    }

    it.coreData.hook = hook;
    it.coreData.hookIntentData = _encodeIntentData(
      IKSDeleverageHook.DeleverageParams({
        recipient: s.leftoverRecipient,
        triggerHF: s.triggerHF,
        minHF: s.minHF,
        maxHF: s.maxHF,
        maxCollateralWithdraw: s.maxCollateralWithdraw,
        maxFeeRate: s.maxFeeRate,
        maxSlippage: s.maxSlippage
      })
    );
  }

  function _buildAction(Scenario memory s) internal view returns (ActionData memory a) {
    (address callbackCaller, bytes memory params,) =
      _flashSource(s.flashSource, _collateralToken(), s.flashAmount);
    if (s.fakeLender != address(0)) {
      callbackCaller = s.fakeLender;
      params = abi.encode(s.fakeLender, zapToBoolAddress(true, _collateralToken()), s.flashAmount);
    }

    bytes memory swapData = s.swapData.length != 0
      ? s.swapData
      : abi.encodeCall(
        MockDex.execute, (abi.encode(_collateralToken(), _debtToken(), hook, s.flashAmount))
      );

    a.feeInfo.protocolRecipient = protocolRecipient;
    a.feeInfo.partnerFeeConfigs = s.partnerFeeConfigs;
    a.actionSelectorId = 0;
    a.actionCalldata = abi.encode(bytes(''));
    a.hookActionData = abi.encode(
      IKSDeleverageHook.DeleverageActionData({
        feeRate: s.feeRate,
        flashLoanSource: s.flashSource,
        callbackCaller: callbackCaller,
        swapTarget: s.swapTarget,
        flashLoanParams: params,
        swapData: swapData
      })
    );
    a.deadline = block.timestamp + 1 days;
    a.nonce = 1;
  }

  /// @dev Builds the intent and the action, funds the swap target and delegates the intent
  function _prepare(Scenario memory s)
    internal
    returns (IntentData memory it, ActionData memory a)
  {
    it = _buildIntent(s);
    a = _buildAction(s);
    deal(_debtToken(), s.swapTarget, s.swapOut);
    mockDex.setAmountOut(s.swapOut);
    vm.prank(mainAddress);
    router.delegate(it);
  }

  /// @dev With a non-empty `snapshotName`, records the gas of the execution in the
  /// `DeleverageHooks` snapshot group
  function _execute(IntentData memory it, ActionData memory a, string memory snapshotName)
    internal
  {
    (address caller, bytes memory dk, bytes memory gd) = _getCallerAndSignatures(0, it, a);
    vm.prank(caller);
    router.execute(it, dk, guardian, gd, a);
    if (bytes(snapshotName).length != 0) {
      vm.snapshotGasLastCall('DeleverageHooks', string.concat(_protocolName(), '_', snapshotName));
    }
  }

  /// @dev Runs `s` and expects the revert `err`; with `isPartial`, only its selector is compared
  function _expectFail(Scenario memory s, bytes memory err, bool isPartial) internal {
    (IntentData memory it, ActionData memory a) = _prepare(s);
    (address caller, bytes memory dk, bytes memory gd) = _getCallerAndSignatures(0, it, a);
    if (isPartial) {
      vm.expectPartialRevert(bytes4(err));
    } else {
      vm.expectRevert(err);
    }
    vm.prank(caller);
    router.execute(it, dk, guardian, gd, a);
  }

  function _expectFail(Scenario memory s, bytes4 selector) internal {
    _expectFail(s, abi.encodePacked(selector), true);
  }

  // ---------------------------------------------------------------------------------------------
  // Success run with all the assertions
  // ---------------------------------------------------------------------------------------------

  function _snapshot() internal view returns (Before memory b) {
    address x = _collateralToken();
    address d = _debtToken();
    b.debt = _debtOf(mainAddress);
    b.collateral = _collateralOf(mainAddress);
    b.hf = _healthFactor(mainAddress);
    b.recipientX = x.balanceOf(recipient);
    b.recipientD = d.balanceOf(recipient);
    b.protocolX = x.balanceOf(protocolRecipient);
    b.partnerX = x.balanceOf(partnerRecipient);
  }

  function _runSuccess(Scenario memory s)
    internal
    returns (IKSDeleverageHook.DeleverageResult memory r)
  {
    return _runSuccess(s, '');
  }

  function _runSuccess(Scenario memory s, string memory snapshotName)
    internal
    returns (IKSDeleverageHook.DeleverageResult memory r)
  {
    (IntentData memory it, ActionData memory a) = _prepare(s);
    bytes32 intentHash = router.hashTypedIntentData(it);
    Before memory b = _snapshot();

    vm.recordLogs();
    _execute(it, a, snapshotName);
    Vm.Log[] memory logs = vm.getRecordedLogs();

    uint256 found;
    bytes32 topic = _eventTopic();
    for (uint256 i; i < logs.length; ++i) {
      if (logs[i].emitter == hook && logs[i].topics[0] == topic) {
        bytes32 hashInEvent;
        address userInEvent;
        (hashInEvent, userInEvent, r) = _decodeEvent(logs[i]);
        assertEq(hashInEvent, intentHash, 'event intentHash');
        assertEq(userInEvent, mainAddress, 'event mainAddress');
        ++found;
      }
    }
    assertEq(found, 1, 'one event');

    _assertSuccess(s, b, r);
  }

  function _assertSuccess(
    Scenario memory s,
    Before memory b,
    IKSDeleverageHook.DeleverageResult memory r
  ) internal view {
    address x = _collateralToken();
    address d = _debtToken();

    uint256 owed = s.flashAmount + s.flashPremium;
    uint256 fee = owed * s.feeRate / RATE_DENOMINATOR;
    uint256 withdraw = owed + fee;
    uint256 leftoverD = s.swapOut > b.debt ? s.swapOut - b.debt : 0;
    uint256 hfAfter = _healthFactor(mainAddress);

    // event fields
    assertEq(r.flashLoanOwed, owed, 'event flashLoanOwed');
    assertEq(r.swapAmountIn, s.flashAmount, 'event swapAmountIn');
    // The seed of the hook counts as swap output, as the hook reads its own balance.
    assertEq(r.swapAmountOut, s.swapOut + hookDebtSeed, 'event swapAmountOut');
    assertApproxEqAbs(r.debtRepaid, s.swapOut - leftoverD, 2, 'event debtRepaid');
    assertEq(r.collateralWithdrawn, withdraw, 'event collateralWithdrawn');
    assertEq(r.fee, fee, 'event fee');
    assertEq(r.hfBefore, b.hf, 'event hfBefore');
    assertEq(r.hfAfter, hfAfter, 'event hfAfter');

    // position
    assertLt(b.hf, s.triggerHF, 'hf before below trigger');
    assertGe(hfAfter, s.minHF, 'hf after >= min');
    assertLe(hfAfter, s.maxHF, 'hf after <= max');
    assertGt(hfAfter, b.hf, 'hf improved');
    assertApproxEqAbs(
      _debtOf(mainAddress), b.debt - (s.swapOut - leftoverD), 2, 'debt decreased by repaid'
    );
    assertApproxEqAbs(
      _collateralOf(mainAddress), b.collateral - withdraw, 2, 'collateral decreased by withdrawn'
    );

    // fee split: the partner gets PARTNER_FEE of the fee, the protocol the rest
    uint256 partnerFee = s.partnerFeeConfigs.length == 1 ? fee * PARTNER_FEE / RATE_DENOMINATOR : 0;
    assertEq(x.balanceOf(partnerRecipient) - b.partnerX, partnerFee, 'partner fee');
    assertEq(x.balanceOf(protocolRecipient) - b.protocolX, fee - partnerFee, 'protocol fee');

    // leftovers
    assertEq(x.balanceOf(s.leftoverRecipient) - b.recipientX, 0, 'leftover X');
    assertApproxEqAbs(d.balanceOf(s.leftoverRecipient) - b.recipientD, leftoverD, 2, 'leftover D');

    // nothing is stuck
    assertEq(x.balanceOf(hook), 0, 'hook X');
    assertLe(d.balanceOf(hook), 1, 'hook D');
    assertEq(x.balanceOf(flAdapter), 0, 'adapter X');
    assertEq(d.balanceOf(flAdapter), 0, 'adapter D');
    assertEq(x.balanceOf(address(router)), 0, 'router X');
    assertEq(IERC20(x).allowance(flAdapter, s.swapTarget), 0, 'adapter allowance to swap target');
    assertFalse(router.hasRole(ACTION_CONTRACT_ROLE, hook), 'hook is no action contract');
  }
}

/// @notice The scenarios that every protocol test inherits
abstract contract DeleverageSharedTests is DeleverageBaseTest {
  // ------------------------------ success ------------------------------

  function _testMorphoFlashLoanSuccess() internal {
    _openAndGrant(mainAddress);
    _runSuccess(_defaultScenario(), 'morphoSource');
  }

  /// @dev The hook already holds 1 wei of the debt token, as after an earlier run
  function _testMorphoFlashLoanWarmSuccess() internal {
    _openAndGrant(mainAddress);
    hookDebtSeed = 1;
    deal(_debtToken(), hook, hookDebtSeed);
    _runSuccess(_defaultScenario(), 'morphoSource_warm');
  }

  function _testAaveV3FlashLoanSuccess() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    _setSource(s, SOURCE_AAVE_V3);
    assertGt(s.flashPremium, 0, 'premium');
    IKSDeleverageHook.DeleverageResult memory r = _runSuccess(s, 'aaveSource');
    assertEq(r.flashLoanOwed, s.flashAmount + s.flashPremium, 'owed includes premium');
  }

  function _testZeroFeeWithoutPartnerConfigSuccess() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.feeRate = 0;
    s.partnerFeeConfigs = new FeeConfig[][](0);
    _runSuccess(s);
  }

  /// @dev The swap pays more than the debt: the debt is repaid in full, the rest goes to
  /// `recipient`
  function _testOverpaymentGoesToRecipientSuccess() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    uint256 debt = _debtOf(mainAddress);
    s.swapOut = debt + debt / 100;
    s.maxHF = type(uint256).max;
    _runSuccess(s);
    assertEq(_debtOf(mainAddress), 0, 'debt cleared');
  }

  /// @dev The swap target is not in `actionContracts`: only the router action contract is listed
  function _testUnlistedSwapTargetSuccess() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    MockDex unlistedDex = new MockDex();
    unlistedDex.setAmountOut(s.swapOut);
    s.swapTarget = address(unlistedDex);
    _runSuccess(s);
  }

  // ------------------------------ reverts ------------------------------

  function _testRevert_HealthFactorNotTriggered() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    uint256 hf = _healthFactor(mainAddress);
    s.triggerHF = hf;
    s.minHF = hf;
    _expectFail(
      s, abi.encodeWithSelector(IKSDeleverageHook.HealthFactorNotTriggered.selector, hf, hf), false
    );
  }

  function _testRevert_HealthFactorOutOfRange_TooHigh() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.minHF = TRIGGER_HF;
    s.maxHF = TRIGGER_HF + 0.01e18;
    _expectFail(s, IKSDeleverageHook.HealthFactorOutOfRange.selector);
  }

  function _testRevert_HealthFactorOutOfRange_TooLow() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.minHF = 1.5e18;
    s.maxHF = 1.6e18;
    _expectFail(s, IKSDeleverageHook.HealthFactorOutOfRange.selector);
  }

  function _testRevert_InvalidHFRange() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.triggerHF = MIN_HF + 1;
    _expectFail(s, abi.encodeWithSelector(IKSDeleverageHook.InvalidHFRange.selector), false);

    s = _defaultScenario();
    s.minHF = MAX_HF + 1;
    _expectFail(s, abi.encodeWithSelector(IKSDeleverageHook.InvalidHFRange.selector), false);
  }

  function _testRevert_FeeRateTooHigh() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.feeRate = MAX_FEE_RATE + 1;
    _expectFail(
      s,
      abi.encodeWithSelector(
        IKSDeleverageHook.FeeRateTooHigh.selector, MAX_FEE_RATE + 1, MAX_FEE_RATE
      ),
      false
    );
  }

  function _testRevert_InvalidMaxSlippage() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.maxSlippage = RATE_DENOMINATOR;
    _expectFail(s, abi.encodeWithSelector(IKSDeleverageHook.InvalidMaxSlippage.selector), false);
  }

  function _testRevert_InvalidRecipient() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.leftoverRecipient = address(0);
    _expectFail(s, abi.encodeWithSelector(IKSDeleverageHook.InvalidRecipient.selector), false);
  }

  function _testRevert_SwapOutputTooLow() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    uint256 minOut = Math.mulDiv(
      _oracleQuote(s.flashAmount + s.flashPremium),
      RATE_DENOMINATOR - s.maxSlippage,
      RATE_DENOMINATOR
    );
    s.swapOut = minOut - 1;
    _expectFail(
      s,
      abi.encodeWithSelector(IKSDeleverageHook.SwapOutputTooLow.selector, minOut - 1, minOut),
      false
    );
  }

  function _testRevert_WithdrawExceedsMax() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    uint256 owed = s.flashAmount + s.flashPremium;
    uint256 withdraw = owed + owed * s.feeRate / RATE_DENOMINATOR;
    s.maxCollateralWithdraw = withdraw - 1;
    _expectFail(
      s,
      abi.encodeWithSelector(IKSDeleverageHook.WithdrawExceedsMax.selector, withdraw, withdraw - 1),
      false
    );
  }

  function _testRevert_MissingUserGrant() internal {
    _openPosition(mainAddress, START_HF);
    Scenario memory s = _defaultScenario();
    (IntentData memory it, ActionData memory a) = _prepare(s);
    (address caller, bytes memory dk, bytes memory gd) = _getCallerAndSignatures(0, it, a);
    vm.expectRevert(_missingGrantRevertData());
    vm.prank(caller);
    router.execute(it, dk, guardian, gd, a);
  }

  function _testRevert_MismatchedArrayLengths_EmptyPartnerConfigs() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.partnerFeeConfigs = new FeeConfig[][](0);
    _expectFail(s, abi.encodeWithSelector(ICommon.MismatchedArrayLengths.selector), false);
  }

  function _testRevert_MismatchedArrayLengths_TooManyPartnerConfigs() internal {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.partnerFeeConfigs = new FeeConfig[][](2);
    s.partnerFeeConfigs[0] = _defaultFeeConfigs()[0];
    s.partnerFeeConfigs[1] = _defaultFeeConfigs()[0];
    _expectFail(s, abi.encodeWithSelector(ICommon.MismatchedArrayLengths.selector), false);
  }

  function _testRevert_EnforcedPause() internal {
    _openAndGrant(mainAddress);
    vm.prank(guardian);
    ManagementPausable(hook).pause();
    _expectFail(_defaultScenario(), abi.encodeWithSelector(Pausable.EnforcedPause.selector), false);
  }
}
