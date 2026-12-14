// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {DisputesConfig, IDisputesAgreementSettings} from "../script/DisputesConfig.sol";
import {DeployDisputes} from "../script/DeployDisputes.s.sol";
import {CheckDisputes} from "../script/CheckDisputes.s.sol";
import {DisputesReadiness} from "../script/cutover/DisputesReadiness.sol";
import {BuildDisputesCutover} from "../script/cutover/BuildDisputesCutover.s.sol";
import {KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {BlockHashRNG} from "../vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {KlerosAgreementAdapter} from "../src/optimistic/KlerosAgreementAdapter.sol";
import {IERC20} from "../src/token/IERC20.sol";

interface IRehearsalAgreement is IDisputesAgreementSettings {
    function sign(uint256 setting) external;
    function challengeAction(uint256 action, uint256 offer, bool finished, bytes calldata context) external;
    function disputeAction(uint256 action, bool finished) external;
    function resolve(uint256 disputeId) external;
    function getDisputableInfo(address app) external view returns (bool activated, uint256 requirement);
    function getCollateralRequirement(address app, uint256 requirement)
        external
        view
        returns (address token, uint64 challengeDuration, uint256 submitter, uint256 challenger);
    function getAction(uint256 id)
        external
        view
        returns (
            address app,
            uint256 appId,
            uint256 requirement,
            uint256 setting,
            address submitter,
            bool closed,
            bytes memory context,
            uint256 challenge,
            bool challenged
        );
    function getChallenge(uint256 id)
        external
        view
        returns (
            uint256 action,
            address challenger,
            uint64 endDate,
            bytes memory context,
            uint256 offer,
            uint8 state,
            bool submitterFinishedEvidence,
            bool challengerFinishedEvidence,
            uint256 disputeId,
            uint256 ruling
        );
}

interface IRehearsalDecision {
    function newVote(bytes calldata script, bytes calldata context) external returns (uint256);
    function vote(uint256 id, bool support) external;
    function canExecute(uint256 id) external view returns (bool);
    function executeVote(uint256 id, bytes calldata script) external;
    function getSetting(uint256 id)
        external
        view
        returns (
            uint64 voteTime,
            uint64 supportRequired,
            uint64 quorum,
            uint64 delegationPeriod,
            uint64 quietEnding,
            uint64 quietExtension,
            uint64 executionDelay
        );
    function getVote(uint256 id)
        external
        view
        returns (
            uint256 yea,
            uint256 nay,
            uint256 power,
            uint64 startDate,
            uint64 snapshotBlock,
            uint8 status,
            uint256 setting,
            uint256 actionId,
            uint64 pausedAt,
            uint64 pauseDuration,
            uint64 quietExtension,
            uint8 quietSupport,
            bytes32 scriptHash
        );
}

interface IRehearsalStaking {
    function stake(uint256 amount, bytes calldata data) external;
    function allowManager(address manager, uint256 amount, bytes calldata data) external;
    function lockedBalanceOf(address account) external view returns (uint256);
}

contract GnosisDisputesCutoverRehearsal is Test {
    string private configPath;

    IRehearsalAgreement private agreement;
    IRehearsalDecision private decision;
    IRehearsalStaking private staking;
    IERC20 private honey;
    address private pool;
    address private submitter;
    address private challenger;
    address private keeper;
    uint256 private submitterCollateral;
    uint256 private previousSetting;
    BuildDisputesCutover.Legacy private legacy;

    function testRehearseCutoverOnGnosisFork() public {
        if (!vm.envOr("GNOSIS_CUTOVER_REHEARSAL", false)) {
            vm.skip(true);
            return;
        }
        assertEq(block.chainid, 100);
        configPath = vm.envString("CUTOVER_REHEARSAL_CONFIG");
        _readLegacy();
        _rampParticipants();
        DisputesConfig.Config memory config = new DeployDisputes().readConfig(configPath);
        DisputesConfig.Deployment memory d =
            abi.decode(vm.parseJson(vm.readFile(vm.envString("DISPUTES_ADDRESSES"))), (DisputesConfig.Deployment));
        console2.log("PASS loaded stack deployed on loopback Anvil");
        DisputesReadiness.Policy memory policy;
        policy.keepers = new address[](1);
        policy.keepers[0] = keeper;
        policy.minimumKeepers = 1;
        policy.minimumStake = config.human.minStake;

        string memory forkUrl = vm.envString("CUTOVER_FORK_URL");
        uint256 setupBlock = vm.envUint("CUTOVER_SETUP_BLOCK");
        uint256 enableBlock = vm.envUint("CUTOVER_ENABLE_BLOCK");
        uint256 switchBlock = vm.envUint("CUTOVER_SWITCH_BLOCK");

        vm.createSelectFork(forkUrl, setupBlock);
        BuildDisputesCutover builder = new BuildDisputesCutover();
        CheckDisputes checker = new CheckDisputes();
        _rampParticipants();
        checker.check(configPath, d, CheckDisputes.Mode.PreSetup, policy);
        BuildDisputesCutover.Verification memory setupVerification =
            builder.readVerification(vm.envString("CUTOVER_VERIFICATION_SETUP"));
        (bytes memory setupScript, BuildDisputesCutover.Action[] memory actions) =
            builder.build(config, d, legacy, BuildDisputesCutover.Phase.Setup, policy, setupVerification);
        assertEq(actions.length, 7);
        assertEq(keccak256(setupScript), vm.envBytes32("CUTOVER_EXPECTED_SETUP_HASH"));
        _executeCutoverVote(setupScript);
        console2.log("Fork-only setup EVMScript bytes");
        console2.logBytes(setupScript);
        assertTrue(IdentityRegistry(d.identityRegistry).isVerified(keeper));
        checker.check(configPath, d, CheckDisputes.Mode.PreCutover, policy);

        vm.createSelectFork(forkUrl, enableBlock);
        builder = new BuildDisputesCutover();
        checker = new CheckDisputes();
        _rampParticipants();
        checker.check(configPath, d, CheckDisputes.Mode.PreCutover, policy);
        BuildDisputesCutover.Verification memory enableVerification =
            builder.readVerification(vm.envString("CUTOVER_VERIFICATION_ENABLE"));
        (bytes memory enableStaking,) =
            builder.build(config, d, legacy, BuildDisputesCutover.Phase.EnableStaking, policy, enableVerification);
        assertEq(keccak256(enableStaking), vm.envBytes32("CUTOVER_EXPECTED_ENABLE_HASH"));
        _executeCutoverVote(enableStaking);
        console2.log("Fork-only enable-staking EVMScript bytes");
        console2.logBytes(enableStaking);
        _stakeKeeper(d, config.human.minStake, config.automation.minStake);
        checker.check(configPath, d, CheckDisputes.Mode.BeforeAgreementSwitch, policy);
        console2.log("PASS real Honey transfer and verified Keeper stake before the Agreement switch");

        vm.createSelectFork(forkUrl, switchBlock);
        builder = new BuildDisputesCutover();
        checker = new CheckDisputes();
        _rampParticipants();
        checker.check(configPath, d, CheckDisputes.Mode.BeforeAgreementSwitch, policy);
        BuildDisputesCutover.Verification memory switchVerification =
            builder.readVerification(vm.envString("CUTOVER_VERIFICATION_SWITCH"));
        (bytes memory cutover, BuildDisputesCutover.Action[] memory switchActions) =
            builder.build(config, d, legacy, BuildDisputesCutover.Phase.SwitchAgreement, policy, switchVerification);
        assertEq(switchActions.length, 11);
        assertEq(switchActions[0].target, d.readinessGuard);
        assertEq(keccak256(cutover), vm.envBytes32("CUTOVER_EXPECTED_SWITCH_HASH"));
        uint256 snapshot = vm.snapshotState();
        vm.prank(keeper);
        KlerosCore(payable(d.core)).setStake(1, 0);
        uint256 failedVote = _prepareCutoverVote(cutover);
        vm.expectRevert();
        decision.executeVote(failedVote, cutover);
        assertEq(agreement.getCurrentSettingId(), previousSetting);
        assertTrue(vm.revertToState(snapshot));
        console2.log("PASS execution-time guard rejected an Agreement switch after stake was withdrawn");
        console2.log("Fork-only switch EVMScript bytes");
        console2.logBytes(cutover);
        console2.log("Fork-only switch EVMScript hash");
        console2.logBytes32(keccak256(cutover));
        uint256 priorAction = _executeCutoverVote(cutover);

        checker.check(configPath, d, CheckDisputes.Mode.PostCutover, policy);
        (,,, uint256 originalSetting,, bool closed,,,) = agreement.getAction(priorAction);
        assertEq(originalSetting, previousSetting);
        assertTrue(closed);
        assertEq(agreement.getCurrentSettingId(), previousSetting + 1);
        console2.log("PASS real Decision Voting switched Agreement and the post-cutover checker passed");
        _challengeAndResolve(d, config);
        console2.log("PASS real Agreement challenge, native Dispute and ruling zero");
    }

    function _readLegacy() private {
        legacy = BuildDisputesCutover.Legacy(
            vm.envAddress("CUTOVER_ACL"),
            vm.envAddress("CUTOVER_CONVICTION"),
            vm.envAddress("CUTOVER_DECISION"),
            vm.envAddress("CUTOVER_KERNEL")
        );
        agreement = IRehearsalAgreement(vm.envAddress("CUTOVER_AGREEMENT"));
        decision = IRehearsalDecision(legacy.decisionVoting);
        staking = IRehearsalStaking(vm.envAddress("CUTOVER_STAKING"));
        honey = IERC20(vm.envAddress("CUTOVER_HONEY"));
        pool = vm.envAddress("CUTOVER_POOL");
        previousSetting = agreement.getCurrentSettingId();
        (address previousArbitrator,,,) = agreement.getSetting(previousSetting);
        assertEq(previousArbitrator, vm.envAddress("CUTOVER_CELESTE"));
    }

    function _rampParticipants() private {
        submitter = address(uint160(uint256(keccak256("fork-only submitter"))));
        challenger = address(uint160(uint256(keccak256("fork-only challenger"))));
        keeper = vm.envAddress("CUTOVER_KEEPER");

        (, uint256 requirement) = agreement.getDisputableInfo(address(decision));
        (address collateralToken,, uint256 submitterAmount, uint256 challengerAmount) =
            agreement.getCollateralRequirement(address(decision), requirement);
        assertEq(collateralToken, address(honey));
        submitterCollateral = submitterAmount;
        vm.startPrank(pool);
        assertTrue(honey.transfer(submitter, 2 * submitterAmount + 10 ether));
        assertTrue(honey.transfer(challenger, challengerAmount + 10 ether));
        assertTrue(honey.transfer(keeper, 10 ether));
        vm.stopPrank();

        vm.startPrank(submitter);
        assertTrue(honey.approve(address(staking), 2 * submitterAmount));
        staking.stake(2 * submitterAmount, "");
        staking.allowManager(address(agreement), 2 * submitterAmount, "");
        assertTrue(honey.approve(address(agreement), 10 ether));
        agreement.sign(previousSetting);
        vm.stopPrank();
        vm.prank(challenger);
        assertTrue(honey.approve(address(agreement), challengerAmount + 10 ether));
    }

    function _executeCutoverVote(bytes memory script) private returns (uint256 actionId) {
        uint256 voteId = _prepareCutoverVote(script);
        (,,,,,,, actionId,,,,,) = decision.getVote(voteId);
        decision.executeVote(voteId, script);
    }

    function _prepareCutoverVote(bytes memory script) private returns (uint256 voteId) {
        vm.prank(submitter);
        voteId = decision.newVote(script, "Fork-only Disputes cutover rehearsal");
        (,,,,,, uint256 setting,,,,,,) = decision.getVote(voteId);
        vm.prank(pool);
        decision.vote(voteId, true);
        (uint64 voteTime,,,,, uint64 quietExtension, uint64 executionDelay) = decision.getSetting(setting);
        vm.warp(block.timestamp + voteTime + quietExtension + executionDelay + 1);
        assertTrue(decision.canExecute(voteId));
    }

    function _stakeKeeper(DisputesConfig.Deployment memory d, uint256 humanAmount, uint256 automationAmount) private {
        vm.startPrank(keeper);
        assertTrue(honey.approve(d.core, humanAmount + automationAmount));
        KlerosCore(payable(d.core)).setStake(1, humanAmount);
        KlerosCore(payable(d.core)).setStake(2, automationAmount);
        vm.stopPrank();
        assertEq(SortitionModule(d.sortition).totalStaked(), humanAmount + automationAmount);
    }

    function _challengeAndResolve(DisputesConfig.Deployment memory d, DisputesConfig.Config memory config) private {
        vm.startPrank(submitter);
        agreement.sign(previousSetting + 1);
        uint256 voteId = decision.newVote(hex"00000001", "Fork-only challenged decision");
        vm.stopPrank();
        (,,,,,,, uint256 actionId,,,,,) = decision.getVote(voteId);
        vm.prank(challenger);
        agreement.challengeAction(actionId, 0, true, "Fork-only challenge");
        vm.prank(submitter);
        agreement.disputeAction(actionId, true);

        (,,, uint256 setting,, bool closed,, uint256 challengeId, bool challenged) = agreement.getAction(actionId);
        assertEq(setting, previousSetting + 1);
        assertFalse(closed);
        assertTrue(challenged);
        (,,,,, uint8 disputed,,, uint256 adapterId,) = agreement.getChallenge(challengeId);
        assertEq(disputed, 2);
        KlerosAgreementAdapter adapter = KlerosAgreementAdapter(d.agreementAdapter);
        assertEq(adapter.agreementDisputeByCore(0), adapterId);

        uint256 collateralBeforeRuling = staking.lockedBalanceOf(submitter);
        assertEq(collateralBeforeRuling, submitterCollateral);
        _completeWithoutVotes(d, config);
        agreement.resolve(adapterId);
        (,,,,, uint8 voided,,,, uint256 ruling) = agreement.getChallenge(challengeId);
        assertEq(voided, 5);
        assertEq(ruling, 2);
        (,,,,,,,, bool stillChallenged) = agreement.getAction(actionId);
        assertFalse(stillChallenged);
        assertEq(staking.lockedBalanceOf(submitter), collateralBeforeRuling);
    }

    function _completeWithoutVotes(DisputesConfig.Deployment memory d, DisputesConfig.Config memory config) private {
        KlerosCore core = KlerosCore(payable(d.core));
        SortitionModule sortition = SortitionModule(d.sortition);
        vm.warp(block.timestamp + config.core.minStakingTime);
        sortition.passPhase();
        vm.warp(block.timestamp + BlockHashRNG(config.rng).lookaheadTime());
        vm.roll(block.number + 2);
        vm.setBlockhash(block.number - 1, keccak256("fork-only entropy"));
        sortition.passPhase();
        assertEq(core.draw(0, config.core.humanKeepers), config.core.humanKeepers);
        vm.warp(block.timestamp + config.human.periods[0]);
        core.passPeriod(0);
        if (config.human.hiddenVotes) {
            vm.warp(block.timestamp + config.human.periods[1]);
            core.passPeriod(0);
        }
        vm.warp(block.timestamp + config.human.periods[2]);
        core.passPeriod(0);
        vm.warp(block.timestamp + config.human.periods[3]);
        core.passPeriod(0);
        (uint256 choice,,) = core.currentRuling(0);
        assertEq(choice, 0);
        core.executeRuling(0);
    }
}
