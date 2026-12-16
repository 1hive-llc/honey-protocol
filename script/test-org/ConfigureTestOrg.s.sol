// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {BuildDisputesCutover} from "../cutover/BuildDisputesCutover.s.sol";
import {DisputesReadiness} from "../cutover/DisputesReadiness.sol";
import {KlerosCore} from "../../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {IdentityRegistryEligibility} from "../../src/court/IdentityRegistryEligibility.sol";
import {KlerosOptimisticArbitratorAdapter} from "../../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {StakeContext} from "../../src/staking/StakeContext.sol";
import {StakeRegistry} from "../../src/staking/StakeRegistry.sol";

interface ITestOrgOwned {
    function owner() external view returns (address);
}

/// @notice Builds the CallsScript the test org's Agent forwards for each configuration step, so the test org
/// needs no setup votes. Decision Voting governs the Agent afterwards.
/// TEST_ORG_STEP=setup: policies, token, randomness, self-serve Keeper identity, then staking opens.
/// TEST_ORG_STEP=switch: the production switch actions (readiness, intake, Agreement setting).
contract ConfigureTestOrg is BuildDisputesCutover {
    function configure() external view returns (bytes memory script) {
        Config memory config = readConfig(vm.envString("DISPUTES_CONFIG"));
        Deployment memory d = abi.decode(vm.parseJson(vm.readFile(vm.envString("DISPUTES_ADDRESSES"))), (Deployment));
        string memory readiness = vm.readFile(vm.envString("CUTOVER_READINESS_CONFIG"));
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(
            vm.parseJsonAddressArray(readiness, ".keepers"),
            vm.parseJsonUint(readiness, ".minimumKeepers"),
            vm.parseJsonUint(readiness, ".minimumStake")
        );
        _require(config.identity.useOptimisticIdentityRegistry, "D2: Keeper identity must be self-serve");
        _require(
            d.optimisticIdentityRegistry != address(0)
                && address(IdentityRegistryEligibility(d.eligibility).identityRegistry()) == d.optimisticIdentityRegistry,
            "D2: eligibility must read the self-serve identity registry"
        );
        _require(config.dao == config.guardian && config.dao.code.length != 0, "Agent owns and guards Disputes");
        _require(ITestOrgOwned(d.core).owner() == config.dao, "Agent owns Disputes");

        Action[] memory actions;
        bytes32 step = keccak256(bytes(vm.envString("TEST_ORG_STEP")));
        if (step == keccak256("setup")) {
            actions = _testOrgSetup(config, d);
        } else if (step == keccak256("switch")) {
            KlerosCore core = KlerosCore(payable(d.core));
            DisputesReadiness(d.readinessGuard).requireReady(core, SortitionModule(d.sortition), d.weighting, policy);
            actions = _switchActions(config, d, policy, false);
        } else {
            revert CutoverCheckFailed("Choose TEST_ORG_STEP=setup or switch");
        }

        script = abi.encodePacked(bytes4(0x00000001));
        for (uint256 i; i < actions.length; ++i) {
            console2.log(i + 1, actions[i].description, actions[i].target);
            script = bytes.concat(
                script, abi.encodePacked(actions[i].target, uint32(actions[i].data.length), actions[i].data)
            );
        }
        console2.log("EVMScript");
        console2.logBytes(script);
        console2.log("EVMScript hash");
        console2.logBytes32(keccak256(script));
    }

    function _testOrgSetup(Config memory config, Deployment memory d) private pure returns (Action[] memory actions) {
        Action[] memory shared = _configureActions(config, d);
        actions = new Action[](shared.length + 3);
        for (uint256 i; i < shared.length; ++i) {
            actions[i] = shared[i];
        }
        uint256 n = shared.length;
        actions[n] = Action(
            d.stakeRegistry,
            abi.encodeCall(StakeRegistry.setManager, (StakeContext.IDENTITY_BOND, d.optimisticIdentityRegistry)),
            "Let the self-serve identity registry hold application bonds"
        );
        actions[n + 1] = Action(
            d.optimisticAdapter,
            abi.encodeCall(KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.optimisticIdentityRegistry, true)),
            "Let identity challenges open Disputes"
        );
        actions[n + 2] = Action(d.core, abi.encodeCall(KlerosCore.unpause, ()), "Enable staking in Disputes");
    }

    function _require(bool ok, string memory check) private pure {
        if (!ok) revert CutoverCheckFailed(check);
    }
}
