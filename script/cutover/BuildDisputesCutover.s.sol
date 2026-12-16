// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "../DisputesConfig.sol";
import {IERC20 as CoreToken, KlerosCore} from "../../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {ICourtEligibility} from "../../vendor/kleros-v2/contracts/src/arbitration/interfaces/ICourtEligibility.sol";
import {SortitionModule} from "../../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {HoneyStakeWeightStrategy} from "../../vendor/kleros-v2/contracts/src/honey/HoneyStakeWeightStrategy.sol";
import {ContentChallengeManager} from "../../src/content/ContentChallengeManager.sol";
import {IdentityRegistry} from "../../src/identity/IdentityRegistry.sol";
import {IOptimisticArbitrator} from "../../src/optimistic/IOptimisticArbitrator.sol";
import {KlerosAgreementAdapter} from "../../src/optimistic/KlerosAgreementAdapter.sol";
import {KlerosOptimisticArbitratorAdapter} from "../../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {OptimisticExecutor} from "../../src/optimistic/OptimisticExecutor.sol";
import {StakeContext} from "../../src/staking/StakeContext.sol";
import {StakeRegistry} from "../../src/staking/StakeRegistry.sol";
import {IERC20} from "../../src/token/IERC20.sol";
import {DisputesReadiness} from "./DisputesReadiness.sol";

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
        Setup,
        EnableStaking,
        SwitchAgreement
    }

    struct Verification {
        bytes32 blockHash;
        uint256 blockNumber;
        bytes32 context;
        bool finalized;
        bytes32 finalizedBlockHash;
        bytes32 outputHash;
        bool passed;
        bytes32 rngRuntimeHash;
        uint256 startNonce;
    }

    bytes32 private constant CHANGE_AGREEMENT = keccak256("CHANGE_AGREEMENT_ROLE");
    bytes4 private constant CALLS_SCRIPT = 0x00000001;
    bytes32 private constant DISPUTES_SLOT = bytes32(uint256(7));

    error CutoverCheckFailed(string check);

    function run() external returns (bytes memory script) {
        return _run(true);
    }

    function review() external returns (bytes memory script) {
        return _run(false);
    }

    function readVerification(string memory path) public view returns (Verification memory v) {
        string memory raw = vm.readFile(path);
        v.blockHash = vm.parseJsonBytes32(raw, ".blockHash");
        v.blockNumber = vm.parseJsonUint(raw, ".blockNumber");
        v.context = vm.parseJsonBytes32(raw, ".context");
        v.finalized = vm.parseJsonBool(raw, ".finalized");
        v.finalizedBlockHash = vm.parseJsonBytes32(raw, ".finalizedBlockHash");
        v.outputHash = vm.parseJsonBytes32(raw, ".outputHash");
        v.passed = vm.parseJsonBool(raw, ".passed");
        v.rngRuntimeHash = vm.parseJsonBytes32(raw, ".rngRuntimeHash");
        v.startNonce = vm.parseJsonUint(raw, ".startNonce");
    }

    function _run(bool requireExpectedHash) private returns (bytes memory script) {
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
        Verification memory verification = readVerification(vm.envString("CUTOVER_VERIFICATION"));
        Action[] memory actions;
        bytes32 phase = keccak256(bytes(vm.envString("CUTOVER_PHASE")));
        bytes32 expectedScriptHash;
        if (requireExpectedHash) {
            string memory expectedRaw = vm.envOr("CUTOVER_EXPECTED_SCRIPT_HASH", string(""));
            if (bytes(expectedRaw).length == 0) {
                revert CutoverCheckFailed("Expected script hash is required");
            }
            expectedScriptHash = vm.parseBytes32(expectedRaw);
            if (expectedScriptHash == bytes32(0)) {
                revert CutoverCheckFailed("Expected script hash is required");
            }
        }
        if (phase == keccak256("setup")) {
            (script, actions) = build(config, deployment, legacy, Phase.Setup, policy, verification);
        } else if (phase == keccak256("enable-staking")) {
            (script, actions) = build(config, deployment, legacy, Phase.EnableStaking, policy, verification);
        } else if (phase == keccak256("switch-agreement")) {
            (script, actions) = build(config, deployment, legacy, Phase.SwitchAgreement, policy, verification);
        } else {
            revert CutoverCheckFailed("Choose a cutover phase");
        }
        if (requireExpectedHash && keccak256(script) != expectedScriptHash) {
            revert CutoverCheckFailed("Built payload hash differs from expected script");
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

    function configDigest(Config memory c) public pure returns (bytes32) {
        bytes32 agreementHash = keccak256(
            abi.encode(
                c.agreement.app,
                c.agreement.content,
                c.agreement.previousArbitrator,
                c.agreement.previousSettingId,
                c.agreement.title
            )
        );
        bytes32 automationHash = keccak256(
            abi.encode(
                c.automation.alpha,
                c.automation.feePerKeeper,
                c.automation.hiddenVotes,
                c.automation.keepersForAppealJump,
                c.automation.minStake,
                c.automation.periods
            )
        );
        bytes32 contentHash =
            keccak256(abi.encode(c.content.responseDuration, c.content.sideFundingTarget, c.content.treasury));
        bytes32 coreHash = keccak256(
            abi.encode(
                c.core.automationKeepers,
                c.core.classicKit,
                c.core.feeRate,
                c.core.feeRateDecimals,
                c.core.humanKeepers,
                c.core.maxDrawingTime,
                c.core.maxStakePerKeeper,
                c.core.maxTotalStaked,
                c.core.minStakingTime,
                c.core.treeBranching
            )
        );
        bytes32 executorHash = keccak256(
            abi.encode(
                c.executor.challengeDuration,
                c.executor.challengerBond,
                c.executor.executionWindow,
                c.executor.finalityDelay,
                c.executor.metadataURI,
                c.executor.responseDuration,
                c.executor.submitterBond
            )
        );
        bytes32 humanHash = keccak256(
            abi.encode(
                c.human.alpha,
                c.human.feePerKeeper,
                c.human.hiddenVotes,
                c.human.keepersForAppealJump,
                c.human.minStake,
                c.human.periods
            )
        );
        bytes32 identityHash = keccak256(
            abi.encode(
                c.identity.applicationBond,
                c.identity.challengeBond,
                c.identity.challengeDuration,
                c.identity.exitDelay,
                c.identity.responseBond,
                c.identity.responseDuration,
                c.identity.useOptimisticIdentityRegistry
            )
        );
        return keccak256(
            abi.encode(
                agreementHash,
                automationHash,
                c.chainId,
                contentHash,
                coreHash,
                c.dao,
                c.deployer,
                executorHash,
                c.guardian,
                c.honey,
                humanHash,
                identityHash,
                c.rng,
                c.wrappedNative
            )
        );
    }

    function legacyDigest(Legacy memory legacy) public pure returns (bytes32) {
        return keccak256(abi.encode(legacy.acl, legacy.convictionVoting, legacy.decisionVoting, legacy.kernel));
    }

    function verificationContext(
        Config memory c,
        Legacy memory legacy,
        Deployment memory d,
        DisputesReadiness.Policy memory policy,
        uint256 startNonce,
        Phase phase
    ) public pure returns (bytes32) {
        string memory mode = phase == Phase.Setup
            ? "pre-setup"
            : (phase == Phase.EnableStaking ? "pre-cutover" : "before-agreement-switch");
        return
            keccak256(abi.encode(configDigest(c), legacyDigest(legacy), startNonce, d, policy, keccak256(bytes(mode))));
    }

    function build(
        Config memory config,
        Deployment memory d,
        Legacy memory legacy,
        Phase phase,
        DisputesReadiness.Policy memory policy,
        Verification memory verification
    ) public returns (bytes memory script, Action[] memory actions) {
        _checkVerification(config, legacy, d, policy, phase, verification);
        _checkPolicy(d, policy);
        _checkLegacy(config, legacy);
        _checkNew(config, d, phase);
        if (phase == Phase.Setup) {
            actions = _setupActions(config, d, policy);
        } else if (phase == Phase.EnableStaking) {
            for (uint256 i; i < policy.keepers.length; ++i) {
                if (!IdentityRegistry(d.identityRegistry).isVerified(policy.keepers[i])) {
                    revert CutoverCheckFailed("Initial Keeper enrollment is incomplete");
                }
            }
            actions = new Action[](1);
            actions[0] = Action(d.core, abi.encodeCall(KlerosCore.unpause, ()), "Enable staking in Disputes");
        } else {
            (, address cashier,,) =
                IDisputesAgreementSettings(config.agreement.app).getSetting(config.agreement.previousSettingId);
            DisputesReadiness guard = DisputesReadiness(d.readinessGuard);
            KlerosCore core = KlerosCore(payable(d.core));
            SortitionModule sortition = SortitionModule(d.sortition);
            guard.requireReady(core, sortition, d.weighting, policy);
            actions = _switchActions(config, d, policy, cashier != address(0));
        }

        script = abi.encodePacked(CALLS_SCRIPT);
        for (uint256 i; i < actions.length; ++i) {
            script = bytes.concat(
                script, abi.encodePacked(actions[i].target, uint32(actions[i].data.length), actions[i].data)
            );
        }
    }

    function _setupActions(Config memory config, Deployment memory d, DisputesReadiness.Policy memory policy)
        private
        pure
        returns (Action[] memory actions)
    {
        if (config.identity.useOptimisticIdentityRegistry) {
            revert CutoverCheckFailed("Initial Keeper enrollment requires the DAO-managed identity registry");
        }
        Action[] memory configure = _configureActions(config, d);
        actions = new Action[](configure.length + policy.keepers.length);
        for (uint256 i; i < configure.length; ++i) {
            actions[i] = configure[i];
        }
        for (uint256 i; i < policy.keepers.length; ++i) {
            address keeper = policy.keepers[i];
            address[] memory accounts = new address[](1);
            accounts[0] = keeper;
            actions[configure.length + i] = Action(
                d.identityRegistry,
                abi.encodeCall(IdentityRegistry.verifyIdentity, (keeper, accounts)),
                string.concat("Enroll Keeper ", vm.toString(keeper))
            );
        }
    }

    /// @dev Policy, token and randomness settings shared by every setup path.
    function _configureActions(Config memory config, Deployment memory d)
        internal
        pure
        returns (Action[] memory actions)
    {
        actions = new Action[](6);
        actions[0] = Action(
            d.sortition,
            abi.encodeCall(SortitionModule.changeStakeWeightStrategy, (HoneyStakeWeightStrategy(d.weighting))),
            "Install the identity stake weighting strategy in sortition"
        );
        DisputesPolicy memory human = config.human;
        actions[1] = Action(
            d.core,
            abi.encodeCall(
                KlerosCore.changeCourtParameters,
                (
                    HUMAN,
                    human.hiddenVotes,
                    human.minStake,
                    human.alpha,
                    human.feePerKeeper,
                    human.keepersForAppealJump,
                    _periods(human),
                    ICourtEligibility(d.eligibility)
                )
            ),
            "Set eligibility and parameters for Human Disputes"
        );
        DisputesPolicy memory automation = config.automation;
        uint256[] memory kits = new uint256[](1);
        kits[0] = config.core.classicKit;
        actions[2] = Action(
            d.core,
            abi.encodeCall(
                KlerosCore.createCourt,
                (
                    HUMAN,
                    automation.hiddenVotes,
                    automation.minStake,
                    automation.alpha,
                    automation.feePerKeeper,
                    automation.keepersForAppealJump,
                    _periods(automation),
                    abi.encode(config.core.treeBranching),
                    kits,
                    ICourtEligibility(d.eligibility)
                )
            ),
            "Create Automation Disputes policy"
        );
        actions[3] = Action(
            d.core,
            abi.encodeCall(KlerosCore.changePinakion, (CoreToken(config.honey))),
            "Set Honey as the Disputes staking token"
        );
        actions[4] = Action(
            d.core,
            abi.encodeCall(KlerosCore.changeAcceptedFeeTokens, (CoreToken(config.honey), true)),
            "Accept Honey for Disputes fees"
        );
        actions[5] = Action(
            config.rng,
            abi.encodeCall(IDisputesRandomnessGovernance.changeConsumer, (d.sortition)),
            "Connect the randomness provider to sortition"
        );
    }

    function _switchActions(
        Config memory config,
        Deployment memory d,
        DisputesReadiness.Policy memory policy,
        bool enableCashier
    ) internal pure returns (Action[] memory actions) {
        actions = new Action[](11);
        actions[0] = Action(
            d.readinessGuard,
            abi.encodeCall(
                DisputesReadiness.requireReady,
                (KlerosCore(payable(d.core)), SortitionModule(d.sortition), d.weighting, policy)
            ),
            "Check the approved minimum eligible Keeper count and stake at execution"
        );
        actions[1] = Action(
            d.core,
            abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.optimisticAdapter, true)),
            "Allow the optimistic arbitrator adapter in Disputes core"
        );
        actions[2] = Action(
            d.core,
            abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.agreementAdapter, true)),
            "Allow the Agreement adapter in Disputes core"
        );
        actions[3] = Action(
            d.executor,
            abi.encodeCall(
                OptimisticExecutor.createAgreement,
                (
                    IERC20(config.honey),
                    IOptimisticArbitrator(d.optimisticAdapter),
                    config.executor.submitterBond,
                    config.executor.challengerBond,
                    config.executor.challengeDuration,
                    config.executor.responseDuration,
                    config.executor.executionWindow,
                    config.executor.metadataURI
                )
            ),
            "Create the optimistic executor agreement"
        );
        actions[4] = Action(
            d.contentManager,
            abi.encodeCall(ContentChallengeManager.setIntentExecutor, (d.approveAndCallAdapter, true)),
            "Allow the Honey approve-and-call adapter in ContentChallengeManager"
        );
        actions[5] = Action(
            d.stakeRegistry,
            abi.encodeCall(StakeRegistry.setDepositor, (d.approveAndCallAdapter, true)),
            "Allow the Honey approve-and-call adapter as a StakeRegistry depositor"
        );
        actions[6] = Action(
            d.stakeRegistry,
            abi.encodeCall(StakeRegistry.setManager, (StakeContext.CONTENT_CHALLENGE, d.contentManager)),
            "Authorize ContentChallengeManager on StakeRegistry"
        );
        actions[7] = Action(
            d.optimisticAdapter,
            abi.encodeCall(KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.contentManager, true)),
            "Authorize ContentChallengeManager on the optimistic arbitrator adapter"
        );
        actions[8] = Action(
            d.optimisticAdapter,
            abi.encodeCall(KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.executor, true)),
            "Authorize OptimisticExecutor on the optimistic arbitrator adapter"
        );
        actions[9] = Action(
            d.readinessGuard,
            abi.encodeCall(
                DisputesReadiness.requireManagerActive,
                (StakeRegistry(d.stakeRegistry), StakeContext.CONTENT_CHALLENGE, d.contentManager)
            ),
            "Confirm ContentChallengeManager is active on StakeRegistry with no pending change"
        );
        actions[10] = Action(
            config.agreement.app,
            abi.encodeCall(
                IDisputesAgreementSettings.changeSetting,
                (d.agreementAdapter, enableCashier, config.agreement.title, config.agreement.content)
            ),
            "Set the Disputes adapter for new Agreement actions with the cashier disabled"
        );
    }

    function _checkVerification(
        Config memory c,
        Legacy memory legacy,
        Deployment memory d,
        DisputesReadiness.Policy memory policy,
        Phase phase,
        Verification memory verification
    ) private {
        uint256 pinnedBlock = vm.getBlockNumber();
        if (verification.blockNumber != pinnedBlock) {
            revert CutoverCheckFailed("Verification must cover the pinned build block");
        }
        if (!verification.finalized) {
            revert CutoverCheckFailed("Verification must use a finalized block");
        }
        bytes32 expectedContext = verificationContext(c, legacy, d, policy, verification.startNonce, phase);
        bytes32 expectedOutput = keccak256(
            abi.encode(
                verification.blockHash,
                verification.blockNumber,
                verification.context,
                verification.finalized,
                verification.finalizedBlockHash,
                verification.passed,
                verification.rngRuntimeHash,
                verification.startNonce
            )
        );
        if (
            !verification.passed || verification.context != expectedContext || verification.outputHash != expectedOutput
                || verification.blockHash == bytes32(0) || verification.finalizedBlockHash == bytes32(0)
                || verification.rngRuntimeHash == bytes32(0) || verification.rngRuntimeHash != c.rng.codehash
        ) {
            revert CutoverCheckFailed("Missing or mismatched deployment verification");
        }
        // Compare the pinned block returned by height with the same block looked up by hash.
        bytes memory atHeight =
            vm.rpc("eth_getBlockByNumber", string.concat('["', _rpcQuantity(pinnedBlock), '",false]'));
        bytes memory atHash =
            vm.rpc("eth_getBlockByHash", string.concat('["', vm.toString(verification.blockHash), '",false]'));
        if (atHeight.length == 0 || keccak256(atHeight) != keccak256(atHash)) {
            revert CutoverCheckFailed("Verification block hash differs from the pinned block");
        }
    }

    function _rpcQuantity(uint256 value) private pure returns (string memory) {
        if (value == 0) return "0x0";
        bytes memory alphabet = "0123456789abcdef";
        uint256 length;
        for (uint256 temp = value; temp != 0; temp >>= 4) {
            ++length;
        }
        bytes memory out = new bytes(2 + length);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i = length; i != 0; --i) {
            out[1 + i] = alphabet[value & 0xf];
            value >>= 4;
        }
        return string(out);
    }

    function _checkPolicy(Deployment memory d, DisputesReadiness.Policy memory policy) private view {
        if (d.readinessGuard.codehash != keccak256(type(DisputesReadiness).runtimeCode)) {
            revert CutoverCheckFailed("Readiness guard bytecode mismatch");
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
        address[9] memory owned = [
            d.core,
            d.sortition,
            d.disputeKit,
            d.ratesConverter,
            d.stakeRegistry,
            d.identityRegistry,
            d.executor,
            d.optimisticAdapter,
            d.contentManager
        ];
        for (uint256 i; i < owned.length; ++i) {
            if (ICutoverOwned(owned[i]).owner() != c.dao || ICutoverOwned(owned[i]).pendingOwner() != address(0)) {
                revert CutoverCheckFailed("DAO ownership from creation");
            }
        }

        KlerosCore core = KlerosCore(payable(d.core));
        SortitionModule sortition = SortitionModule(d.sortition);
        KlerosAgreementAdapter adapter = KlerosAgreementAdapter(d.agreementAdapter);
        IDisputesRandomnessGovernance rng = IDisputesRandomnessGovernance(c.rng);

        if (
            core.paused() == (phase == Phase.SwitchAgreement) || core.arbitrationPaused() || core.guardian() != c.dao
                || address(core.sortitionModule()) != d.sortition || address(sortition.core()) != d.core
                || address(sortition.rng()) != c.rng || rng.owner() != c.dao
        ) revert CutoverCheckFailed("Staged core and randomness ownership");

        if (
            !core.arbitrableWhitelistEnabled() || adapter.agreement() != c.agreement.app
                || address(adapter.core()) != d.core || address(adapter.honey()) != c.honey
                || keccak256(adapter.extraData()) != keccak256(_agreementExtraData(c))
        ) revert CutoverCheckFailed("Agreement adapter bindings");

        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        OptimisticExecutor executor = OptimisticExecutor(payable(d.executor));
        KlerosOptimisticArbitratorAdapter optimistic = KlerosOptimisticArbitratorAdapter(d.optimisticAdapter);
        ContentChallengeManager content = ContentChallengeManager(d.contentManager);
        if (
            core.arbitrableWhitelistCount() != 0 || uint256(vm.load(d.core, DISPUTES_SLOT)) != 0
                || sortition.disputesWithoutJurors() != 0 || sortition.randomNumber() != 0
                || ledger.managerContextCount() != 0 || ledger.depositorCount() != 0
                || ledger.pendingManagerCount() != 0 || executor.nextAgreementId() != 1 || executor.nextActionId() != 1
                || executor.nextChallengeId() != 1 || optimistic.disputeRequesterCount() != 0
                || optimistic.nextLocalDisputeId() != 0 || content.intentExecutorCount() != 0
                || content.nextChallengeId() != 1
        ) revert CutoverCheckFailed("Case intake must remain closed with zero cases before vote 3");

        if (phase == Phase.Setup) {
            if (
                address(core.pinakion()) != address(0) || address(sortition.stakeWeightStrategy()) != address(0)
                    || sortition.stakingStarted() || sortition.totalStaked() != 0 || rng.consumer() != address(0)
            ) revert CutoverCheckFailed("Fresh unconfigured deployment");
        } else {
            if (
                address(core.pinakion()) != c.honey || address(sortition.stakeWeightStrategy()) != d.weighting
                    || rng.consumer() != d.sortition
                    || (phase == Phase.SwitchAgreement
                            ? !sortition.stakingStarted() || sortition.totalStaked() == 0
                            : sortition.stakingStarted() || sortition.totalStaked() != 0)
            ) revert CutoverCheckFailed("Configured core and weighting");
        }
    }
}
