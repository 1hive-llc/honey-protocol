// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockTarget} from "../src/mocks/MockTarget.sol";
import {ReentrantExecutorTarget} from "../src/mocks/ReentrantExecutorTarget.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";

import {IOptimisticArbitrator} from "../src/optimistic/IOptimisticArbitrator.sol";

contract ExecutorTestArbitrator is IOptimisticArbitrator {
    uint256 private nextDisputeId = 1;
    mapping(uint256 => uint256) private rulings;

    error FeeAboveLimit();
    uint256 public arbitrationCost;

    function setFee(uint256 fee) external {
        arbitrationCost = fee;
    }

    function createDispute(uint8, bytes calldata, address, uint256 maxFee) external returns (uint256) {
        if (arbitrationCost > maxFee) revert FeeAboveLimit();
        return nextDisputeId++;
    }

    function submitEvidence(uint256, address, bytes calldata) external pure {}

    function getRuling(uint256 disputeId) external view returns (bool, uint256) {
        uint256 ruling = rulings[disputeId];
        return (ruling != 0, ruling);
    }

    function rule(uint256 disputeId, uint256 ruling) external {
        rulings[disputeId] = ruling;
    }
}

contract RefundingActionTarget {
    function refund(uint256 amount) external payable {
        (bool sent,) = msg.sender.call{value: amount}("");
        require(sent);
    }
}

contract OptimisticExecutorTest is Test {
    receive() external payable {}
    MockERC20 token;
    ExecutorTestArbitrator arbitrator;
    OptimisticExecutor executor;
    MockTarget target;

    address submitter = address(0x515B17);
    address challenger = address(0xC4A11);

    uint256 agreementId;
    uint256 constant SUBMITTER_BOND = 100 ether;
    uint256 constant CHALLENGER_BOND = 25 ether;
    uint64 constant CHALLENGE_DURATION = 2 days;
    uint64 constant RESPONSE_DURATION = 1 days;
    uint64 constant EXECUTION_WINDOW = 5 days;

    function setUp() public {
        token = new MockERC20("Honey", "HNY");
        arbitrator = new ExecutorTestArbitrator();
        executor = new OptimisticExecutor(address(this));
        target = new MockTarget();

        agreementId = executor.createAgreement(
            token,
            arbitrator,
            SUBMITTER_BOND,
            CHALLENGER_BOND,
            CHALLENGE_DURATION,
            RESPONSE_DURATION,
            EXECUTION_WINDOW,
            "ipfs://agreement"
        );

        _fundAndApprove(submitter, 1_000 ether, address(executor));
        _fundAndApprove(challenger, 1_000 ether, address(executor));
    }

    function testUnchallengedActionExecutesAfterChallengeWindowAndReturnsBond() public {
        uint256 actionId = _scheduleSetValue(submitter, 42);
        assertEq(token.balanceOf(submitter), 900 ether);

        vm.expectRevert(OptimisticExecutor.NotExecutable.selector);
        executor.execute(actionId);

        vm.warp(block.timestamp + CHALLENGE_DURATION);
        executor.execute(actionId);

        assertEq(target.value(), 42);
        assertEq(target.lastCaller(), address(executor));
        assertEq(token.balanceOf(submitter), 1_000 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Executed);
    }

    function testSubmitterCanCancelPreChallengeAndRecoverBond() public {
        uint256 actionId = _scheduleSetValue(submitter, 7);

        vm.prank(submitter);
        executor.cancel(actionId);

        assertEq(token.balanceOf(submitter), 1_000 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Cancelled);
    }

    function testChallengeSettlementPaysPartialOfferAndCancels() public {
        uint256 actionId = _scheduleSetValue(submitter, 7);

        vm.prank(challenger);
        executor.challengeAction(actionId, 30 ether, "ipfs://bad");

        assertEq(token.balanceOf(challenger), 975 ether);

        vm.prank(submitter);
        executor.acceptSettlement(actionId);

        assertEq(token.balanceOf(submitter), 970 ether);
        assertEq(token.balanceOf(challenger), 1_030 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Cancelled);
    }

    function testDefaultWinAfterSubmitterIgnoresChallenge() public {
        uint256 actionId = _scheduleSetValue(submitter, 8);

        vm.prank(challenger);
        executor.challengeAction(actionId, 30 ether, "ipfs://bad");

        vm.expectRevert(OptimisticExecutor.ResponseWindowOpen.selector);
        executor.claimDefault(actionId);

        vm.warp(block.timestamp + RESPONSE_DURATION);
        executor.claimDefault(actionId);

        assertEq(token.balanceOf(submitter), 900 ether);
        assertEq(token.balanceOf(challenger), 1_100 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Rejected);
    }

    function testSubmitterWinsDisputeThenExecutesAndReceivesChallengerBond() public {
        uint256 actionId = _scheduleSetValue(submitter, 99);

        vm.prank(challenger);
        executor.challengeAction(actionId, 0, "ipfs://challenge");

        vm.prank(submitter);
        uint256 disputeId = executor.disputeAction(actionId, "ipfs://submitter", 0);

        arbitrator.rule(disputeId, 1);
        executor.resolve(actionId);

        assertEq(
            token.balanceOf(submitter),
            925 ether,
            "submitter receives challenger bond while submitter bond remains locked"
        );
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Allowed);

        executor.execute(actionId);

        assertEq(target.value(), 99);
        assertEq(token.balanceOf(submitter), 1_025 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Executed);
    }

    function testChallengerWinsDisputeAndReceivesBothBonds() public {
        uint256 actionId = _scheduleSetValue(submitter, 100);

        vm.prank(challenger);
        executor.challengeAction(actionId, 0, "ipfs://challenge");

        vm.prank(submitter);
        uint256 disputeId = executor.disputeAction(actionId, "ipfs://submitter", 0);

        arbitrator.rule(disputeId, 2);
        executor.resolve(actionId);

        assertEq(token.balanceOf(submitter), 900 ether);
        assertEq(token.balanceOf(challenger), 1_100 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Rejected);

        vm.expectRevert(OptimisticExecutor.NotExecutable.selector);
        executor.execute(actionId);
    }

    function testCannotChallengeAfterChallengeWindow() public {
        uint256 actionId = _scheduleSetValue(submitter, 1);
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        vm.prank(challenger);
        vm.expectRevert(OptimisticExecutor.ChallengeWindowClosed.selector);
        executor.challengeAction(actionId, 0, "ipfs://late");
    }

    function testCannotDisputeAfterResponseWindow() public {
        uint256 actionId = _scheduleSetValue(submitter, 1);

        vm.prank(challenger);
        executor.challengeAction(actionId, 0, "ipfs://challenge");
        vm.warp(block.timestamp + RESPONSE_DURATION);

        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.ResponseWindowClosed.selector);
        executor.disputeAction(actionId, "ipfs://late", 0);
    }

    function testActionExpiry() public {
        uint256 actionId = _scheduleSetValue(submitter, 1);
        vm.warp(block.timestamp + CHALLENGE_DURATION + EXECUTION_WINDOW + 1);

        vm.expectRevert(OptimisticExecutor.Expired.selector);
        executor.execute(actionId);
    }

    function testStatusSetBeforeExternalCallPreventsRetryAfterRevert() public {
        uint256 actionId = _scheduleSetValue(submitter, 1);
        target.setShouldRevert(true);
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        vm.expectRevert();
        executor.execute(actionId);

        // Revert rolls back status; once target is fixed the action can execute.
        target.setShouldRevert(false);
        executor.execute(actionId);
        assertEq(target.value(), 1);
    }

    function testAgreementMutationDoesNotAffectOpenActionBondAccounting() public {
        uint256 actionId = _scheduleSetValue(submitter, 7);

        vm.prank(challenger);
        executor.challengeAction(actionId, 30 ether, "ipfs://bad");

        executor.setAgreement(
            agreementId,
            token,
            arbitrator,
            1 ether,
            0,
            CHALLENGE_DURATION,
            RESPONSE_DURATION,
            EXECUTION_WINDOW,
            "ipfs://mutated",
            true
        );

        vm.prank(submitter);
        executor.acceptSettlement(actionId);

        assertEq(token.balanceOf(submitter), 970 ether);
        assertEq(token.balanceOf(challenger), 1_030 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Cancelled);
    }

    function testAllowedExpiredActionCanBeCancelledAndSubmitterBondRecovered() public {
        uint256 actionId = _scheduleSetValue(submitter, 99);

        vm.prank(challenger);
        executor.challengeAction(actionId, 0, "ipfs://challenge");
        vm.prank(submitter);
        uint256 disputeId = executor.disputeAction(actionId, "ipfs://submitter", 0);

        arbitrator.rule(disputeId, 1);
        executor.resolve(actionId);
        vm.warp(block.timestamp + EXECUTION_WINDOW + 1);

        vm.expectRevert(OptimisticExecutor.Expired.selector);
        executor.execute(actionId);

        executor.cancelExpired(actionId);

        assertEq(token.balanceOf(submitter), 1_025 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Cancelled);
    }

    function testAcceptSettlementAfterResponseDeadlineRevertsAndDefaultPaysFullBond() public {
        uint256 actionId = _scheduleSetValue(submitter, 5);

        vm.prank(challenger);
        executor.challengeAction(actionId, 30 ether, "ipfs://challenge");
        vm.warp(block.timestamp + RESPONSE_DURATION);

        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.ResponseWindowClosed.selector);
        executor.acceptSettlement(actionId);

        executor.claimDefault(actionId);
        assertEq(token.balanceOf(challenger), 1_100 ether);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Rejected);
    }

    function testCreateSetAgreementRejectUnsafeZeroDurations() public {
        vm.expectRevert(OptimisticExecutor.UnsafeDuration.selector);
        executor.createAgreement(
            token, arbitrator, SUBMITTER_BOND, CHALLENGER_BOND, 0, RESPONSE_DURATION, EXECUTION_WINDOW, "ipfs://bad"
        );

        vm.expectRevert(OptimisticExecutor.UnsafeDuration.selector);
        executor.setAgreement(
            agreementId,
            token,
            arbitrator,
            SUBMITTER_BOND,
            CHALLENGER_BOND,
            CHALLENGE_DURATION,
            0,
            EXECUTION_WINDOW,
            "ipfs://bad",
            true
        );
    }

    function testActionHashIncludesDomainAndNonce() public {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (123));

        vm.prank(submitter);
        uint256 actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://domain");
        (, bytes32 actionHash,,,,,,,,) = executor.getAction(actionId);

        bytes32 expected = keccak256(
            abi.encode(
                block.chainid,
                address(executor),
                actionId,
                agreementId,
                submitter,
                keccak256(bytes("ipfs://domain")),
                keccak256(abi.encode(targets, values, calldatas))
            )
        );
        assertEq(actionHash, expected);
    }

    function testExecutorRejectsDirectNativeTransfers() public {
        vm.deal(address(this), 1 ether);
        (bool accepted,) = address(executor).call{value: 1 ether}("");
        assertFalse(accepted);
        assertEq(address(executor).balance, 0);
    }

    function testNativeRefundReturnsOnlyTheCurrentActionsRemainder() public {
        RefundingActionTarget refunding = new RefundingActionTarget();
        address[] memory targets = new address[](1);
        targets[0] = address(refunding);
        uint256[] memory values = new uint256[](1);
        values[0] = 1 ether;
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(RefundingActionTarget.refund, (0.4 ether));
        vm.prank(submitter);
        uint256 id = executor.scheduleAction(agreementId, targets, values, calls, "refund");
        vm.deal(address(executor), 0.2 ether);
        vm.deal(address(this), 1 ether);
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        executor.execute{value: 1 ether}(id);

        assertEq(address(this).balance, 0.4 ether);
        assertEq(address(refunding).balance, 0.6 ether);
        assertEq(address(executor).balance, 0.2 ether);
    }

    function testExecutionWaitsUntilTheFeeFitsSnapshottedBonds() public {
        uint256 id = _scheduleSetValue(submitter, 41);
        arbitrator.setFee(CHALLENGER_BOND + 1);
        vm.warp(block.timestamp + CHALLENGE_DURATION);
        vm.expectRevert(OptimisticExecutor.ArbitrationFeeExceedsBonds.selector);
        executor.execute(id);
        assertEq(target.value(), 0);
        _assertStatus(id, OptimisticExecutor.ActionStatus.Scheduled);
        arbitrator.setFee(CHALLENGER_BOND);
        executor.execute(id);
        assertEq(target.value(), 41);
    }

    function testDefaultUsesTheFeeAtChallengeTime() public {
        uint256 id = _scheduleSetValue(submitter, 41);
        arbitrator.setFee(CHALLENGER_BOND + 1);
        vm.prank(challenger);
        executor.challengeAction(id, 0, "challenge");
        vm.prank(submitter);
        vm.expectRevert(ExecutorTestArbitrator.FeeAboveLimit.selector);
        executor.disputeAction(id, "response", type(uint256).max);
        arbitrator.setFee(CHALLENGER_BOND);
        vm.warp(block.timestamp + RESPONSE_DURATION);

        executor.claimDefault(id);
        assertEq(token.balanceOf(submitter), 1_000 ether);
        assertEq(token.balanceOf(challenger), 1_000 ether);
        assertEq(target.value(), 0);
        _assertStatus(id, OptimisticExecutor.ActionStatus.Cancelled);
    }

    function testAnAffordableChallengeRetainsItsDefaultWhenTheQuoteRises() public {
        uint256 id = _scheduleSetValue(submitter, 41);
        arbitrator.setFee(CHALLENGER_BOND);
        vm.prank(challenger);
        executor.challengeAction(id, 0, "challenge");
        arbitrator.setFee(CHALLENGER_BOND + 1);
        vm.warp(block.timestamp + RESPONSE_DURATION);
        executor.claimDefault(id);
        _assertStatus(id, OptimisticExecutor.ActionStatus.Rejected);
    }

    function testEthValueForwardingAndIncorrectValueReverts() public {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        values[0] = 1 ether;
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (55));

        vm.prank(submitter);
        uint256 actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://eth");
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        vm.expectRevert(OptimisticExecutor.IncorrectValue.selector);
        executor.execute(actionId);

        executor.execute{value: 1 ether}(actionId);
        assertEq(target.value(), 55);
        assertEq(target.received(), 1 ether);
    }

    function testMultiCallAtomicityWhenSecondCallReverts() public {
        MockTarget secondTarget = new MockTarget();
        secondTarget.setShouldRevert(true);

        address[] memory targets = new address[](2);
        targets[0] = address(target);
        targets[1] = address(secondTarget);
        uint256[] memory values = new uint256[](2);
        bytes[] memory calldatas = new bytes[](2);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (1));
        calldatas[1] = abi.encodeCall(MockTarget.setValue, (2));

        vm.prank(submitter);
        uint256 actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://atomic");
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        vm.expectRevert();
        executor.execute(actionId);

        assertEq(target.value(), 0, "first call is rolled back when second call reverts");
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Scheduled);
    }

    function testInvalidInputsAndAgreementAccessControl() public {
        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.NotOwner.selector);
        executor.createAgreement(
            token,
            arbitrator,
            SUBMITTER_BOND,
            CHALLENGER_BOND,
            CHALLENGE_DURATION,
            RESPONSE_DURATION,
            EXECUTION_WINDOW,
            "ipfs://forbidden"
        );

        address[] memory targets = new address[](0);
        uint256[] memory values = new uint256[](0);
        bytes[] memory calldatas = new bytes[](0);
        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.EmptyBatch.selector);
        executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://empty");

        targets = new address[](26);
        values = new uint256[](26);
        calldatas = new bytes[](26);
        for (uint256 i = 0; i < targets.length; i++) {
            targets[i] = address(target);
        }
        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.BatchTooLarge.selector);
        executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://too-large");

        executor.setAgreement(
            agreementId,
            token,
            arbitrator,
            SUBMITTER_BOND,
            CHALLENGER_BOND,
            CHALLENGE_DURATION,
            RESPONSE_DURATION,
            EXECUTION_WINDOW,
            "ipfs://disabled",
            false
        );
        vm.prank(submitter);
        vm.expectRevert(OptimisticExecutor.ActionNotFound.selector);
        executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://disabled");
    }

    function testExecutorCanOwnAndUpdateIdentityRegistryThroughOptimisticAction() public {
        IdentityRegistry governedRegistry = new IdentityRegistry(address(executor));
        address newIdentity = address(0x4242);
        address newAccount = address(0x4343);
        address[] memory accounts = new address[](1);
        accounts[0] = newAccount;

        address[] memory targets = new address[](1);
        targets[0] = address(governedRegistry);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(IdentityRegistry.verifyIdentity, (newIdentity, accounts));

        vm.prank(submitter);
        uint256 actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://verify-identity");
        vm.warp(block.timestamp + CHALLENGE_DURATION);
        executor.execute(actionId);

        assertTrue(governedRegistry.isVerified(newAccount));
        assertEq(governedRegistry.uniqueUserId(newAccount), newIdentity);
    }

    function testReentrantExecuteRevertsWithoutChangingActionStatus() public {
        ReentrantExecutorTarget reentrantTarget = new ReentrantExecutorTarget(executor);
        address[] memory targets = new address[](1);
        targets[0] = address(reentrantTarget);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(ReentrantExecutorTarget.reenterExecute, ());

        vm.prank(submitter);
        uint256 actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://reentrant");
        reentrantTarget.setActionId(actionId);
        vm.warp(block.timestamp + CHALLENGE_DURATION);

        vm.expectRevert(
            abi.encodeWithSelector(
                OptimisticExecutor.CallFailed.selector,
                0,
                abi.encodeWithSelector(OptimisticExecutor.ReentrantCall.selector)
            )
        );
        executor.execute(actionId);
        _assertStatus(actionId, OptimisticExecutor.ActionStatus.Scheduled);
    }

    function testDisputeIdsAreScopedByArbitratorAndResolveByAction() public {
        ExecutorTestArbitrator secondArbitrator = new ExecutorTestArbitrator();
        uint256 secondAgreementId = executor.createAgreement(
            token,
            secondArbitrator,
            SUBMITTER_BOND,
            CHALLENGER_BOND,
            CHALLENGE_DURATION,
            RESPONSE_DURATION,
            EXECUTION_WINDOW,
            "ipfs://second-agreement"
        );

        uint256 firstActionId = _scheduleSetValue(submitter, 1);
        uint256 secondActionId = _scheduleSetValueWithAgreement(submitter, secondAgreementId, 2);

        vm.prank(challenger);
        executor.challengeAction(firstActionId, 0, "ipfs://challenge-1");
        vm.prank(submitter);
        uint256 firstDisputeId = executor.disputeAction(firstActionId, "ipfs://submitter-1", 0);

        vm.prank(challenger);
        executor.challengeAction(secondActionId, 0, "ipfs://challenge-2");
        vm.prank(submitter);
        uint256 secondDisputeId = executor.disputeAction(secondActionId, "ipfs://submitter-2", 0);

        assertEq(firstDisputeId, secondDisputeId, "both arbitrators start dispute ids at 1");

        arbitrator.rule(firstDisputeId, 1);
        secondArbitrator.rule(secondDisputeId, 2);

        executor.resolve(firstActionId);
        executor.resolve(secondActionId);

        _assertStatus(firstActionId, OptimisticExecutor.ActionStatus.Allowed);
        _assertStatus(secondActionId, OptimisticExecutor.ActionStatus.Rejected);
    }

    function _scheduleSetValue(address caller, uint256 value) internal returns (uint256 actionId) {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (value));

        vm.prank(caller);
        actionId = executor.scheduleAction(agreementId, targets, values, calldatas, "ipfs://action");
    }

    function _scheduleSetValueWithAgreement(address caller, uint256 targetAgreementId, uint256 value)
        internal
        returns (uint256 actionId)
    {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (value));

        vm.prank(caller);
        actionId = executor.scheduleAction(targetAgreementId, targets, values, calldatas, "ipfs://action");
    }

    function _fundAndApprove(address account, uint256 amount, address spender) internal {
        token.mint(account, amount);
        vm.prank(account);
        token.approve(spender, type(uint256).max);
    }

    function _assertStatus(uint256 actionId, OptimisticExecutor.ActionStatus expected) internal view {
        (,,,,,,, OptimisticExecutor.ActionStatus status,,) = executor.getAction(actionId);
        assertEq(uint256(status), uint256(expected));
    }
}
