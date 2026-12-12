// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {
    IKlerosCoreForOptimisticAdapter,
    KlerosOptimisticArbitratorAdapter
} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";

/// @notice Deploy a content challenge stack against an existing token and Core.
contract DeployContentChallengeLayer is Script {
    error ZeroRoleAddress();
    error MissingTokenOrCoreContract();
    error FinalityDelayTooLarge();
    error InvalidResponseDuration();
    error ZeroFundingTarget();
    error ZeroDisputeParameter();

    function run()
        external
        returns (
            KlerosOptimisticArbitratorAdapter arbitrator,
            StakeRegistry registry,
            ContentChallengeManager manager,
            HoneyApproveAndCallAdapter adapter
        )
    {
        address deployer = vm.envAddress("DEPLOYER");
        address registryOwner = vm.envAddress("STAKE_REGISTRY_OWNER");
        address managerOwner = vm.envAddress("CONTENT_CHALLENGE_OWNER");
        address arbitratorOwner = vm.envAddress("CONTENT_CHALLENGE_ARBITRATOR_OWNER");
        address treasury = vm.envAddress("CONTENT_CHALLENGE_TREASURY");
        if (
            deployer == address(0) || registryOwner == address(0) || managerOwner == address(0)
                || arbitratorOwner == address(0) || treasury == address(0)
        ) revert ZeroRoleAddress();

        IERC20 token = IERC20(vm.envAddress("STAKE_TOKEN"));
        IKlerosCoreForOptimisticAdapter core = IKlerosCoreForOptimisticAdapter(vm.envAddress("KLEROS_CORE"));
        if (address(token).code.length == 0 || address(core).code.length == 0) revert MissingTokenOrCoreContract();

        uint256 disputePolicy = vm.envUint("AUTOMATION_COURT_ID");
        uint256 keepers = vm.envUint("CONTENT_CHALLENGE_JURORS");
        uint256 kit = vm.envUint("DISPUTE_KIT_CLASSIC_ID");
        if (disputePolicy == 0 || keepers == 0 || kit == 0) revert ZeroDisputeParameter();
        bytes memory extraData = abi.encode(disputePolicy, keepers, kit);
        uint256 finalityDelay = vm.envUint("CONTENT_CHALLENGE_FINALITY_DELAY");
        uint256 responseDuration = vm.envUint("CONTENT_CHALLENGE_RESPONSE_DURATION");
        uint256 fundingTarget = vm.envUint("CONTENT_CHALLENGE_SIDE_FUNDING_TARGET");
        if (finalityDelay > type(uint64).max) revert FinalityDelayTooLarge();
        if (responseDuration == 0 || responseDuration > type(uint64).max) revert InvalidResponseDuration();
        if (fundingTarget == 0) revert ZeroFundingTarget();

        vm.startBroadcast(deployer);
        arbitrator = new KlerosOptimisticArbitratorAdapter(core, token, extraData, uint64(finalityDelay), deployer);
        registry = new StakeRegistry(token, deployer);
        manager = new ContentChallengeManager(
            registry, arbitrator, treasury, fundingTarget, uint64(responseDuration), deployer
        );
        adapter = new HoneyApproveAndCallAdapter(token, registry, manager);
        arbitrator.setDisputeRequester(address(manager), true);
        registry.setDepositor(address(adapter), true);
        registry.setManager(StakeContext.CONTENT_CHALLENGE, address(manager));
        manager.setIntentExecutor(address(adapter), true);
        registry.transferOwnership(registryOwner);
        manager.transferOwnership(managerOwner);
        arbitrator.transferOwnership(arbitratorOwner);
        vm.stopBroadcast();
    }
}
