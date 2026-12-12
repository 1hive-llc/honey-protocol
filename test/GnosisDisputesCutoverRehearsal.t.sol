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
    string private constant EXAMPLE = "script/config/disputes.example.json";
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
        DeployDisputes deployer = new DeployDisputes();
        DisputesConfig.Config memory config = deployer.readConfig(configPath);
        DisputesConfig.Deployment memory d = deployer.deploy(configPath);
        console2.log("PASS deployed complete staged stack from local fork transactions");

        BuildDisputesCutover builder = new BuildDisputesCutover();
        CheckDisputes checker = new CheckDisputes();
        checker.check(configPath, d, CheckDisputes.Mode.PreHandover);
        DisputesReadiness.Policy memory policy;
        policy.keepers = new address[](1);
        policy.keepers[0] = keeper;
        policy.minimumKeepers = 1;
        policy.minimumStake = config.human.minStake;

        bool combined = vm.envOr("GNOSIS_CUTOVER_COMBINED", false);
        BuildDisputesCutover.Phase phase =
            combined ? BuildDisputesCutover.Phase.CombinedHandover : BuildDisputesCutover.Phase.Handover;
        BuildDisputesCutover.Attestation memory record = _fixtureAttestation(builder, config, d, policy);
        record.passed = false;
        vm.expectRevert(
            abi.encodeWithSelector(
                BuildDisputesCutover.CutoverCheckFailed.selector, "Missing or mismatched deployment attestation"
            )
        );
        builder.build(config, d, legacy, phase, policy, record);
        record.passed = true;
        (bytes memory handover, BuildDisputesCutover.Action[] memory actions) =
            builder.build(config, d, legacy, phase, policy, record);
        assertEq(actions.length, combined ? 11 : 9);
        uint256 priorAction = _executeCutoverVote(handover);
        console2.log("Fork-only handover EVMScript bytes");
        console2.logBytes(handover);
        if (!combined) {
            checker.check(configPath, d, CheckDisputes.Mode.PreCutover);
            (bytes memory enableStaking,) =
                builder.build(config, d, legacy, BuildDisputesCutover.Phase.EnableStaking, policy, record);
            _executeCutoverVote(enableStaking);
            console2.log("Fork-only enable-staking EVMScript bytes");
            console2.logBytes(enableStaking);
            address[] memory accounts = new address[](1);
            accounts[0] = keeper;
            vm.prank(legacy.decisionVoting);
            IdentityRegistry(d.identityRegistry).verifyIdentity(keeper, accounts);
        } else {
            assertTrue(IdentityRegistry(d.identityRegistry).isVerified(keeper));
        }
        _stakeKeeper(d, config.human.minStake);
        checker.check(configPath, d, CheckDisputes.Mode.BeforeAgreementSwitch);
        console2.log("PASS real Honey transfer and verified Keeper stake before the Agreement switch");

        (bytes memory cutover, BuildDisputesCutover.Action[] memory switchActions) =
            builder.build(config, d, legacy, BuildDisputesCutover.Phase.SwitchAgreement, policy, record);
        assertEq(switchActions.length, 2);
        assertEq(switchActions[0].target, d.readinessGuard);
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
        _executeCutoverVote(cutover);

        checker.check(configPath, d, CheckDisputes.Mode.PostCutover);
        (,,, uint256 originalSetting,, bool closed,,,) = agreement.getAction(priorAction);
        assertEq(originalSetting, previousSetting);
        assertTrue(closed);
        assertEq(agreement.getCurrentSettingId(), previousSetting + 1);
        console2.log("PASS real Decision Voting switched Agreement and the post-cutover checker passed");
        _challengeAndResolve(d, config);
        console2.log("PASS real Agreement challenge, native Dispute and ruling zero");
        vm.removeFile(configPath);
    }

    // Forge's in-memory fork does not persist deploy receipts on the loopback node.
    // The read-only scanner is exercised separately against synthetic receipt fixtures.
    function _fixtureAttestation(
        BuildDisputesCutover builder,
        DisputesConfig.Config memory c,
        DisputesConfig.Deployment memory d,
        DisputesReadiness.Policy memory policy
    ) private returns (BuildDisputesCutover.Attestation memory) {
        bytes32 anchor = keccak256("fork receipt fixture");
        vm.setBlockhash(block.number - 1, anchor);
        return
            BuildDisputesCutover.Attestation(anchor, block.number - 1, builder.attestationContext(c, d, policy), true);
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
        (address previousArbitrator,, string memory title, bytes memory covenant) =
            agreement.getSetting(previousSetting);
        assertEq(previousArbitrator, vm.envAddress("CUTOVER_CELESTE"));

        BlockHashRNG rng = new BlockHashRNG(legacy.decisionVoting, address(0), 30);
        assertFalse(vm.exists(configPath), "Reserved rehearsal file is in use");
        vm.writeFile(configPath, vm.readFile(EXAMPLE));
        vm.writeJson(vm.toString(block.chainid), configPath, ".chainId");
        vm.writeJson(vm.toString(previousSetting), configPath, ".agreement.previousSettingId");
        _writeText(".agreement.content", vm.toString(covenant));
        _writeText(".agreement.title", title);
        _writeAddress(".agreement.app", address(agreement));
        _writeAddress(".agreement.previousArbitrator", previousArbitrator);
        _writeAddress(".dao", legacy.decisionVoting);
        _writeAddress(".guardian", legacy.decisionVoting);
        _writeAddress(".deployer", address(uint160(uint256(keccak256("fork-only deployer")))));
        _writeAddress(".honey", address(honey));
        _writeAddress(".rng", address(rng));
        _writeAddress(".wrappedNative", vm.envAddress("CUTOVER_WRAPPED_NATIVE"));
        _writeAddress(".content.treasury", pool);
    }

    function _writeAddress(string memory key, address value) private {
        _writeText(key, vm.toString(value));
    }

    function _writeText(string memory key, string memory value) private {
        vm.writeJson(string.concat('"', value, '"'), configPath, key);
    }

    function _rampParticipants() private {
        submitter = address(uint160(uint256(keccak256("fork-only submitter"))));
        challenger = address(uint160(uint256(keccak256("fork-only challenger"))));
        keeper = address(uint160(uint256(keccak256("fork-only Keeper"))));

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
        vm.roll(block.number + 2);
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

    function _stakeKeeper(DisputesConfig.Deployment memory d, uint256 amount) private {
        vm.startPrank(keeper);
        assertTrue(honey.approve(d.core, amount));
        KlerosCore(payable(d.core)).setStake(1, amount);
        vm.stopPrank();
        assertEq(SortitionModule(d.sortition).totalStaked(), amount);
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
