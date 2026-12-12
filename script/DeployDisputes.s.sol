// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {IERC20 as CoreToken, IERC721, KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {RatesConverter} from "../vendor/kleros-v2/contracts/src/arbitration/RatesConverter.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {DisputeKitClassic} from "../vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol";
import {ICourtEligibility} from "../vendor/kleros-v2/contracts/src/arbitration/interfaces/ICourtEligibility.sol";
import {IDisputeKit} from "../vendor/kleros-v2/contracts/src/arbitration/interfaces/IDisputeKit.sol";
import {ISortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/interfaces/ISortitionModule.sol";
import {HoneyStakeWeightStrategy} from "../vendor/kleros-v2/contracts/src/honey/HoneyStakeWeightStrategy.sol";
import {
    KlerosCoreProxy,
    SortitionModuleProxy,
    DisputeKitClassicProxy
} from "../vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol";
import {IRNG} from "../vendor/kleros-v2/contracts/src/rng/IRNG.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {IdentityRegistryEligibility} from "../src/court/IdentityRegistryEligibility.sol";
import {IdentityDelegationRegistry, IDelegationStakeLookup} from "../src/identity/IdentityDelegationRegistry.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {IIdentityRegistry} from "../src/identity/IIdentityRegistry.sol";
import {OptimisticIdentityRegistry} from "../src/identity/OptimisticIdentityRegistry.sol";
import {IKlerosAgreementCore, KlerosAgreementAdapter} from "../src/optimistic/KlerosAgreementAdapter.sol";
import {
    IKlerosCoreForOptimisticAdapter,
    KlerosOptimisticArbitratorAdapter
} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {DisputesReadiness} from "./cutover/DisputesReadiness.sol";
import {DisputesConfig} from "./DisputesConfig.sol";

contract DeployDisputes is DisputesConfig {
    function run() external returns (Deployment memory) {
        return deploy(vm.envString("DISPUTES_CONFIG"));
    }

    function deploy(string memory path) public returns (Deployment memory deployment) {
        Config memory config = readConfig(path);
        if (vm.getNonce(config.deployer) != 0) revert InvalidConfig("deployer nonce must start at zero");
        vm.startBroadcast(config.deployer);
        _deployCore(config, deployment);
        _deployProtocol(config, deployment);
        _wireCore(config, deployment);
        _proposeHandover(config.dao, deployment);
        deployment.readinessGuard = address(new DisputesReadiness());
        vm.stopBroadcast();
        if (vm.getNonce(config.deployer) != expectedDeployNonce(config.identity.useOptimisticIdentityRegistry)) {
            revert InvalidConfig("deployer nonce differs from transaction count");
        }
        console2.log(serializeDeployment(deployment));
    }

    function _deployCore(Config memory config, Deployment memory d) private {
        d.coreImplementation = address(new KlerosCore());
        d.sortitionImplementation = address(new SortitionModule());
        d.disputeKitImplementation = address(new DisputeKitClassic());
        d.ratesConverter = address(new RatesConverter());
        RatesConverter(d.ratesConverter)
            .changeCurrencyRates(CoreToken(config.honey), config.core.feeRate, config.core.feeRateDecimals);

        // Exactly three consecutive CREATE transactions. The first two initializers
        // point at the third address, and the third creates its trees in the first.
        KlerosCore predicted =
            KlerosCore(payable(vm.computeCreateAddress(config.deployer, uint256(vm.getNonce(config.deployer)) + 2)));
        d.sortition = address(
            new SortitionModuleProxy(
                d.sortitionImplementation,
                abi.encodeCall(
                    SortitionModule.initialize,
                    (
                        config.deployer,
                        predicted,
                        config.core.minStakingTime,
                        config.core.maxDrawingTime,
                        IRNG(config.rng),
                        config.core.maxStakePerKeeper,
                        config.core.maxTotalStaked
                    )
                )
            )
        );
        d.disputeKit = address(
            new DisputeKitClassicProxy(
                d.disputeKitImplementation,
                abi.encodeCall(DisputeKitClassic.initialize, (config.deployer, predicted, config.wrappedNative))
            )
        );
        DisputesPolicy memory human = config.human;
        d.core = address(
            new KlerosCoreProxy(
                d.coreImplementation,
                abi.encodeCall(
                    KlerosCore.initialize,
                    (
                        payable(config.deployer),
                        config.guardian,
                        CoreToken(address(0)),
                        address(0),
                        IDisputeKit(d.disputeKit),
                        human.hiddenVotes,
                        [human.minStake, human.alpha, human.feePerKeeper, human.keepersForAppealJump],
                        _periods(human),
                        abi.encode(config.core.treeBranching),
                        ISortitionModule(d.sortition),
                        config.wrappedNative,
                        IERC721(address(0)),
                        RatesConverter(d.ratesConverter)
                    )
                )
            )
        );
        if (d.core != address(predicted)) revert InvalidConfig("core proxy address");
    }

    function _deployProtocol(Config memory config, Deployment memory d) private {
        IERC20 honey = IERC20(config.honey);
        StakeRegistry ledger = new StakeRegistry(honey, config.deployer);
        d.stakeRegistry = address(ledger);

        KlerosOptimisticArbitratorAdapter arbitrator = new KlerosOptimisticArbitratorAdapter(
            IKlerosCoreForOptimisticAdapter(d.core),
            honey,
            _optimisticExtraData(config),
            config.executor.finalityDelay,
            config.deployer
        );
        d.optimisticAdapter = address(arbitrator);
        if (config.identity.useOptimisticIdentityRegistry) {
            OptimisticIdentityRegistry optimisticIdentities = new OptimisticIdentityRegistry(
                ledger,
                arbitrator,
                config.identity.applicationBond,
                config.identity.challengeBond,
                config.identity.responseBond,
                config.identity.challengeDuration,
                config.identity.responseDuration,
                config.identity.exitDelay
            );
            d.optimisticIdentityRegistry = address(optimisticIdentities);
            ledger.setManager(StakeContext.IDENTITY_BOND, d.optimisticIdentityRegistry);
            ledger.setManager(StakeContext.REGISTRY_CHALLENGE_BOND, d.optimisticIdentityRegistry);
            ledger.setManager(StakeContext.REGISTRY_RESPONSE_BOND, d.optimisticIdentityRegistry);
            arbitrator.setDisputeRequester(d.optimisticIdentityRegistry, true);
        }
        d.identityRegistry = address(new IdentityRegistry(config.dao));
        IIdentityRegistry selectedRegistry = IIdentityRegistry(
            config.identity.useOptimisticIdentityRegistry ? d.optimisticIdentityRegistry : d.identityRegistry
        );
        IdentityDelegationRegistry delegation =
            new IdentityDelegationRegistry(selectedRegistry, IDelegationStakeLookup(d.sortition));
        d.delegationRegistry = address(delegation);
        d.eligibility = address(new IdentityRegistryEligibility(selectedRegistry, delegation, HUMAN, AUTOMATION));
        d.weighting = address(new HoneyStakeWeightStrategy(HUMAN, AUTOMATION, d.eligibility));

        OptimisticExecutor executor = new OptimisticExecutor(config.deployer);
        d.executor = address(executor);
        executor.createAgreement(
            honey,
            arbitrator,
            config.executor.submitterBond,
            config.executor.challengerBond,
            config.executor.challengeDuration,
            config.executor.responseDuration,
            config.executor.executionWindow,
            config.executor.metadataURI
        );
        ContentChallengeManager content = new ContentChallengeManager(
            ledger,
            arbitrator,
            config.content.treasury,
            config.content.sideFundingTarget,
            config.content.responseDuration,
            config.deployer
        );
        d.contentManager = address(content);
        d.approveAndCallAdapter = address(new HoneyApproveAndCallAdapter(honey, ledger, content));
        content.setIntentExecutor(d.approveAndCallAdapter, true);
        ledger.setDepositor(d.approveAndCallAdapter, true);
        ledger.setManager(StakeContext.CONTENT_CHALLENGE, d.contentManager);
        arbitrator.setDisputeRequester(d.contentManager, true);
        arbitrator.setDisputeRequester(d.executor, true);
    }

    function _wireCore(Config memory config, Deployment memory d) private {
        KlerosCore core = KlerosCore(payable(d.core));
        SortitionModule(d.sortition).changeStakeWeightStrategy(HoneyStakeWeightStrategy(d.weighting));
        DisputesPolicy memory policy = config.human;
        ICourtEligibility eligibility = ICourtEligibility(d.eligibility);
        core.changeCourtParameters(
            HUMAN,
            policy.hiddenVotes,
            policy.minStake,
            policy.alpha,
            policy.feePerKeeper,
            policy.keepersForAppealJump,
            _periods(policy),
            eligibility
        );
        policy = config.automation;
        uint256[] memory kits = new uint256[](1);
        kits[0] = config.core.classicKit;
        core.createCourt(
            HUMAN,
            policy.hiddenVotes,
            policy.minStake,
            policy.alpha,
            policy.feePerKeeper,
            policy.keepersForAppealJump,
            _periods(policy),
            abi.encode(config.core.treeBranching),
            kits,
            eligibility
        );
        core.changePinakion(CoreToken(config.honey));
        core.changeAcceptedFeeTokens(CoreToken(config.honey), true);
        d.agreementAdapter = address(
            new KlerosAgreementAdapter(
                IKlerosAgreementCore(d.core), IERC20(config.honey), config.agreement.app, _agreementExtraData(config)
            )
        );
        core.changeArbitrableWhitelist(d.optimisticAdapter, true);
        core.changeArbitrableWhitelist(d.agreementAdapter, true);
    }

    function _proposeHandover(address dao, Deployment memory d) private {
        KlerosCore(payable(d.core)).changeOwner(payable(dao));
        SortitionModule(d.sortition).changeOwner(dao);
        DisputeKitClassic(d.disputeKit).changeOwner(payable(dao));
        RatesConverter(d.ratesConverter).changeOwner(dao);
        StakeRegistry(d.stakeRegistry).transferOwnership(dao);
        OptimisticExecutor(payable(d.executor)).transferOwnership(dao);
        KlerosOptimisticArbitratorAdapter(d.optimisticAdapter).transferOwnership(dao);
        ContentChallengeManager(d.contentManager).transferOwnership(dao);
    }
}
