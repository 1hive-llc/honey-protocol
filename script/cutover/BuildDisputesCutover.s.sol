// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "../DisputesConfig.sol";
import {KlerosCore} from "../../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {KlerosAgreementAdapter} from "../../src/optimistic/KlerosAgreementAdapter.sol";

import {DisputesReadiness} from "./DisputesReadiness.sol";
import {IdentityRegistry} from "../../src/identity/IdentityRegistry.sol";

interface ICutoverKernel {
    function acl() external view returns (address);
    function hasPermission(address who, address where, bytes32 role, bytes calldata params) external view returns (bool);
}

interface ICutoverACL {
    function getPermissionManager(address where, bytes32 role) external view returns (address);
}

interface ICutoverVoting {
    function kernel() external view returns (address);
    function getAgreement() external view returns (address);
    function getEVMScriptExecutor(bytes calldata script) external view returns (address);
}

interface ICutoverAgreement {
    function kernel() external view returns (address);
    function getDisputableInfo(address app) external view returns (bool activated, uint256 collateralRequirementId);
}

interface ICutoverOwned {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function acceptOwnership() external;
}

contract BuildDisputesCutover is DisputesConfig {
    struct Legacy {
        address acl;
        address convictionVoting;
        address decisionVoting;
        address kernel;
    }

    struct Action {
        address target;
        bytes data;
        string description;
    }

    enum Phase {
        Handover,
        EnableStaking,
        SwitchAgreement
    }

    struct Attestation {
        bytes32 blockHash;
        uint256 blockNumber;
        bytes32 context;
        bytes32 outputHash;
        bool passed;
    }

    bytes32 private constant CHANGE_AGREEMENT = keccak256("CHANGE_AGREEMENT_ROLE");
    bytes4 private constant CALLS_SCRIPT = 0x00000001;

    error CutoverCheckFailed(string check);

    function run() external returns (bytes memory script) {
        Config memory config = readConfig(vm.envString("DISPUTES_CONFIG"));
        Deployment memory deployment =
            abi.decode(vm.parseJson(vm.readFile(vm.envString("DISPUTES_ADDRESSES"))), (Deployment));
        Legacy memory legacy = abi.decode(vm.parseJson(vm.readFile(vm.envString("CUTOVER_LEGACY_CONFIG"))), (Legacy));
        string memory readiness = vm.readFile(vm.envString("CUTOVER_READINESS_CONFIG"));
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(
            vm.parseJsonAddressArray(readiness, ".keepers"),
            vm.parseJsonUint(readiness, ".minimumKeepers"),
            vm.parseJsonUint(readiness, ".minimumStake")
        );
        Attestation memory attestation =
            abi.decode(vm.parseJson(vm.readFile(vm.envString("CUTOVER_ATTESTATION"))), (Attestation));
        Action[] memory actions;
        bytes32 phase = keccak256(bytes(vm.envString("CUTOVER_PHASE")));
        if (phase == keccak256("handover")) {
            (script, actions) = build(config, deployment, legacy, Phase.Handover, policy, attestation);
        } else if (phase == keccak256("enable-staking")) {
            (script, actions) = build(config, deployment, legacy, Phase.EnableStaking, policy, attestation);
        } else if (phase == keccak256("switch-agreement")) {
            (script, actions) = build(config, deployment, legacy, Phase.SwitchAgreement, policy, attestation);
        } else {
            revert CutoverCheckFailed("Choose a cutover phase");
        }
        for (uint256 i; i < actions.length; ++i) {
            console2.log(i + 1, actions[i].description, actions[i].target);
            console2.logBytes(actions[i].data);
        }
        console2.log("EVMScript");
        console2.logBytes(script);
        console2.log("EVMScript hash");
        console2.logBytes32(keccak256(script));
    }

    function build(
        Config memory config,
        Deployment memory d,
        Legacy memory legacy,
        Phase phase,
        DisputesReadiness.Policy memory policy,
        Attestation memory attestation
    ) public returns (bytes memory script, Action[] memory actions) {
        _checkAttestation(config, d, policy, attestation);
        _checkLegacy(config, legacy);
        _checkNew(config, d, phase);
        if (_nominating(phase)) {
            if (config.identity.useOptimisticIdentityRegistry) {
                revert CutoverCheckFailed("Initial Keeper enrollment requires the DAO-managed identity registry");
            }
            actions = new Action[](9 + policy.keepers.length);
            actions[0] = _accept(d.core, config, "Accept ownership of Disputes core");
            actions[1] = _accept(d.sortition, config, "Accept ownership of sortition");
            actions[2] = _accept(d.disputeKit, config, "Accept ownership of Classic dispute kit");
            actions[3] = _accept(d.ratesConverter, config, "Accept ownership of fee converter");
            actions[4] = _accept(d.stakeRegistry, config, "Accept ownership of StakeRegistry");
            actions[5] = _accept(d.executor, config, "Accept ownership of optimistic executor");
            actions[6] = _accept(d.optimisticAdapter, config, "Accept ownership of optimistic arbitrator adapter");
            actions[7] = _accept(d.contentManager, config, "Accept ownership of content challenge manager");
            actions[8] = Action(
                config.rng,
                abi.encodeCall(IDisputesRandomnessGovernance.changeConsumer, (d.sortition)),
                "Connect the randomness provider to sortition"
            );
            for (uint256 i; i < policy.keepers.length; ++i) {
                address keeper = policy.keepers[i];
                address[] memory accounts = new address[](1);
                accounts[0] = keeper;
                actions[9 + i] = Action(
                    d.identityRegistry,
                    abi.encodeCall(IdentityRegistry.verifyIdentity, (keeper, accounts)),
                    string.concat("Enroll Keeper ", vm.toString(keeper))
                );
            }
        } else if (phase == Phase.EnableStaking) {
            for (uint256 i; i < policy.keepers.length; ++i) {
                if (!IdentityRegistry(d.identityRegistry).isVerified(policy.keepers[i])) {
                    revert CutoverCheckFailed("Initial Keeper enrollment is incomplete");
                }
            }
            actions = new Action[](1);
            actions[0] = _enableStaking(d.core);
        } else {
            (, address cashier,,) =
                IDisputesAgreementSettings(config.agreement.app).getSetting(config.agreement.previousSettingId);
            DisputesReadiness guard = DisputesReadiness(d.readinessGuard);
            KlerosCore core = KlerosCore(payable(d.core));
            SortitionModule sortition = SortitionModule(d.sortition);
            guard.requireReady(core, sortition, d.weighting, policy);
            actions = new Action[](2);
            actions[0] = Action(
                d.readinessGuard,
                abi.encodeCall(DisputesReadiness.requireReady, (core, sortition, d.weighting, policy)),
                "Check the approved minimum eligible Keeper count and stake at execution"
            );
            actions[1] = Action(
                config.agreement.app,
                abi.encodeCall(
                    IDisputesAgreementSettings.changeSetting,
                    (d.agreementAdapter, cashier != address(0), config.agreement.title, config.agreement.content)
                ),
                "Set the Disputes adapter for new Agreement actions with the cashier disabled"
            );
        }

        script = abi.encodePacked(CALLS_SCRIPT);
        for (uint256 i; i < actions.length; ++i) {
            script = bytes.concat(
                script, abi.encodePacked(actions[i].target, uint32(actions[i].data.length), actions[i].data)
            );
        }
    }

    function _nominating(Phase phase) private pure returns (bool) {
        return phase == Phase.Handover;
    }

    function _enableStaking(address core) private pure returns (Action memory) {
        return Action(core, abi.encodeCall(KlerosCore.unpause, ()), "Enable staking in Disputes");
    }

    function attestationContext(Config memory c, Deployment memory d, DisputesReadiness.Policy memory policy)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(c.chainId, c.deployer, c.dao, c.honey, c.rng, c.agreement.app, d, policy));
    }

    function _checkAttestation(
        Config memory c,
        Deployment memory d,
        DisputesReadiness.Policy memory policy,
        Attestation memory attestation
    ) private {
        uint256 pinnedBlock = vm.getBlockNumber();
        if (attestation.blockNumber != pinnedBlock) {
            revert CutoverCheckFailed("Attestation must cover the pinned build block");
        }
        if (
            !attestation.passed || attestation.context != attestationContext(c, d, policy)
                || attestation.outputHash
                    != keccak256(
                        abi.encode(
                            attestation.blockHash, attestation.blockNumber, attestation.context, attestation.passed
                        )
                    ) || attestation.blockHash == bytes32(0)
                || vm.getNonce(c.deployer) != expectedDeployNonce(c.identity.useOptimisticIdentityRegistry)
                || d.readinessGuard.codehash != keccak256(type(DisputesReadiness).runtimeCode)
        ) {
            revert CutoverCheckFailed("Missing or mismatched deployment attestation");
        }
        // Foundry encodes RPC objects as ABI values. Compare the complete block
        // returned by the pinned height with the same block looked up by hash.
        bytes memory atHeight =
            vm.rpc("eth_getBlockByNumber", string.concat('["', _rpcQuantity(pinnedBlock), '",false]'));
        bytes memory atHash =
            vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(attestation.blockHash), '",false]'));
        if (atHeight.length == 0 || keccak256(atHeight) != keccak256(atHash)) {
            revert CutoverCheckFailed("Attestation block hash differs from the pinned block");
        }
        if (policy.minimumKeepers == 0 || policy.minimumKeepers > policy.keepers.length || policy.minimumStake == 0) {
            revert CutoverCheckFailed("Incomplete readiness policy");
        }
        for (uint256 i; i < policy.keepers.length; ++i) {
            if (policy.keepers[i] == address(0)) revert CutoverCheckFailed("Invalid Keeper address");
            for (uint256 j; j < i; ++j) {
                if (policy.keepers[i] == policy.keepers[j]) revert CutoverCheckFailed("Duplicate Keeper address");
            }
        }
    }

    // JSON-RPC quantities use hexadecimal digits without leading zeros.
    function _rpcQuantity(uint256 value) private pure returns (string memory) {
        bytes memory encoded = bytes(vm.toString(bytes32(value)));
        uint256 start = 2;
        while (start + 1 < encoded.length && encoded[start] == "0") ++start;
        bytes memory result = new bytes(encoded.length - start + 2);
        result[0] = "0";
        result[1] = "x";
        for (uint256 i = start; i < encoded.length; ++i) {
            result[i - start + 2] = encoded[i];
        }
        return string(result);
    }

    function _accept(address target, Config memory config, string memory description)
        private
        view
        returns (Action memory)
    {
        ICutoverOwned owned = ICutoverOwned(target);
        if (owned.owner() != config.deployer || owned.pendingOwner() != config.dao) {
            revert CutoverCheckFailed(description);
        }
        return Action(target, abi.encodeCall(ICutoverOwned.acceptOwnership, ()), description);
    }

    function _checkLegacy(Config memory c, Legacy memory legacy) private view {
        if (block.chainid != 100 || c.chainId != 100 || c.dao != legacy.decisionVoting || c.guardian != c.dao) {
            revert CutoverCheckFailed("Gnosis DAO and guardian");
        }
        if (
            ICutoverKernel(legacy.kernel).acl() != legacy.acl
                || ICutoverAgreement(c.agreement.app).kernel() != legacy.kernel
                || ICutoverVoting(legacy.decisionVoting).kernel() != legacy.kernel
                || ICutoverVoting(legacy.convictionVoting).kernel() != legacy.kernel
        ) revert CutoverCheckFailed("Kernel and ACL links");
        if (
            !ICutoverKernel(legacy.kernel).hasPermission(c.dao, c.agreement.app, CHANGE_AGREEMENT, "")
                || ICutoverACL(legacy.acl).getPermissionManager(c.agreement.app, CHANGE_AGREEMENT) != c.dao
                || ICutoverVoting(c.dao).getEVMScriptExecutor(abi.encodePacked(CALLS_SCRIPT)).code.length == 0
        ) revert CutoverCheckFailed("Decision Voting authorization and CallsScript registration");
        (bool cvActive,) = ICutoverAgreement(c.agreement.app).getDisputableInfo(legacy.convictionVoting);
        (bool decisionActive,) = ICutoverAgreement(c.agreement.app).getDisputableInfo(legacy.decisionVoting);
        if (
            !cvActive || !decisionActive || ICutoverVoting(legacy.convictionVoting).getAgreement() != c.agreement.app
                || ICutoverVoting(legacy.decisionVoting).getAgreement() != c.agreement.app
        ) revert CutoverCheckFailed("Existing disputable apps");
        IDisputesAgreementSettings agreement = IDisputesAgreementSettings(c.agreement.app);
        uint256 settingId = agreement.getCurrentSettingId();
        (address oldArbitrator, address oldCashier, string memory title, bytes memory content) =
            agreement.getSetting(settingId);
        if (oldCashier != address(0)) {
            revert CutoverCheckFailed("Incumbent Agreement cashier requires a separate decision");
        }
        if (
            settingId != c.agreement.previousSettingId || oldArbitrator != c.agreement.previousArbitrator
                || oldArbitrator.code.length == 0 || keccak256(bytes(title)) != keccak256(bytes(c.agreement.title))
                || keccak256(content) != keccak256(c.agreement.content)
        ) revert CutoverCheckFailed("Current Agreement arbitrator and unchanged covenant");
    }

    function _checkNew(Config memory c, Deployment memory d, Phase phase) private view {
        KlerosCore core = KlerosCore(payable(d.core));
        SortitionModule sortition = SortitionModule(d.sortition);
        KlerosAgreementAdapter adapter = KlerosAgreementAdapter(d.agreementAdapter);
        if (
            core.paused() == (phase == Phase.SwitchAgreement) || core.arbitrationPaused() || core.guardian() != c.dao
                || address(core.pinakion()) != c.honey || address(core.sortitionModule()) != d.sortition
                || address(sortition.core()) != d.core || address(sortition.stakeWeightStrategy()) != d.weighting
                || (phase == Phase.SwitchAgreement
                        ? !sortition.stakingStarted() || sortition.totalStaked() == 0
                        : sortition.stakingStarted() || sortition.totalStaked() != 0)
        ) revert CutoverCheckFailed("Staged core and weighting");
        if (
            !core.arbitrableWhitelistEnabled() || core.arbitrableWhitelistCount() != 2
                || !core.arbitrableWhitelist(d.agreementAdapter) || !core.arbitrableWhitelist(d.optimisticAdapter)
                || adapter.agreement() != c.agreement.app || address(adapter.core()) != d.core
                || address(adapter.honey()) != c.honey
                || keccak256(adapter.extraData()) != keccak256(_agreementExtraData(c))
        ) revert CutoverCheckFailed("Agreement adapter bindings");
        IDisputesRandomnessGovernance rng = IDisputesRandomnessGovernance(c.rng);
        address expectedConsumer = _nominating(phase) ? address(0) : d.sortition;
        if (address(sortition.rng()) != c.rng || rng.owner() != c.dao || rng.consumer() != expectedConsumer) {
            revert CutoverCheckFailed("DAO-owned randomness provider and expected consumer");
        }
        if (!_nominating(phase)) {
            address[8] memory owned = [
                d.core,
                d.sortition,
                d.disputeKit,
                d.ratesConverter,
                d.stakeRegistry,
                d.executor,
                d.optimisticAdapter,
                d.contentManager
            ];
            for (uint256 i; i < owned.length; ++i) {
                if (ICutoverOwned(owned[i]).owner() != c.dao || ICutoverOwned(owned[i]).pendingOwner() != address(0)) {
                    revert CutoverCheckFailed("Completed DAO handover");
                }
            }
        }
    }
}
