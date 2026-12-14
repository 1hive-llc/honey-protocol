// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20 as KlerosIERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {KlerosCore_TestBase} from "../vendor/kleros-v2/contracts/test/foundry/KlerosCore_TestBase.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockTarget} from "../src/mocks/MockTarget.sol";
import {OptimisticIdentityRegistry} from "../src/identity/OptimisticIdentityRegistry.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";
import {
    IKlerosCoreForOptimisticAdapter,
    KlerosOptimisticArbitratorAdapter
} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";

contract OptimisticExecutorKlerosAdapterTest is KlerosCore_TestBase {
    uint96 constant GENERAL_COURT_ID = 1;
    uint256 constant DEFAULT_JURORS = 3;
    uint256 constant CLASSIC_DK = 1;

    MockERC20 bondToken;
    MockTarget target;
    OptimisticExecutor executor;
    KlerosOptimisticArbitratorAdapter adapter;

    uint96 humanCourt;
    uint96 automationCourt;
    uint256 actionBond = 10 ether;
    address submitter = address(0xA11CE);
    address challenger = address(0xB0B);

    function setUp() public override {
        super.setUp();

        humanCourt = GENERAL_COURT_ID;
        automationCourt = _createStandardCourt(humanCourt, minStake, alpha, feeForJuror, jurorsForCourtJump);
        bondToken = new MockERC20("Bond", "BOND");

        bytes memory automationExtraData = abi.encodePacked(uint256(automationCourt), DEFAULT_JURORS, CLASSIC_DK);
        adapter = new KlerosOptimisticArbitratorAdapter(
            IKlerosCoreForOptimisticAdapter(address(core)), bondToken, automationExtraData, 1 days, owner
        );
        vm.prank(owner);
        ratesConverter.changeCurrencyRates(KlerosIERC20(address(bondToken)), uint64(0.01 ether), 18);
        vm.prank(owner);
        core.changeAcceptedFeeTokens(KlerosIERC20(address(bondToken)), true);

        executor = new OptimisticExecutor(owner);
        vm.prank(owner);
        adapter.setDisputeRequester(address(executor), true);
        target = new MockTarget();

        vm.prank(owner);
        executor.createAgreement(bondToken, adapter, actionBond, actionBond, 1 days, 1 days, 3 days, "ipfs://agreement");

        _fundAndApprove(submitter, 100 ether);
        _fundAndApprove(challenger, 100 ether);

        vm.prank(staker1);
        core.setStake(automationCourt, minStake * 10);
    }

    function testExecutorResolvesAfterNativeKlerosAutomationRulingFinalityDelay() public {
        uint256 actionId = _scheduleChallengeAndDispute();
        (,,,,,,,,, uint256 localDisputeId) = executor.getAction(actionId);
        assertEq(localDisputeId, 0);

        _drawVoteAndExecuteKlerosRuling(0, 1);

        vm.expectRevert(OptimisticExecutor.RulingNotReady.selector);
        executor.resolve(actionId);

        vm.warp(block.timestamp + 1 days);
        executor.resolve(actionId);
        vm.warp(block.timestamp + 1 days + 1);
        executor.execute(actionId);
        assertEq(target.value(), 42);
    }

    function testNoDecisionRefundsActionBondsWithoutExecution() public {
        uint256 actionId = _scheduleChallengeAndDispute();
        _drawVoteAndExecuteKlerosRuling(0, 0);
        vm.warp(block.timestamp + 1 days);
        executor.resolve(actionId);
        assertEq(bondToken.balanceOf(submitter), 100 ether - adapter.arbitrationCost());
        assertEq(bondToken.balanceOf(challenger), 100 ether);
        assertEq(bondToken.balanceOf(address(executor)), 0);
        assertEq(target.value(), 0);
        vm.expectRevert(OptimisticExecutor.NotExecutable.selector);
        executor.execute(actionId);
    }

    function testArbitrationFeeComesFromTheDisputeOpener() public {
        uint256 existingBalance = 100 ether;
        bondToken.mint(address(adapter), existingBalance);

        uint256 actionId = _scheduleAndChallenge();
        uint256 fee = adapter.arbitrationCost();
        vm.expectEmit(true, true, true, true, address(adapter));
        emit KlerosOptimisticArbitratorAdapter.ArbitrationFeePaid(0, submitter, address(bondToken), fee);
        vm.prank(submitter);
        executor.disputeAction(actionId, "ipfs://defense", fee);

        assertEq(bondToken.balanceOf(address(adapter)), existingBalance);
        assertEq(bondToken.balanceOf(submitter), 100 ether - actionBond - fee);
        assertEq(bondToken.balanceOf(address(core)), fee);
        assertEq(adapter.arbitrationFeePaid(0), fee);
    }

    function testExecutorRoutesEvidenceThroughItsOwnDispute() public {
        uint256 actionId = _scheduleAndChallenge();
        vm.expectEmit(true, true, false, true, address(adapter));
        emit KlerosOptimisticArbitratorAdapter.EvidenceSubmitted(0, submitter, bytes("ipfs://defense"));
        vm.expectEmit(true, true, false, true, address(adapter));
        emit KlerosOptimisticArbitratorAdapter.EvidenceSubmitted(0, challenger, bytes("ipfs://challenge"));
        vm.prank(submitter);
        executor.disputeAction(actionId, "ipfs://defense", type(uint256).max);
        assertEq(adapter.disputeRequester(0), address(executor));
    }

    function testDisputeOpeningIsAtomicWhenGasIsLimited() public {
        uint256 actionId = _scheduleAndChallenge();
        uint256 fee = adapter.arbitrationCost();

        vm.prank(submitter);
        vm.expectRevert();
        executor.disputeAction{gas: 100_000}(actionId, "ipfs://defense", fee);

        (,,,,,,, OptimisticExecutor.ActionStatus status,,) = executor.getAction(actionId);
        assertEq(uint256(status), uint256(OptimisticExecutor.ActionStatus.Challenged));
        assertEq(adapter.nextLocalDisputeId(), 0);
        assertEq(bondToken.balanceOf(submitter), 100 ether - actionBond);
        vm.prank(submitter);
        assertEq(executor.disputeAction(actionId, "ipfs://defense", fee), 0);
        assertEq(adapter.nextLocalDisputeId(), 1);
    }

    function testDisputeOpeningHonorsSignedFeeLimit() public {
        uint256 actionId = _scheduleAndChallenge();
        uint256 fee = adapter.arbitrationCost();
        vm.prank(submitter);
        vm.expectRevert(
            abi.encodeWithSelector(KlerosOptimisticArbitratorAdapter.FeeLimitExceeded.selector, fee, fee - 1)
        );
        executor.disputeAction(actionId, "ipfs://defense", fee - 1);
        assertEq(adapter.nextLocalDisputeId(), 0);
        assertEq(bondToken.balanceOf(submitter), 100 ether - actionBond);
    }

    function testMemberDefenseOpeningIsAtomicWhenGasIsLimited() public {
        StakeRegistry ledger = new StakeRegistry(bondToken, owner);
        OptimisticIdentityRegistry identities =
            new OptimisticIdentityRegistry(ledger, adapter, actionBond, actionBond, actionBond, 1 days, 1 days, 1 days);
        vm.startPrank(owner);
        adapter.setDisputeRequester(address(identities), true);
        ledger.setManager(StakeContext.IDENTITY_BOND, address(identities));
        ledger.setManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(identities));
        ledger.setManager(StakeContext.REGISTRY_RESPONSE_BOND, address(identities));
        vm.stopPrank();
        vm.startPrank(submitter);
        bondToken.approve(address(ledger), 2 * actionBond);
        ledger.deposit(2 * actionBond);
        ledger.approveManager(StakeContext.IDENTITY_BOND, address(identities), actionBond);
        ledger.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(identities), actionBond);
        uint256 applicationId = identities.applyForVerification(keccak256("application"));
        vm.stopPrank();
        vm.warp(block.timestamp + 1 days);
        identities.finalizeApplication(applicationId);

        vm.startPrank(challenger);
        bondToken.approve(address(ledger), actionBond);
        ledger.deposit(actionBond);
        ledger.approveManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(identities), actionBond);
        uint256 challengeId = identities.challengeMember(submitter, keccak256("challenge"));
        vm.stopPrank();

        uint256 fee = adapter.arbitrationCost();
        vm.prank(submitter);
        vm.expectRevert();
        identities.defendMember{gas: 100_000}(challengeId, keccak256("response"), fee);
        assertEq(ledger.lockedBalanceOf(submitter), actionBond);
        assertEq(adapter.nextLocalDisputeId(), 0);

        vm.prank(submitter);
        assertEq(identities.defendMember(challengeId, keccak256("response"), fee), 0);
        assertEq(ledger.lockedBalanceOf(submitter), 2 * actionBond);
        assertEq(adapter.nextLocalDisputeId(), 1);
    }

    function testScheduledActionKeepsOriginalChallengeBondAndResponseWindow() public {
        uint256 actionId = _scheduleAction();
        vm.prank(owner);
        executor.setAgreement(1, bondToken, adapter, actionBond, 2 * actionBond, 1 days, 2 days, 3 days, "new", true);
        uint256 challengedAt = block.timestamp;
        vm.prank(challenger);
        uint256 challengeId = executor.challengeAction(actionId, 0, "ipfs://challenge");
        (,, uint256 bond,, uint64 deadline,,) = executor.challenges(challengeId);
        assertEq(bond, actionBond);
        assertEq(deadline, challengedAt + 1 days);
    }

    function _scheduleChallengeAndDispute() internal returns (uint256 actionId) {
        actionId = _scheduleAndChallenge();
        vm.prank(submitter);
        executor.disputeAction(actionId, "ipfs://defense", type(uint256).max);
    }

    function _scheduleAndChallenge() internal returns (uint256 actionId) {
        actionId = _scheduleAction();
        vm.prank(challenger);
        executor.challengeAction(actionId, 0, "ipfs://challenge");
    }

    function _scheduleAction() internal returns (uint256 actionId) {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (42));

        vm.prank(submitter);
        actionId = executor.scheduleAction(1, targets, values, calldatas, "ipfs://action");
    }

    function _drawVoteAndExecuteKlerosRuling(uint256 klerosDisputeId, uint256 ruling) internal {
        vm.warp(block.timestamp + minStakingTime);
        sortitionModule.passPhase();
        vm.warp(block.timestamp + rngLookahead);
        sortitionModule.passPhase();
        core.draw(klerosDisputeId, DEFAULT_JURORS);

        vm.warp(block.timestamp + timesPerPeriod[0]);
        core.passPeriod(klerosDisputeId);

        uint256[] memory voteIDs = new uint256[](DEFAULT_JURORS);
        for (uint256 i = 0; i < voteIDs.length; i++) {
            voteIDs[i] = i;
        }
        vm.prank(staker1);
        disputeKit.castVote(klerosDisputeId, voteIDs, ruling, 0, "Honey executor adapter ruling");

        core.passPeriod(klerosDisputeId);
        vm.warp(block.timestamp + timesPerPeriod[3]);
        core.passPeriod(klerosDisputeId);
        core.executeRuling(klerosDisputeId);
    }

    function _fundAndApprove(address account, uint256 amount) internal {
        bondToken.mint(account, amount);
        vm.startPrank(account);
        bondToken.approve(address(executor), type(uint256).max);
        bondToken.approve(address(adapter), type(uint256).max);
        vm.stopPrank();
    }
}
