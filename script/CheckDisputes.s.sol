// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {
    IERC20 as CoreToken,
    KlerosCore,
    ICourtEligibility
} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {RatesConverter} from "../vendor/kleros-v2/contracts/src/arbitration/RatesConverter.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {ISortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/interfaces/ISortitionModule.sol";
import {DisputeKitClassic} from "../vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol";
import {HoneyStakeWeightStrategy} from "../vendor/kleros-v2/contracts/src/honey/HoneyStakeWeightStrategy.sol";
import {UUPSProxiable} from "../vendor/kleros-v2/contracts/src/proxy/UUPSProxiable.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {IdentityRegistryEligibility} from "../src/court/IdentityRegistryEligibility.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {IIdentityRegistry} from "../src/identity/IIdentityRegistry.sol";
import {IdentityDelegationRegistry} from "../src/identity/IdentityDelegationRegistry.sol";
import {OptimisticIdentityRegistry} from "../src/identity/OptimisticIdentityRegistry.sol";
import {BlockHashRNG} from "../vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol";
import {KlerosAgreementAdapter} from "../src/optimistic/KlerosAgreementAdapter.sol";
import {KlerosOptimisticArbitratorAdapter} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {DisputesReadiness} from "./cutover/DisputesReadiness.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "./DisputesConfig.sol";

interface IOwnedDisputesComponent {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
}

contract CheckDisputes is DisputesConfig {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    bytes32 private constant BEACON_SLOT = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
    bytes32 private constant INITIALIZATION_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a0e;

    // These dynamic-array length slots are pinned to the compiled KlerosCore layout.
    bytes32 private constant COURTS_SLOT = bytes32(uint256(5));
    bytes32 private constant DISPUTES_SLOT = bytes32(uint256(7));

    enum Mode {
        PreSetup,
        PreCutover,
        BeforeAgreementSwitch,
        PostCutover
    }

    error InvalidCheckMode();

    error DisputesChecksFailed(uint256 failures);

    function run() external view {
        Deployment memory d = abi.decode(vm.parseJson(vm.readFile(vm.envString("DISPUTES_ADDRESSES"))), (Deployment));
        string memory readiness = vm.readFile(vm.envString("CUTOVER_READINESS_CONFIG"));
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(
            vm.parseJsonAddressArray(readiness, ".keepers"),
            vm.parseJsonUint(readiness, ".minimumKeepers"),
            vm.parseJsonUint(readiness, ".minimumStake")
        );
        bytes32 mode = keccak256(bytes(vm.envOr("DISPUTES_CHECK_MODE", string("pre-cutover"))));
        if (mode == keccak256("pre-setup")) {
            check(vm.envString("DISPUTES_CONFIG"), d, Mode.PreSetup, policy);
        } else if (mode == keccak256("pre-cutover")) {
            check(vm.envString("DISPUTES_CONFIG"), d, Mode.PreCutover, policy);
        } else if (mode == keccak256("before-agreement-switch")) {
            check(vm.envString("DISPUTES_CONFIG"), d, Mode.BeforeAgreementSwitch, policy);
        } else if (mode == keccak256("post-cutover")) {
            check(vm.envString("DISPUTES_CONFIG"), d, Mode.PostCutover, policy);
        } else {
            revert InvalidCheckMode();
        }
    }

    function check(string memory path, Deployment memory d, Mode mode, DisputesReadiness.Policy memory policy)
        public
        view
    {
        Config memory config = readConfig(path);
        console2.log("| Check | Result |");
        console2.log("| --- | --- |");
        uint256 failures = _checkOwners(config, d, mode) + _checkCore(config, d, mode)
            + _checkWeighting(config, d, mode) + _checkIdentityPolicy(config, d, mode, policy)
            + _checkStakeRegistry(config, d, mode) + _checkApplications(config, d, mode);
        failures += _row(
            "Readiness guard bytecode", d.readinessGuard.codehash == keccak256(type(DisputesReadiness).runtimeCode)
        );
        failures += _row("No deployer or EOA holds any protocol role", _noDeployerOrEoaRoles(config, d, mode));
        if (_expectsPaused(mode)) failures += _checkFreshState(d, mode);
        console2.log("| Fee changes | Keep round-zero quotes within the bonds of every open challenge |");
        if (failures != 0) revert DisputesChecksFailed(failures);
    }

    function _checkOwners(Config memory c, Deployment memory d, Mode mode) private view returns (uint256 failures) {
        failures += _owner("Core owner", d.core, c.dao);
        failures += _owner("Sortition owner", d.sortition, c.dao);
        failures += _owner("Classic dispute kit owner", d.disputeKit, c.dao);
        failures += _owner("Rates converter owner", d.ratesConverter, c.dao);
        failures += _owner("StakeRegistry owner", d.stakeRegistry, c.dao);
        failures += _owner("Identity registry owner", d.identityRegistry, c.dao);
        failures += _owner("Optimistic executor owner", d.executor, c.dao);
        failures += _owner("Optimistic adapter owner", d.optimisticAdapter, c.dao);
        failures += _owner("Content challenge owner", d.contentManager, c.dao);
        failures += _row(
            "Core guardian",
            KlerosCore(payable(d.core)).guardian() == c.guardian && c.guardian == c.dao && c.dao.code.length > 0
        );
        BlockHashRNG rng = BlockHashRNG(c.rng);
        bool rngDirect = c.rng.code.length > 0 && vm.load(c.rng, IMPLEMENTATION_SLOT) == bytes32(0)
            && vm.load(c.rng, ADMIN_SLOT) == bytes32(0) && vm.load(c.rng, BEACON_SLOT) == bytes32(0);
        bool rngIdle = mode == Mode.PostCutover
            || (rng.requestTimestamp() == 0 && !rng.isRandomnessReady() && rng.getRandomnessReadyTimestamp() == 0);
        failures += _row(
            "Randomness owner, consumer, lookahead and state",
            rngDirect && rng.owner() == c.dao && rng.consumer() == (mode == Mode.PreSetup ? address(0) : d.sortition)
                && rng.lookaheadTime() > 0 && rngIdle
        );
    }

    function _owner(string memory label, address target, address expected) private view returns (uint256) {
        IOwnedDisputesComponent owned = IOwnedDisputesComponent(target);
        return _row(
            label,
            target.code.length > 0 && expected.code.length > 0 && owned.owner() == expected
                && owned.pendingOwner() == address(0)
        );
    }

    function _expectsPaused(Mode mode) private pure returns (bool) {
        return mode == Mode.PreSetup || mode == Mode.PreCutover;
    }

    function _checkCore(Config memory c, Deployment memory d, Mode mode) private view returns (uint256 failures) {
        KlerosCore core = KlerosCore(payable(d.core));
        DisputeKitClassic kit = DisputeKitClassic(d.disputeKit);
        CoreToken honey = CoreToken(c.honey);
        failures += _proxy("Core proxy and implementation initialization", d.core, d.coreImplementation);
        failures += _proxy("Sortition proxy and implementation initialization", d.sortition, d.sortitionImplementation);
        failures += _proxy(
            "Classic kit proxy and implementation initialization", d.disputeKit, d.disputeKitImplementation
        );
        failures += _row(
            _expectsPaused(mode) ? "Core staking paused before cutover" : "Core readiness",
            core.paused() == _expectsPaused(mode) && !core.arbitrationPaused()
                && core.arbitrationPauseGracePeriodEnd() < block.timestamp
        );
        failures += _row(
            "Core dependencies",
            address(core.sortitionModule()) == d.sortition && core.wNative() == c.wrappedNative
                && address(core.ratesConverter()) == d.ratesConverter && address(core.jurorNft()) == address(0)
                && core.jurorProsecutionModule() == address(0)
        );
        failures += _row(
            "Classic kit registration and wiring",
            core.getDisputeKitsLength() == 2 && address(core.disputeKits(c.core.classicKit)) == d.disputeKit
                && address(kit.core()) == d.core && kit.wNative() == c.wrappedNative && !kit.singleDrawPerJuror()
        );
        (bool humanOverride,,,,) = kit.courtIDToNextRoundSettings(HUMAN);
        (bool automationOverride,,,,) = kit.courtIDToNextRoundSettings(AUTOMATION);
        failures += _row("Appeals follow the configured hierarchy", !humanOverride && !automationOverride);
        (uint64 rate, uint8 decimals) = RatesConverter(d.ratesConverter).currencyRates(honey);
        failures += _row("Fee conversion rate", rate == c.core.feeRate && decimals == c.core.feeRateDecimals);

        if (mode == Mode.PreSetup) {
            failures += _court(core, HUMAN, 0, c.human, address(0), c.core.classicKit);
            failures += _row(
                "Honey staking and fee token deferred until setup vote",
                address(core.pinakion()) == address(0) && !core.acceptedFeeTokens(honey)
            );
            failures += _row(
                "Empty Core arbitrable allowlist and zero disputes before setup",
                core.arbitrableWhitelistEnabled() && core.arbitrableWhitelistCount() == 0
                    && uint256(vm.load(d.core, DISPUTES_SLOT)) == 0
            );
            return failures;
        }

        failures += _court(core, HUMAN, 0, c.human, d.eligibility, c.core.classicKit);
        failures += _court(core, AUTOMATION, HUMAN, c.automation, d.eligibility, c.core.classicKit);
        failures += _row(
            "Honey staking and fee token", address(core.pinakion()) == c.honey && core.acceptedFeeTokens(honey)
        );
        if (rate != 0 && decimals == c.core.feeRateDecimals) {
            uint256 humanFee = core.convertEthToTokenAmount(honey, c.human.feePerKeeper);
            uint256 automationFee = core.convertEthToTokenAmount(honey, c.automation.feePerKeeper);
            uint256 agreementQuote = core.arbitrationCost(_agreementExtraData(c), honey);
            uint256 optimisticQuote = core.arbitrationCost(_optimisticExtraData(c), honey);
            failures += _row(
                "Positive fee and expected Keeper count for Agreement",
                humanFee > 0 && agreementQuote / humanFee == c.core.humanKeepers
            );
            failures += _row(
                "Positive fee and expected Keeper count for optimistic disputes",
                automationFee > 0 && optimisticQuote / automationFee == c.core.automationKeepers
            );
            failures += _row("Round-zero optimistic fee within all relevant bonds", _feeWithinBonds(c, optimisticQuote));
        } else {
            failures += _row("Fee quotes require a valid rate", false);
        }
        if (mode != Mode.PostCutover) {
            failures += _row(
                "Core arbitrable allowlist deferred and zero disputes before cutover",
                core.arbitrableWhitelistEnabled() && core.arbitrableWhitelistCount() == 0
                    && uint256(vm.load(d.core, DISPUTES_SLOT)) == 0
            );
        } else {
            failures += _row(
                "Exact Core arbitrable allowlist",
                core.arbitrableWhitelistEnabled() && core.arbitrableWhitelistCount() == 2
                    && d.optimisticAdapter != d.agreementAdapter && core.arbitrableWhitelist(d.optimisticAdapter)
                    && core.arbitrableWhitelist(d.agreementAdapter)
            );
        }
    }

    function _proxy(string memory label, address proxy, address implementation) private view returns (uint256) {
        bool validProxiable;
        if (implementation.code.length > 0) {
            try UUPSProxiable(implementation).proxiableUUID() returns (bytes32 slot) {
                validProxiable = slot == IMPLEMENTATION_SLOT;
            } catch {}
        }
        return _row(
            label,
            proxy != implementation && proxy.code.length > 0 && implementation.code.length > 0 && validProxiable
                && address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == implementation
                && vm.load(proxy, ADMIN_SLOT) == bytes32(0) && vm.load(proxy, BEACON_SLOT) == bytes32(0)
                && uint256(vm.load(proxy, INITIALIZATION_SLOT)) == 1
                && uint256(vm.load(implementation, INITIALIZATION_SLOT)) == type(uint64).max
                && IOwnedDisputesComponent(implementation).owner() == address(0)
                && IOwnedDisputesComponent(implementation).pendingOwner() == address(0)
        );
    }

    function _court(
        KlerosCore core,
        uint96 id,
        uint96 parent_,
        DisputesPolicy memory expected,
        address eligibility_,
        uint256 kit
    ) private view returns (uint256) {
        (uint96 parent, uint256 minStake, uint256 alpha, uint256 fee, ICourtEligibility eligible) = core.courts(id);
        KlerosCore.AdditionalCourtParams memory current = core.getCurrentCourtParams(id);
        return _row(
            id == HUMAN ? "Human Disputes parameters" : "Automation Disputes parameters",
            parent == parent_ && minStake == expected.minStake && alpha == expected.alpha
                && fee == expected.feePerKeeper && address(eligible) == eligibility_ && core.isSupported(id, kit)
                && current.hiddenVotes == expected.hiddenVotes
                && current.jurorsForCourtJump == expected.keepersForAppealJump
                && keccak256(abi.encode(current.timesPerPeriod)) == keccak256(abi.encode(_periods(expected)))
        );
    }

    function _checkWeighting(Config memory c, Deployment memory d, Mode mode) private view returns (uint256 failures) {
        SortitionModule sortition = SortitionModule(d.sortition);
        HoneyStakeWeightStrategy weighting = HoneyStakeWeightStrategy(d.weighting);
        IdentityRegistryEligibility eligibility = IdentityRegistryEligibility(d.eligibility);
        IdentityDelegationRegistry delegation = IdentityDelegationRegistry(d.delegationRegistry);
        address expectedIdentities =
            c.identity.useOptimisticIdentityRegistry ? d.optimisticIdentityRegistry : d.identityRegistry;
        failures += _row(
            "Sortition configuration",
            address(sortition.core()) == d.core && address(sortition.rng()) == c.rng
                && sortition.minStakingTime() == c.core.minStakingTime
                && sortition.maxDrawingTime() == c.core.maxDrawingTime
                && sortition.maxStakePerJuror() == c.core.maxStakePerKeeper
                && sortition.maxTotalStaked() == c.core.maxTotalStaked
        );
        failures += _row(
            "Sortition tree branching",
            sortition.treeBranching(0) == c.core.treeBranching && sortition.treeBranching(HUMAN) == c.core.treeBranching
                && (mode == Mode.PreSetup || sortition.treeBranching(AUTOMATION) == c.core.treeBranching)
        );
        failures += _row(
            mode == Mode.PreSetup
                ? "Weighting deferred until setup vote"
                : (_expectsPaused(mode) ? "Weighting installed before stake" : "Stake weighting frozen"),
            address(sortition.stakeWeightStrategy()) == (mode == Mode.PreSetup ? address(0) : d.weighting)
                && (_expectsPaused(mode)
                        ? !sortition.stakingStarted() && sortition.totalStaked() == 0
                        : sortition.stakingStarted())
        );
        failures += _row(
            "Identity weighting policy",
            address(weighting.identityRegistry()) == d.eligibility && weighting.humanCourtId() == HUMAN
                && weighting.automationCourtId() == AUTOMATION && weighting.usesIdentityWeight(HUMAN)
                && weighting.usesIdentityWeight(AUTOMATION) && weighting.effectiveStake(HUMAN, address(0), 100) == 10
        );
        failures += _row(
            "Sortition phase and draws",
            mode == Mode.PostCutover
                || (sortition.phase() == ISortitionModule.Phase.staking
                    && sortition.disputesWithoutJurors() == 0
                    && sortition.randomNumber() == 0)
        );
        failures += _row(
            "Eligibility and consent registry links",
            address(eligibility.identityRegistry()) == expectedIdentities
                && address(eligibility.delegationRegistry()) == d.delegationRegistry
                && eligibility.humanCourtId() == HUMAN && eligibility.automationCourtId() == AUTOMATION
                && address(delegation.identityRegistry()) == expectedIdentities
                && address(delegation.sortition()) == d.sortition
        );
    }

    function _checkIdentityPolicy(
        Config memory c,
        Deployment memory d,
        Mode mode,
        DisputesReadiness.Policy memory policy
    ) private view returns (uint256 failures) {
        bool validPolicy = policy.minimumKeepers > 0 && policy.minimumKeepers <= policy.keepers.length
            && policy.minimumStake > 0;
        for (uint256 i; validPolicy && i < policy.keepers.length; ++i) {
            if (policy.keepers[i] == address(0)) {
                validPolicy = false;
                break;
            }
            for (uint256 j; j < i; ++j) {
                if (policy.keepers[i] == policy.keepers[j]) {
                    validPolicy = false;
                    break;
                }
            }
        }
        failures += _row("Readiness Keeper policy shape", validPolicy);
        if (c.identity.useOptimisticIdentityRegistry || !validPolicy) return failures;

        IdentityRegistry reg = IdentityRegistry(d.identityRegistry);
        bool enrollmentOk = true;
        if (mode == Mode.PreSetup) {
            if (reg.isVerified(c.deployer) || reg.hasUniqueUserId(c.deployer)) enrollmentOk = false;
            for (uint256 i; enrollmentOk && i < policy.keepers.length; ++i) {
                address k = policy.keepers[i];
                if (
                    reg.isVerified(k) || reg.hasUniqueUserId(k)
                        || reg.statusOf(k) != IIdentityRegistry.IdentityStatus.None
                ) {
                    enrollmentOk = false;
                }
            }
            failures += _row("No listed Keepers enrolled before setup", enrollmentOk);
        } else {
            for (uint256 i; enrollmentOk && i < policy.keepers.length; ++i) {
                address k = policy.keepers[i];
                if (
                    !reg.isVerified(k) || !reg.hasUniqueUserId(k) || reg.uniqueUserId(k) != k
                        || reg.statusOf(k) != IIdentityRegistry.IdentityStatus.Verified
                ) {
                    enrollmentOk = false;
                }
            }
            failures += _row("Approved Keepers verified and self-linked", enrollmentOk);
        }
    }

    function _checkStakeRegistry(Config memory c, Deployment memory d, Mode mode)
        private
        view
        returns (uint256 failures)
    {
        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        HoneyApproveAndCallAdapter intents = HoneyApproveAndCallAdapter(d.approveAndCallAdapter);
        failures += _row("StakeRegistry Honey token", address(ledger.stakeToken()) == c.honey);
        if (mode != Mode.PostCutover) {
            failures += _row(
                "StakeRegistry managers and depositors deferred until cutover",
                ledger.managerContextCount() == 0 && ledger.depositorCount() == 0 && ledger.pendingManagerCount() == 0
                    && (mode != Mode.PreSetup || (!ledger.depositsStarted() && ledger.totalDeposited() == 0))
                    && ledger.stakeToken().balanceOf(d.stakeRegistry) >= ledger.totalDeposited()
                    && address(intents.honey()) == c.honey && address(intents.stakeRegistry()) == d.stakeRegistry
                    && address(intents.manager()) == d.contentManager
            );
            return failures;
        }
        failures += _row(
            "Exact StakeRegistry managers",
            ledger.managerContextCount() == (c.identity.useOptimisticIdentityRegistry ? 4 : 1)
                && ledger.contextManager(StakeContext.CONTENT_CHALLENGE) == d.contentManager
                && ledger.contextManager(StakeContext.IDENTITY_BOND) == d.optimisticIdentityRegistry
                && ledger.contextManager(StakeContext.REGISTRY_CHALLENGE_BOND) == d.optimisticIdentityRegistry
                && ledger.contextManager(StakeContext.REGISTRY_RESPONSE_BOND) == d.optimisticIdentityRegistry
        );
        failures += _row(
            "Exact StakeRegistry depositors and token adapter links",
            ledger.depositorCount() == 1 && ledger.depositors(d.approveAndCallAdapter)
                && address(intents.honey()) == c.honey && address(intents.stakeRegistry()) == d.stakeRegistry
                && address(intents.manager()) == d.contentManager
        );
    }

    function _checkApplications(Config memory c, Deployment memory d, Mode mode)
        private
        view
        returns (uint256 failures)
    {
        KlerosOptimisticArbitratorAdapter optimistic = KlerosOptimisticArbitratorAdapter(d.optimisticAdapter);
        KlerosAgreementAdapter agreement = KlerosAgreementAdapter(d.agreementAdapter);
        ContentChallengeManager content = ContentChallengeManager(d.contentManager);
        OptimisticIdentityRegistry identities = OptimisticIdentityRegistry(d.optimisticIdentityRegistry);
        failures += _row(
            "Optimistic adapter immutables",
            address(optimistic.klerosCore()) == d.core && address(optimistic.feeToken()) == c.honey
                && optimistic.openRulingFinalityDelay() == c.executor.finalityDelay
                && keccak256(optimistic.automationCourtExtraData()) == keccak256(_optimisticExtraData(c))
        );
        if (mode != Mode.PostCutover) {
            failures += _row(
                "Optimistic dispute requesters deferred and zero local disputes before cutover",
                optimistic.disputeRequesterCount() == 0 && optimistic.nextLocalDisputeId() == 0
            );
        } else {
            failures += _row(
                "Exact optimistic dispute requesters",
                optimistic.disputeRequesterCount() == (c.identity.useOptimisticIdentityRegistry ? 3 : 2)
                    && optimistic.disputeRequesters(d.executor) && optimistic.disputeRequesters(d.contentManager)
                    && optimistic.disputeRequesters(d.optimisticIdentityRegistry)
                        == c.identity.useOptimisticIdentityRegistry
            );
        }
        failures += _row(
            "Agreement adapter immutables",
            address(agreement.core()) == d.core && address(agreement.honey()) == c.honey
                && agreement.agreement() == c.agreement.app
                && keccak256(agreement.extraData()) == keccak256(_agreementExtraData(c))
        );
        failures += _checkAgreementSetting(c.agreement, d.agreementAdapter, mode);
        failures += _row(
            "Content escrow and intent links",
            address(content.stakeRegistry()) == d.stakeRegistry && address(content.arbitrator()) == d.optimisticAdapter
                && content.responseDuration() == c.content.responseDuration
                && content.sideFundingTarget() == c.content.sideFundingTarget
                && content.treasury() == c.content.treasury
                && (mode != Mode.PostCutover
                        ? content.intentExecutorCount() == 0 && content.nextChallengeId() == 1
                        : content.intentExecutorCount() == 1 && content.intentExecutors(d.approveAndCallAdapter))
        );
        if (c.identity.useOptimisticIdentityRegistry) {
            failures += _row(
                "Optimistic identity bonds and wiring",
                address(identities.stakeRegistry()) == d.stakeRegistry
                    && address(identities.arbitrator()) == d.optimisticAdapter
                    && identities.applicationBond() == c.identity.applicationBond
                    && identities.challengeBond() == c.identity.challengeBond
                    && identities.responseBond() == c.identity.responseBond
                    && identities.challengeDuration() == c.identity.challengeDuration
                    && identities.responseDuration() == c.identity.responseDuration
                    && identities.exitDelay() == c.identity.exitDelay
            );
        } else {
            failures += _row("Optimistic identity registry disabled", d.optimisticIdentityRegistry == address(0));
        }
        OptimisticExecutor executor = OptimisticExecutor(payable(d.executor));
        failures += _row(
            mode != Mode.PostCutover
                ? "Executor agreement deferred and zero actions before cutover"
                : "Executor agreement and arbitrator",
            mode != Mode.PostCutover
                ? executor.nextAgreementId() == 1 && executor.nextActionId() == 1 && executor.nextChallengeId() == 1
                : _executorAgreementMatches(c, d)
        );
    }

    function _executorAgreementMatches(Config memory c, Deployment memory d) private view returns (bool) {
        OptimisticExecutor executor = OptimisticExecutor(payable(d.executor));
        (bool ok, bytes memory terms) = d.executor.staticcall(abi.encodeWithSignature("agreements(uint256)", 1));
        ExecutorSettings memory settings = c.executor;
        return ok && executor.nextAgreementId() == 2
            && keccak256(terms)
                == keccak256(
                abi.encode(
                c.honey,
                d.optimisticAdapter,
                settings.submitterBond,
                settings.challengerBond,
                settings.challengeDuration,
                settings.responseDuration,
                settings.executionWindow,
                settings.metadataURI,
                true
            )
            );
    }

    function _checkAgreementSetting(AgreementSettings memory c, address adapter, Mode mode)
        private
        view
        returns (uint256 failures)
    {
        IDisputesAgreementSettings app = IDisputesAgreementSettings(c.app);
        uint256 id = app.getCurrentSettingId();
        (address arbitrator, address cashier, string memory title, bytes memory content) = app.getSetting(id);
        if (mode != Mode.PostCutover) {
            return _row(
                "Agreement remains on the incumbent setting",
                arbitrator != adapter
                    && (c.previousArbitrator == address(0)
                        || (id == c.previousSettingId && arbitrator == c.previousArbitrator))
            );
        }
        failures += _row(
            "Current Agreement setting and disabled cashier",
            arbitrator == adapter && cashier == address(0) && keccak256(bytes(title)) == keccak256(bytes(c.title))
                && keccak256(content) == keccak256(c.content)
        );
        if (c.previousArbitrator != address(0)) {
            (address previous,,,) = app.getSetting(c.previousSettingId);
            failures += _row(
                "Prior Agreement setting preserved", id > c.previousSettingId && previous == c.previousArbitrator
            );
        }
    }

    function _noDeployerOrEoaRoles(Config memory c, Deployment memory d, Mode mode) private view returns (bool) {
        if (c.dao.code.length == 0 || c.deployer == c.dao) return false;
        KlerosCore core = KlerosCore(payable(d.core));
        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        KlerosOptimisticArbitratorAdapter optimistic = KlerosOptimisticArbitratorAdapter(d.optimisticAdapter);
        ContentChallengeManager content = ContentChallengeManager(d.contentManager);
        IDisputesRandomnessGovernance rng = IDisputesRandomnessGovernance(c.rng);

        if (
            core.guardian() == c.deployer || core.arbitrableWhitelist(c.deployer) || ledger.depositors(c.deployer)
                || optimistic.disputeRequesters(c.deployer) || content.intentExecutors(c.deployer)
                || rng.owner() == c.deployer || rng.consumer() == c.deployer
        ) return false;

        if (mode != Mode.PreSetup) {
            if (
                d.approveAndCallAdapter.code.length == 0 || d.contentManager.code.length == 0
                    || d.executor.code.length == 0 || d.optimisticAdapter.code.length == 0
                    || d.agreementAdapter.code.length == 0 || d.sortition.code.length == 0
            ) return false;
            if (c.identity.useOptimisticIdentityRegistry && d.optimisticIdentityRegistry.code.length == 0) {
                return false;
            }
        }
        return true;
    }

    function _checkFreshState(Deployment memory d, Mode mode) private view returns (uint256 failures) {
        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        failures += _row(
            "Backed StakeRegistry deposits and no scheduled managers",
            ledger.stakeToken().balanceOf(d.stakeRegistry) >= ledger.totalDeposited()
                && ledger.pendingManagerCount() == 0
        );
        uint256 expectedCourts = mode == Mode.PreSetup ? 2 : 3;
        failures += _row(
            mode == Mode.PreSetup ? "Two initial core policies before setup" : "Three configured core policies",
            uint256(vm.load(d.core, COURTS_SLOT)) == expectedCourts
        );
        SortitionModule sortition = SortitionModule(d.sortition);
        failures += _row(
            "No delayed stake before activation",
            sortition.delayedStakeReadIndex() == 1 && sortition.delayedStakeWriteIndex() == 0
        );
    }

    function _row(string memory label, bool passed) private pure returns (uint256) {
        console2.log(string.concat("| ", label, passed ? " | PASS |" : " | FAIL |"));
        return passed ? 0 : 1;
    }
}
