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
import {DisputeKitClassic} from "../vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol";
import {HoneyStakeWeightStrategy} from "../vendor/kleros-v2/contracts/src/honey/HoneyStakeWeightStrategy.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {IdentityRegistryEligibility} from "../src/court/IdentityRegistryEligibility.sol";
import {IdentityDelegationRegistry} from "../src/identity/IdentityDelegationRegistry.sol";
import {OptimisticIdentityRegistry} from "../src/identity/OptimisticIdentityRegistry.sol";
import {KlerosAgreementAdapter} from "../src/optimistic/KlerosAgreementAdapter.sol";
import {KlerosOptimisticArbitratorAdapter} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {IOptimisticArbitrator} from "../src/optimistic/IOptimisticArbitrator.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "./DisputesConfig.sol";

interface IOwnedDisputesComponent {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
}

contract CheckDisputes is DisputesConfig {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant INITIALIZATION_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a0e;

    error DisputesChecksFailed(uint256 failures);

    function run() external view {
        Deployment memory d = abi.decode(vm.parseJson(vm.readFile(vm.envString("DISPUTES_ADDRESSES"))), (Deployment));
        check(vm.envString("DISPUTES_CONFIG"), d);
    }

    function check(string memory path, Deployment memory d) public view {
        Config memory config = readConfig(path);
        console2.log("| Check | Result |");
        console2.log("| --- | --- |");
        uint256 failures = _checkOwners(config, d) + _checkCore(config, d) + _checkWeighting(config, d)
            + _checkStakeRegistry(config, d) + _checkApplications(config, d);
        if (failures != 0) revert DisputesChecksFailed(failures);
    }

    function _checkOwners(Config memory c, Deployment memory d) private view returns (uint256 failures) {
        failures += _owner("Core owner", d.core, c.dao);
        failures += _owner("Sortition owner", d.sortition, c.dao);
        failures += _owner("Classic dispute kit owner", d.disputeKit, c.dao);
        failures += _owner("Rates converter owner", d.ratesConverter, c.dao);
        failures += _owner("StakeRegistry owner", d.stakeRegistry, c.dao);
        failures += _owner("Identity registry owner", d.identityRegistry, c.dao);
        failures += _owner("Optimistic executor owner", d.executor, c.dao);
        failures += _owner("Optimistic adapter owner", d.optimisticAdapter, c.dao);
        failures += _owner("Content challenge owner", d.contentManager, c.dao);
        failures += _row("Core guardian", KlerosCore(payable(d.core)).guardian() == c.guardian && c.guardian == c.dao);
        failures += _row(
            "Randomness owner and consumer",
            IDisputesRandomnessGovernance(c.rng).owner() == c.dao
                && IDisputesRandomnessGovernance(c.rng).consumer() == d.sortition
        );
    }

    function _owner(string memory label, address target, address dao) private view returns (uint256) {
        IOwnedDisputesComponent owned = IOwnedDisputesComponent(target);
        return _row(label, target.code.length > 0 && owned.owner() == dao && owned.pendingOwner() == address(0));
    }

    function _checkCore(Config memory c, Deployment memory d) private view returns (uint256 failures) {
        KlerosCore core = KlerosCore(payable(d.core));
        DisputeKitClassic kit = DisputeKitClassic(d.disputeKit);
        CoreToken honey = CoreToken(c.honey);
        failures += _proxy("Core proxy and implementation initialization", d.core, d.coreImplementation);
        failures += _proxy("Sortition proxy and implementation initialization", d.sortition, d.sortitionImplementation);
        failures += _proxy(
            "Classic kit proxy and implementation initialization", d.disputeKit, d.disputeKitImplementation
        );
        failures += _row(
            "Core readiness",
            !core.paused() && !core.arbitrationPaused() && core.arbitrationPauseGracePeriodEnd() < block.timestamp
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
        failures += _court(core, HUMAN, 0, c.human, d.eligibility, c.core.classicKit);
        failures += _court(core, AUTOMATION, HUMAN, c.automation, d.eligibility, c.core.classicKit);
        failures += _row(
            "Honey staking and fee token", address(core.pinakion()) == c.honey && core.acceptedFeeTokens(honey)
        );
        (uint64 rate, uint8 decimals) = RatesConverter(d.ratesConverter).currencyRates(honey);
        failures += _row("Fee conversion rate", rate == c.core.feeRate && decimals == c.core.feeRateDecimals);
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
            failures += _row(
                "Content challenge can cover its arbitration fee",
                optimisticQuote / 2 + optimisticQuote % 2 <= c.content.sideFundingTarget
            );
            uint256 balance = KlerosOptimisticArbitratorAdapter(d.optimisticAdapter).feePotBalance();
            failures += _row("Sponsored arbitration balance", balance >= c.minimumFeePot && balance >= optimisticQuote);
            console2.log("Sponsored balance in Honey base units", balance);
        } else {
            failures += _row("Fee quotes require a valid rate", false);
        }
        failures += _row(
            "Exact Core arbitrable allowlist",
            core.arbitrableWhitelistEnabled() && core.arbitrableWhitelistCount() == 2
                && d.optimisticAdapter != d.agreementAdapter && core.arbitrableWhitelist(d.optimisticAdapter)
                && core.arbitrableWhitelist(d.agreementAdapter)
        );
    }

    function _proxy(string memory label, address proxy, address implementation) private view returns (uint256) {
        return _row(
            label,
            proxy != implementation && proxy.code.length > 0 && implementation.code.length > 0
                && address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == implementation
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

    function _checkWeighting(Config memory c, Deployment memory d) private view returns (uint256 failures) {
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
                && sortition.treeBranching(AUTOMATION) == c.core.treeBranching
        );
        failures += _row(
            "Weighting installed before stake",
            address(sortition.stakeWeightStrategy()) == d.weighting && !sortition.stakingStarted()
                && sortition.totalStaked() == 0
        );
        failures += _row(
            "Identity weighting policy",
            address(weighting.identityRegistry()) == d.eligibility && weighting.humanCourtId() == HUMAN
                && weighting.automationCourtId() == AUTOMATION && weighting.usesIdentityWeight(HUMAN)
                && weighting.usesIdentityWeight(AUTOMATION) && weighting.effectiveStake(HUMAN, address(0), 100) == 10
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

    function _checkStakeRegistry(Config memory c, Deployment memory d) private view returns (uint256 failures) {
        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        HoneyApproveAndCallAdapter intents = HoneyApproveAndCallAdapter(d.approveAndCallAdapter);
        failures += _row("StakeRegistry Honey token", address(ledger.stakeToken()) == c.honey);
        failures += _row(
            "Exact StakeRegistry managers",
            ledger.managerContextCount() == 4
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

    function _checkApplications(Config memory c, Deployment memory d) private view returns (uint256 failures) {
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
        failures += _row(
            "Exact optimistic dispute requesters",
            optimistic.disputeRequesterCount() == 3 && optimistic.disputeRequesters(d.executor)
                && optimistic.disputeRequesters(d.optimisticIdentityRegistry)
                && optimistic.disputeRequesters(d.contentManager)
        );
        failures += _row(
            "Agreement adapter immutables",
            address(agreement.core()) == d.core && address(agreement.honey()) == c.honey
                && agreement.agreement() == c.agreement.app
                && keccak256(agreement.extraData()) == keccak256(_agreementExtraData(c))
        );
        failures += _checkAgreementSetting(c.agreement, d.agreementAdapter);
        failures += _row(
            "Content escrow and intent links",
            address(content.stakeRegistry()) == d.stakeRegistry && address(content.arbitrator()) == d.optimisticAdapter
                && content.responseDuration() == c.content.responseDuration
                && content.sideFundingTarget() == c.content.sideFundingTarget
                && content.treasury() == c.content.treasury && content.intentExecutorCount() == 1
                && content.intentExecutors(d.approveAndCallAdapter)
        );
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
        OptimisticExecutor executor = OptimisticExecutor(payable(d.executor));
        (
            IERC20 bondToken,
            IOptimisticArbitrator arbitrator,
            uint256 submitterBond,
            uint256 challengerBond,
            uint64 challengeDuration,
            uint64 responseDuration,
            uint64 executionWindow,
            string memory metadata,
            bool enabled
        ) = executor.agreements(1);
        failures += _row(
            "Executor agreement and arbitrator",
            executor.nextAgreementId() == 2 && enabled && address(bondToken) == c.honey
                && address(arbitrator) == d.optimisticAdapter && submitterBond == c.executor.submitterBond
                && challengerBond == c.executor.challengerBond && challengeDuration == c.executor.challengeDuration
                && responseDuration == c.executor.responseDuration && executionWindow == c.executor.executionWindow
                && keccak256(bytes(metadata)) == keccak256(bytes(c.executor.metadataURI))
        );
    }

    function _checkAgreementSetting(AgreementSettings memory c, address adapter)
        private
        view
        returns (uint256 failures)
    {
        IDisputesAgreementSettings app = IDisputesAgreementSettings(c.app);
        uint256 id = app.getCurrentSettingId();
        (address arbitrator, address cashier, string memory title, bytes memory content) = app.getSetting(id);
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

    function _row(string memory label, bool passed) private pure returns (uint256) {
        console2.log(string.concat("| ", label, passed ? " | PASS |" : " | FAIL |"));
        return passed ? 0 : 1;
    }
}
