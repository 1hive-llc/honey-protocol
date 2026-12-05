// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {IOptimisticArbitrator} from "../src/optimistic/IOptimisticArbitrator.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";

/// @notice Deploy a content challenge manager and intent adapter on an existing stake registry.
contract DeployContentChallengeManagerOnCanonicalStake is Script {
    error ZeroRoleAddress();
    error MissingContract(address dependency);
    error RegistryOwnerMismatch();
    error RegistryStakeTokenMismatch();
    error InvalidResponseDuration();
    error ZeroFundingTarget();

    function run() external returns (ContentChallengeManager manager, HoneyApproveAndCallAdapter adapter) {
        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(key);
        address registryOwner = vm.envAddress("STAKE_REGISTRY_OWNER");
        address managerOwner = vm.envAddress("CONTENT_CHALLENGE_OWNER");
        address treasury = vm.envAddress("CONTENT_CHALLENGE_TREASURY");
        if (managerOwner == address(0) || treasury == address(0)) revert ZeroRoleAddress();

        IERC20 token = IERC20(vm.envAddress("STAKE_TOKEN"));
        StakeRegistry registry = StakeRegistry(vm.envAddress("STAKE_REGISTRY"));
        IOptimisticArbitrator arbitrator = IOptimisticArbitrator(vm.envAddress("CONTENT_CHALLENGE_ARBITRATOR"));
        if (address(token).code.length == 0) revert MissingContract(address(token));
        if (address(registry).code.length == 0) revert MissingContract(address(registry));
        if (address(arbitrator).code.length == 0) revert MissingContract(address(arbitrator));
        if (registryOwner != deployer || registry.owner() != registryOwner) revert RegistryOwnerMismatch();
        if (registry.stakeToken() != token) revert RegistryStakeTokenMismatch();

        uint256 responseDuration = vm.envUint("CONTENT_CHALLENGE_RESPONSE_DURATION");
        uint256 fundingTarget = vm.envUint("CONTENT_CHALLENGE_SIDE_FUNDING_TARGET");
        if (responseDuration == 0 || responseDuration > type(uint64).max) revert InvalidResponseDuration();
        if (fundingTarget == 0) revert ZeroFundingTarget();

        vm.startBroadcast(key);
        adapter = new HoneyApproveAndCallAdapter(token, registry);
        manager = new ContentChallengeManager(
            registry, arbitrator, treasury, fundingTarget, uint64(responseDuration), deployer
        );
        registry.setManager(address(adapter), true);
        registry.setManager(address(manager), true);
        manager.setIntentExecutor(address(adapter), true);
        manager.transferOwnership(managerOwner);
        vm.stopBroadcast();
    }
}
