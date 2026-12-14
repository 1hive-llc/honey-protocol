// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/console2.sol";
import {IERC20 as CoreToken, IERC721, KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {RatesConverter} from "../vendor/kleros-v2/contracts/src/arbitration/RatesConverter.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {DisputeKitClassic} from "../vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol";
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
        vm.startBroadcast(config.deployer);
        _deployCore(config, deployment);
        _deployProtocol(config, deployment);
        deployment.readinessGuard = address(new DisputesReadiness());
        vm.stopBroadcast();
        console2.log(serializeDeployment(deployment));
    }

    function _deployCore(Config memory config, Deployment memory d) private {
        d.coreImplementation = address(new KlerosCore());
        d.sortitionImplementation = address(new SortitionModule());
        d.disputeKitImplementation = address(new DisputeKitClassic());
        d.ratesConverter = address(
            new RatesConverter(config.dao, CoreToken(config.honey), config.core.feeRate, config.core.feeRateDecimals)
        );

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
                        config.dao,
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
                abi.encodeCall(DisputeKitClassic.initialize, (config.dao, predicted, config.wrappedNative))
            )
        );
        DisputesPolicy memory human = config.human;
        d.core = address(
            new KlerosCoreProxy(
                d.coreImplementation,
                abi.encodeCall(
                    KlerosCore.initialize,
                    (
                        payable(config.dao),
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
        StakeRegistry ledger = new StakeRegistry(honey, config.dao);
        d.stakeRegistry = address(ledger);

        KlerosOptimisticArbitratorAdapter arbitrator = new KlerosOptimisticArbitratorAdapter(
            IKlerosCoreForOptimisticAdapter(d.core),
            honey,
            _optimisticExtraData(config),
            config.executor.finalityDelay,
            config.dao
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

        d.executor = address(new OptimisticExecutor(config.dao));
        ContentChallengeManager content = new ContentChallengeManager(
            ledger,
            arbitrator,
            config.content.treasury,
            config.content.sideFundingTarget,
            config.content.responseDuration,
            config.dao
        );
        d.contentManager = address(content);
        d.approveAndCallAdapter = address(new HoneyApproveAndCallAdapter(honey, ledger, content));
        d.agreementAdapter = address(
            new KlerosAgreementAdapter(
                IKlerosAgreementCore(d.core), honey, config.agreement.app, _agreementExtraData(config)
            )
        );
    }
}
