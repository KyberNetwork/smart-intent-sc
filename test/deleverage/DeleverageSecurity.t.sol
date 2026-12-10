// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import './DeleverageAaveV3.t.sol';
import {IKSDeleverageHook} from 'src/interfaces/hooks/IKSDeleverageHook.sol';
import {IKSDeleverageAaveV3Hook} from 'src/interfaces/hooks/deleverage/IKSDeleverageAaveV3Hook.sol';

import {MockFakeMorphoLender} from 'test/mocks/MockFakeMorphoLender.sol';
import {MockMaliciousSwapTarget} from 'test/mocks/MockMaliciousSwapTarget.sol';

import {BaseStatefulHook} from 'src/hooks/base/BaseStatefulHook.sol';
import {IKSSmartIntentHook} from 'src/interfaces/hooks/IKSSmartIntentHook.sol';

import {
  IFlashLoanReceiver
} from 'ks-zap-aggregation-public-sc/src/interfaces/adapters/flashloan/IFlashLoanReceiver.sol';

import {
  IFlashLoanAdapter
} from 'ks-zap-aggregation-public-sc/src/interfaces/adapters/flashloan/IFlashLoanAdapter.sol';

contract DeleverageSecurityTest is DeleverageAaveV3Setup {
  /// @dev Error of the Aave v3 pool, raised when the withdraw burns no aToken
  error InvalidAmount();

  address attacker = makeAddr('attacker');

  struct VictimState {
    uint256 debt;
    uint256 collateral;
    uint256 hf;
    uint256 allowance;
  }

  function setUp() public override {
    super.setUp();
    _openAndGrant(victim);
  }

  function _victimState() internal view returns (VictimState memory v) {
    v.debt = _debtOf(victim);
    v.collateral = _collateralOf(victim);
    v.hf = _healthFactor(victim);
    v.allowance = IERC20(pool.getReserveAToken(WETH)).allowance(victim, hook);
  }

  function _assertVictimUnchanged(VictimState memory before) internal view {
    VictimState memory afterState = _victimState();
    assertEq(afterState.debt, before.debt, 'victim debt');
    assertEq(afterState.collateral, before.collateral, 'victim collateral');
    assertEq(afterState.hf, before.hf, 'victim hf');
    assertEq(afterState.allowance, before.allowance, 'victim grant');
  }

  /// @dev The callback that would withdraw the collateral of the victim to the attacker
  function _victimCallback() internal view returns (bytes memory) {
    return abi.encode(
      IKSDeleverageAaveV3Hook.AaveV3DeleverageCallback({
        common: IKSDeleverageHook.DeleverageCallback({
          intentHash: bytes32(uint256(1)),
          mainAddress: victim,
          recipient: attacker,
          swapTarget: address(mockDex),
          collateralToken: WETH,
          debtToken: USDT,
          feeRate: 0,
          maxCollateralWithdraw: type(uint256).max,
          minHF: 0,
          maxHF: type(uint256).max,
          maxSlippage: RATE_DENOMINATOR - 1,
          hfBefore: 0
        }),
        position: IKSDeleverageAaveV3Hook.AaveV3Position({
          pool: address(pool), collateralToken: WETH, debtToken: USDT
        })
      })
    );
  }

  // ------------------------------ direct calls ------------------------------

  function testRevert_RepayAndWithdrawCollateral_RandomCaller() public {
    vm.prank(randomCaller);
    vm.expectRevert(IKSDeleverageHook.InvalidCallbackData.selector);
    IKSDeleverageHook(hook).repayAndWithdrawCollateral(_victimCallback(), 1, 1);
  }

  function testRevert_RepayAndWithdrawCollateral_AdapterOutsideExecution() public {
    VictimState memory before = _victimState();
    vm.prank(flAdapter);
    vm.expectRevert(IKSDeleverageHook.InvalidCallbackData.selector);
    IKSDeleverageHook(hook).repayAndWithdrawCollateral(_victimCallback(), 1, 1);
    _assertVictimUnchanged(before);
  }

  function testRevert_ReceiveFlashLoan_Direct() public {
    address[] memory tokens = new address[](1);
    tokens[0] = WETH;
    uint256[] memory owed = new uint256[](1);
    owed[0] = 1;
    vm.expectRevert(IKSDeleverageHook.NotFlashLoanAdapter.selector);
    IFlashLoanReceiver(hook).receiveFlashLoan(tokens, owed, _victimCallback(), '');

    vm.prank(flAdapter);
    vm.expectRevert(IKSDeleverageHook.NotFlashLoanAdapter.selector);
    IFlashLoanReceiver(hook).receiveFlashLoan(tokens, owed, _victimCallback(), '');
  }

  function testRevert_AdapterExecute_NotHook() public {
    vm.prank(randomCaller);
    vm.expectRevert(
      abi.encodeWithSelector(IFlashLoanAdapter.UnauthorizedCaller.selector, randomCaller)
    );
    IFlashLoanAdapter(flAdapter).execute('', '');

    vm.prank(attacker);
    vm.expectRevert(abi.encodeWithSelector(IFlashLoanAdapter.UnauthorizedCaller.selector, attacker));
    IFlashLoanAdapter(flAdapter).execute(abi.encode(hook, _victimCallback()), '');
  }

  function testRevert_NonWhitelistedRouter() public {
    IntentData memory it;
    ActionData memory a;
    vm.prank(randomCaller);
    vm.expectRevert(
      abi.encodeWithSelector(BaseStatefulHook.NonWhitelistedRouter.selector, randomCaller)
    );
    IKSSmartIntentHook(hook).beforeExecution(bytes32(0), it, a);

    vm.prank(randomCaller);
    vm.expectRevert(
      abi.encodeWithSelector(BaseStatefulHook.NonWhitelistedRouter.selector, randomCaller)
    );
    IKSSmartIntentHook(hook).afterExecution(bytes32(0), it, '', '');
  }

  function testRevert_EnforcedPause_BeforeExecution() public {
    _openAndGrant(mainAddress);
    vm.prank(guardian);
    ManagementPausable(hook).pause();

    Scenario memory s = _defaultScenario();
    _expectFail(s, abi.encodeWithSelector(Pausable.EnforcedPause.selector), false);

    // beforeExecution called directly by the router is blocked by the pause as well
    IntentData memory it;
    ActionData memory a;
    vm.prank(address(router));
    vm.expectRevert(Pausable.EnforcedPause.selector);
    IKSSmartIntentHook(hook).beforeExecution(bytes32(0), it, a);
  }

  function testHookIsNotActionContractSuccess() public view {
    assertFalse(router.hasRole(ACTION_CONTRACT_ROLE, hook));
  }

  // ------------------------------ forged callbacks ------------------------------

  /// @dev kind 0: the swap target calls the hook; 1: calls `execute` of the adapter; 2: calls the
  /// Morpho callback of the adapter. All name the victim.
  function _attackCall(uint256 kind, uint256 amount) internal view returns (address, bytes memory) {
    bytes memory victimCb = _victimCallback();
    if (kind == 0) {
      return (
        hook,
        abi.encodeCall(IKSDeleverageHook.repayAndWithdrawCollateral, (victimCb, amount, amount))
      );
    }
    if (kind == 1) {
      return (
        flAdapter,
        abi.encodeWithSignature(
          'execute(bytes,bytes)',
          abi.encode(hook, victimCb),
          abi.encode(SOURCE_MORPHO_BLUE, MORPHO_BLUE, abi.encode(MORPHO_BLUE, uint256(0), 0), '')
        )
      );
    }
    return (
      flAdapter,
      abi.encodeWithSignature(
        'onMorphoFlashLoan(uint256,bytes)',
        amount,
        abi.encode(WETH, abi.encode(hook, victimCb, _swapData(amount)))
      )
    );
  }

  function _swapData(uint256 amount) internal view returns (bytes memory) {
    return abi.encodeCall(MockDex.execute, (abi.encode(WETH, USDT, hook, amount)));
  }

  function _attackScenario(uint256 kind, bool swallow, MockMaliciousSwapTarget evil)
    internal
    returns (Scenario memory s)
  {
    s = _defaultScenario();
    s.swapTarget = address(evil);
    s.extraActionContract = address(evil);
    (address target, bytes memory data) = _attackCall(kind, s.flashAmount);
    evil.setAmountOut(s.swapOut);
    evil.setAttack(target, data, swallow);
  }

  /// @dev The attack reverts, and the revert of the whole execution is that of the attacked call
  function _testForgedCallbackBubbles(uint256 kind, bytes memory err) internal {
    _openAndGrant(mainAddress);
    VictimState memory before = _victimState();
    MockMaliciousSwapTarget evil = new MockMaliciousSwapTarget();
    Scenario memory s = _attackScenario(kind, false, evil);
    _expectFail(s, err, false);
    _assertVictimUnchanged(before);
  }

  /// @dev The attack reverts but the swap target hides it: the run of the attacker succeeds and the
  /// victim is untouched
  function _testForgedCallbackSwallowed(uint256 kind) internal {
    _openAndGrant(mainAddress);
    VictimState memory before = _victimState();
    MockMaliciousSwapTarget evil = new MockMaliciousSwapTarget();
    Scenario memory s = _attackScenario(kind, true, evil);
    _runSuccess(s);
    assertTrue(evil.attacked(), 'attack ran');
    assertFalse(evil.attackOk(), 'attack failed');
    _assertVictimUnchanged(before);
    assertEq(IERC20(WETH).balanceOf(attacker), 0, 'attacker X');
    assertEq(IERC20(USDT).balanceOf(attacker), 0, 'attacker D');
  }

  function testRevert_ForgedCallback_SwapTargetCallsHook() public {
    _testForgedCallbackBubbles(
      0, abi.encodeWithSelector(IKSDeleverageHook.InvalidCallbackData.selector)
    );
  }

  function testForgedCallback_SwapTargetCallsHook_Swallowed() public {
    _testForgedCallbackSwallowed(0);
  }

  /// @dev The proxy callee of the adapter is the hook, so the swap target is rejected; the caller
  /// named in the error is the swap target, which `_attackScenario` deploys inside the helper
  function testRevert_ForgedCallback_SwapTargetCallsAdapterExecute() public {
    _openAndGrant(mainAddress);
    VictimState memory before = _victimState();
    MockMaliciousSwapTarget evil = new MockMaliciousSwapTarget();
    Scenario memory s = _attackScenario(1, false, evil);
    _expectFail(
      s, abi.encodeWithSelector(IFlashLoanAdapter.UnauthorizedCaller.selector, address(evil)), false
    );
    _assertVictimUnchanged(before);
  }

  function testForgedCallback_SwapTargetCallsAdapterExecute_Swallowed() public {
    _testForgedCallbackSwallowed(1);
  }

  function testRevert_ForgedCallback_SwapTargetCallsAdapterCallback() public {
    _testForgedCallbackBubbles(
      2, abi.encodeWithSelector(IFlashLoanAdapter.UnexpectedFlashLoanCallback.selector)
    );
  }

  function testForgedCallback_SwapTargetCallsAdapterCallback_Swallowed() public {
    _testForgedCallbackSwallowed(2);
  }

  // ------------------------------ swap target is the hook or adapter ------------------------------

  /// @dev The callback data that the hook builds for the run of `s`
  function _runCallback(Scenario memory s) internal view returns (bytes memory) {
    return abi.encode(
      IKSDeleverageAaveV3Hook.AaveV3DeleverageCallback({
        common: IKSDeleverageHook.DeleverageCallback({
          intentHash: router.hashTypedIntentData(_buildIntent(s)),
          mainAddress: mainAddress,
          recipient: s.leftoverRecipient,
          swapTarget: s.swapTarget,
          collateralToken: WETH,
          debtToken: USDT,
          feeRate: s.feeRate,
          maxCollateralWithdraw: s.maxCollateralWithdraw,
          minHF: s.minHF,
          maxHF: s.maxHF,
          maxSlippage: s.maxSlippage,
          hfBefore: _healthFactor(mainAddress)
        }),
        position: IKSDeleverageAaveV3Hook.AaveV3Position({
          pool: address(pool), collateralToken: WETH, debtToken: USDT
        })
      })
    );
  }

  /// @dev The swap target calls the hook with the real callback data. The adapter is the caller,
  /// so the hook accepts the data, and the Aave v3 pool reverts the withdraw of the nested call.
  function testRevert_SwapTargetIsHook() public {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.swapTarget = hook;
    s.extraActionContract = hook;
    s.swapData = abi.encodeCall(
      IKSDeleverageHook.repayAndWithdrawCollateral, (_runCallback(s), s.flashAmount, 0)
    );
    _expectFail(s, abi.encodeWithSelector(InvalidAmount.selector), false);
  }

  /// @dev The adapter rejects a call to its own `execute` from its own context
  function testRevert_SwapTargetIsFlashLoanAdapter() public {
    _openAndGrant(mainAddress);
    Scenario memory s = _defaultScenario();
    s.swapTarget = flAdapter;
    s.extraActionContract = flAdapter;
    s.swapData = abi.encodeWithSignature('execute(bytes,bytes)', '', '');
    _expectFail(
      s, abi.encodeWithSelector(IFlashLoanAdapter.UnauthorizedCaller.selector, flAdapter), false
    );
  }

  // ------------------------------ fake lender ------------------------------

  function testRevert_InvalidCallbackData_FakeLender() public {
    _openAndGrant(mainAddress);
    VictimState memory before = _victimState();

    MockFakeMorphoLender lender = new MockFakeMorphoLender();
    Scenario memory s = _defaultScenario();
    s.fakeLender = address(lender);

    deal(WETH, address(lender), s.flashAmount);
    lender.setForgedPayload(abi.encode(hook, _victimCallback(), _swapData(s.flashAmount)));

    // the payload runs the swap with the real swap target, which `_prepare` funds
    _expectFail(s, abi.encodeWithSelector(IKSDeleverageHook.InvalidCallbackData.selector), false);
    _assertVictimUnchanged(before);
  }
}
