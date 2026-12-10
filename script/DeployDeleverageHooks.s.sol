// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.0;

import './BaseDeploy.s.sol';

/**
 * @notice Deploys the deleverage hooks, each with its own FlashLoanAdapter, and KSNoOpAction
 * @dev Usage:
 *   cd lib/ks-zap-aggregation-public-sc && forge build src/adapters/flashloan/FlashLoanAdapter.sol
 *   forge script script/DeployDeleverageHooks.s.sol --sig "deploy(string[],string[])" \
 *     "[56,8453]" "[KSDeleverageAaveV3Hook,KSDeleverageAaveV4Hook,KSDeleverageMorphoHook,KSNoOpAction]" \
 *     --account <deployer> --broadcast
 *   Hooks must never get ACTION_CONTRACT_ROLE on the router, so they are not listed in
 *   action-contracts.json. Only KSNoOpAction is whitelisted, with UpdateWhitelistActions.
 */
contract DeployDeleverageHooks is BaseDeployScript {
  string constant FLASH_LOAN_ADAPTER_ARTIFACT =
    'lib/ks-zap-aggregation-public-sc/out/FlashLoanAdapter.sol/FlashLoanAdapter.json';

  constructor() BaseDeployScript('261028', 'hooks/', 'hook-configs.json') {}

  /// @notice Deploys `names` on every chain in `chainIds`
  /// @param chainIds The chain ids or RPC aliases to deploy on
  /// @param names Names from KSDeleverageAaveV3Hook, KSDeleverageAaveV4Hook,
  /// KSDeleverageMorphoHook and KSNoOpAction
  function deploy(string[] memory chainIds, string[] memory names) external multiChain(chainIds) {
    for (uint256 i = 0; i < names.length; i++) {
      bytes32 nameHash = keccak256(bytes(names[i]));

      if (nameHash == keccak256('KSNoOpAction')) {
        _deployNoOpAction();
      } else if (nameHash == keccak256('KSDeleverageAaveV3Hook')) {
        _deployHookWithFlashLoanAdapter(names[i], 'deleverage-aave-v3');
      } else if (nameHash == keccak256('KSDeleverageAaveV4Hook')) {
        _deployHookWithFlashLoanAdapter(names[i], 'deleverage-aave-v4');
      } else if (nameHash == keccak256('KSDeleverageMorphoHook')) {
        _deployHookWithFlashLoanAdapter(names[i], 'deleverage-morpho');
      } else {
        revert(string.concat('Unsupported contract: ', names[i]));
      }
    }
  }

  function _deployNoOpAction() internal {
    (address deployed, bool success) = _createXDeploy(
      keccak256(abi.encodePacked(string.concat('KSNoOpAction_', salt))), vm.getCode('KSNoOpAction')
    );
    _writeAddress('noop-action', deployed);
    _log('KSNoOpAction', deployed, success);
  }

  /// @dev The hook and its adapter reference each other, so both addresses are predicted first.
  /// @param name The hook contract name
  /// @param exportPrefix The file name prefix of the exported addresses, relative to `hooks/`
  function _deployHookWithFlashLoanAdapter(string memory name, string memory exportPrefix)
    internal
  {
    if (!vm.exists(FLASH_LOAN_ADAPTER_ARTIFACT)) {
      revert(
        'FlashLoanAdapter artifact missing: run `cd lib/ks-zap-aggregation-public-sc && forge build src/adapters/flashloan/FlashLoanAdapter.sol`'
      );
    }

    bytes32 hookSalt = keccak256(abi.encodePacked(string.concat(name, '_', salt)));
    bytes32 adapterSalt =
      keccak256(abi.encodePacked(string.concat(name, 'FlashLoanAdapter_', salt)));
    address predictedHook = _predictCreateX(hookSalt);
    address predictedAdapter = _predictCreateX(adapterSalt);

    (address adapter, bool adapterDeployed) = _createXDeploy(
      adapterSalt,
      abi.encodePacked(
        vm.getCode(FLASH_LOAN_ADAPTER_ARTIFACT), abi.encode(_readAddress('weth'), predictedHook)
      )
    );
    require(adapter == predictedAdapter, 'FlashLoanAdapter address mismatch');

    address[] memory routers = new address[](1);
    routers[0] = _readAddress('router');
    (address hook, bool hookDeployed) = _createXDeploy(
      hookSalt,
      abi.encodePacked(
        vm.getCode(name),
        abi.encode(
          _readAddress('router-admin'), _readAddressArray('router-guardians'), routers, adapter
        )
      )
    );
    require(hook == predictedHook, 'Hook address mismatch');

    _writeAddress(string.concat(configDir, exportPrefix, '-hook'), hook);
    _writeAddress(string.concat(configDir, exportPrefix, '-flash-loan-adapter'), adapter);
    _log(name, hook, hookDeployed);
    _log(string.concat(name, 'FlashLoanAdapter'), adapter, adapterDeployed);
  }

  function _log(string memory name, address deployed, bool success) internal view {
    if (success) {
      console.log('Deployed %s at %s on chain %s', name, deployed, block.chainid);
    } else {
      console.log('Skipped %s, already at %s on chain %s', name, deployed, block.chainid);
    }
  }
}
