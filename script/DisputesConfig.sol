// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";

interface IDisputesAgreementSettings {
    function getCurrentSettingId() external view returns (uint256);
    function getSetting(uint256 id)
        external
        view
        returns (address arbitrator, address cashier, string memory, bytes memory);
    function changeSetting(address arbitrator, bool enableCashier, string calldata title, bytes calldata content)
        external;
}

interface IDisputesRandomnessGovernance {
    function owner() external view returns (address);
    function consumer() external view returns (address);
    function changeConsumer(address consumer_) external;
}

abstract contract DisputesConfig is Script {
    // Foundry decodes JSON object members in alphabetical order.
    struct CoreSettings {
        uint256 automationKeepers;
        uint256 classicKit;
        uint64 feeRate;
        uint8 feeRateDecimals;
        uint256 humanKeepers;
        uint256 maxDrawingTime;
        uint256 maxStakePerKeeper;
        uint256 maxTotalStaked;
        uint256 minStakingTime;
        uint256 treeBranching;
    }

    struct DisputesPolicy {
        uint256 alpha;
        uint256 feePerKeeper;
        bool hiddenVotes;
        uint256 keepersForAppealJump;
        uint256 minStake;
        uint256[] periods;
    }

    struct IdentitySettings {
        uint256 applicationBond;
        uint256 challengeBond;
        uint64 challengeDuration;
        uint64 exitDelay;
        uint256 responseBond;
        uint64 responseDuration;
        bool useOptimisticIdentityRegistry;
    }

    struct ExecutorSettings {
        uint64 challengeDuration;
        uint256 challengerBond;
        uint64 executionWindow;
        uint64 finalityDelay;
        string metadataURI;
        uint64 responseDuration;
        uint256 submitterBond;
    }

    struct ContentSettings {
        uint64 responseDuration;
        uint256 sideFundingTarget;
        address treasury;
    }

    struct AgreementSettings {
        address app;
        bytes content;
        address previousArbitrator;
        uint256 previousSettingId;
        string title;
    }

    struct Config {
        AgreementSettings agreement;
        DisputesPolicy automation;
        uint256 chainId;
        ContentSettings content;
        CoreSettings core;
        address dao;
        address deployer;
        ExecutorSettings executor;
        address guardian;
        address honey;
        DisputesPolicy human;
        IdentitySettings identity;
        address rng;
        address wrappedNative;
    }

    struct Deployment {
        address agreementAdapter;
        address approveAndCallAdapter;
        address contentManager;
        address core;
        address coreImplementation;
        address delegationRegistry;
        address disputeKit;
        address disputeKitImplementation;
        address eligibility;
        address executor;
        address identityRegistry;
        address optimisticAdapter;
        address optimisticIdentityRegistry;
        address ratesConverter;
        address readinessGuard;
        address sortition;
        address sortitionImplementation;
        address stakeRegistry;
        address weighting;
    }

    uint96 internal constant HUMAN = 1;
    uint96 internal constant AUTOMATION = 2;
    error InvalidConfig(string field);

    function serializeDeployment(Deployment memory deployment) public pure returns (string memory) {
        return vm.serializeJsonType(
            "Deployment(address agreementAdapter,address approveAndCallAdapter,address contentManager,"
            "address core,address coreImplementation,address delegationRegistry,address disputeKit,"
            "address disputeKitImplementation,address eligibility,address executor,address identityRegistry,"
            "address optimisticAdapter,address optimisticIdentityRegistry,address ratesConverter,address readinessGuard,"
            "address sortition,address sortitionImplementation,address stakeRegistry,address weighting)",
            abi.encode(deployment)
        );
    }

    function readConfig(string memory path) public view returns (Config memory config) {
        config = abi.decode(vm.parseJson(vm.readFile(path)), (Config));
        if (config.chainId != block.chainid) revert InvalidConfig("chainId");
        if (config.dao.code.length == 0 || config.guardian != config.dao) revert InvalidConfig("dao/guardian");
        if (config.deployer == address(0) || config.deployer == config.dao) revert InvalidConfig("deployer");
        if (config.honey.code.length == 0 || config.wrappedNative.code.length == 0) {
            revert InvalidConfig("token addresses");
        }
        if (config.agreement.app.code.length == 0) revert InvalidConfig("agreement.app");
        if (config.rng.code.length == 0 || IDisputesRandomnessGovernance(config.rng).owner() != config.dao) {
            revert InvalidConfig("rng owner");
        }
        CoreSettings memory core = config.core;
        if (
            core.classicKit != 1 || core.humanKeepers == 0 || core.automationKeepers == 0 || core.feeRate == 0
                || core.feeRateDecimals > 18 || core.minStakingTime == 0 || core.maxDrawingTime == 0
                || core.treeBranching < 2 || core.maxTotalStaked < core.maxStakePerKeeper
                || core.maxStakePerKeeper < config.automation.minStake
        ) revert InvalidConfig("core");
        if (config.automation.minStake < config.human.minStake) revert InvalidConfig("automation.minStake");
        _validatePolicy(config.human);
        _validatePolicy(config.automation);
        if (
            config.identity.applicationBond == 0 || config.identity.challengeBond == 0
                || config.identity.responseBond == 0 || config.content.sideFundingTarget == 0
                || config.content.responseDuration == 0 || config.content.treasury == address(0)
        ) revert InvalidConfig("bonds/content");
        uint256 quote =
            (config.automation.feePerKeeper * core.automationKeepers * 10 ** core.feeRateDecimals) / core.feeRate;
        if (!_feeWithinBonds(config, quote)) revert InvalidConfig("round-zero fee exceeds bond");
    }

    // Fresh signer, one transaction per CREATE or state-changing setup call.
    function expectedDeployNonce(bool optimisticIdentityEnabled) public pure returns (uint64) {
        // Core deployment (8), protocol setup (15), core wiring (8), ownership nominations (8), and the readiness guard (1).
        // Optional identity deployment adds its CREATE, three context assignments and one requester assignment.
        return optimisticIdentityEnabled ? 45 : 40;
    }

    function _feeWithinBonds(Config memory config, uint256 fee) internal pure returns (bool) {
        if (
            fee == 0 || fee > config.executor.submitterBond || fee > config.executor.challengerBond
                || fee > config.content.sideFundingTarget
        ) return false;
        if (!config.identity.useOptimisticIdentityRegistry) return true;
        return fee <= config.identity.applicationBond && fee <= config.identity.challengeBond
            && fee <= config.identity.responseBond;
    }

    function _validatePolicy(DisputesPolicy memory policy) private pure {
        if (
            policy.periods.length != 4 || policy.minStake == 0 || policy.alpha == 0 || policy.alpha > 10_000
                || policy.feePerKeeper == 0 || policy.keepersForAppealJump == 0
        ) revert InvalidConfig("disputes policy");
    }

    function _periods(DisputesPolicy memory policy) internal pure returns (uint256[4] memory) {
        return [policy.periods[0], policy.periods[1], policy.periods[2], policy.periods[3]];
    }

    function _optimisticExtraData(Config memory config) internal pure returns (bytes memory) {
        return abi.encode(uint256(AUTOMATION), config.core.automationKeepers, config.core.classicKit);
    }

    function _agreementExtraData(Config memory config) internal pure returns (bytes memory) {
        return abi.encode(uint256(HUMAN), config.core.humanKeepers, config.core.classicKit);
    }
}
