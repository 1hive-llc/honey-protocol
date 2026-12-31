// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {OptimisticIdentityRegistry} from "../src/identity/OptimisticIdentityRegistry.sol";
import {IOptimisticArbitrator} from "../src/optimistic/IOptimisticArbitrator.sol";
import {IIdentityRegistry} from "../src/identity/IIdentityRegistry.sol";

contract ReentrantIdentityToken is ERC20 {
    OptimisticIdentityRegistry public target;
    bool public attackOnTransferFrom;
    bytes4 public reentrySelector;

    constructor() ERC20("Reentrant", "REENT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(OptimisticIdentityRegistry target_) external {
        target = target_;
        attackOnTransferFrom = true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (attackOnTransferFrom) {
            attackOnTransferFrom = false;
            (bool ok, bytes memory reason) =
                address(target).call(abi.encodeCall(OptimisticIdentityRegistry.depositAndApply, (keccak256("reenter"))));
            require(!ok);
            reentrySelector = bytes4(reason);
        }
        return super.transferFrom(from, to, amount);
    }
}

contract RegistryArbitratorMock is IOptimisticArbitrator {
    uint256 public nextDisputeId = 1;
    mapping(uint256 => bool) public ruled;
    mapping(uint256 => uint256) public rulings;

    event DisputeCreated(uint256 indexed disputeId, uint8 possibleRulings, bytes metadata);

    error FeeAboveLimit();
    uint256 public arbitrationCost;

    function setFee(uint256 fee) external {
        arbitrationCost = fee;
    }

    function createDispute(uint8 possibleRulings, bytes calldata metadata, address, uint256 maxFee)
        external
        returns (uint256 disputeId)
    {
        if (arbitrationCost > maxFee) revert FeeAboveLimit();
        disputeId = nextDisputeId++;
        emit DisputeCreated(disputeId, possibleRulings, metadata);
    }

    function submitEvidence(uint256, address, bytes calldata) external {}

    function getRuling(uint256 disputeId) external view returns (bool, uint256) {
        return (ruled[disputeId], rulings[disputeId]);
    }

    function rule(uint256 disputeId, uint256 ruling) external {
        ruled[disputeId] = true;
        rulings[disputeId] = ruling;
    }
}

contract OptimisticIdentityRegistryTest is Test {
    MockERC20 token;
    StakeRegistry stakeRegistry;
    RegistryArbitratorMock arbitrator;
    OptimisticIdentityRegistry registry;

    address owner = address(0xA11CE);
    address applicant = address(0xCAFE);
    address challenger = address(0xBEEF);
    address defender = address(0xDAD);
    address member = address(0xF00D);

    uint256 constant BOND = 10 ether;
    uint64 constant CHALLENGE_DURATION = 3 days;
    uint64 constant RESPONSE_DURATION = 2 days;
    uint64 constant EXIT_DELAY = 4 days;

    function setUp() public {
        token = new MockERC20("Stake Token", "STK");
        stakeRegistry = new StakeRegistry(token, owner);
        arbitrator = new RegistryArbitratorMock();
        registry = new OptimisticIdentityRegistry(
            stakeRegistry, arbitrator, BOND, BOND, BOND, CHALLENGE_DURATION, RESPONSE_DURATION, EXIT_DELAY
        );

        vm.startPrank(owner);
        stakeRegistry.setManager(StakeContext.IDENTITY_BOND, address(registry));
        stakeRegistry.setManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(registry));
        stakeRegistry.setManager(StakeContext.REGISTRY_RESPONSE_BOND, address(registry));
        vm.stopPrank();

        _fundAndDeposit(applicant, 100 ether);
        _fundAndDeposit(challenger, 100 ether);
        _fundAndDeposit(defender, 100 ether);
        _fundAndDeposit(member, 100 ether);
    }

    function testApplicationFinalizesPermissionlesslyAndKeepsBondLocked() public {
        uint256 applicationId = _apply(applicant, "proof");

        assertFalse(registry.isVerified(applicant));
        assertEq(stakeRegistry.lockedBalanceOf(applicant, StakeContext.IDENTITY_BOND), BOND);

        vm.expectRevert(OptimisticIdentityRegistry.ChallengeWindowOpen.selector);
        registry.finalizeApplication(applicationId);

        vm.warp(block.timestamp + CHALLENGE_DURATION);
        registry.finalizeApplication(applicationId);

        assertTrue(registry.isVerified(applicant));
        assertEq(uint256(registry.statusOf(applicant)), uint256(IIdentityRegistry.IdentityStatus.Verified));
        assertEq(stakeRegistry.lockedBalanceOf(applicant, StakeContext.IDENTITY_BOND), BOND);
        assertEq(stakeRegistry.withdrawableBalanceOf(applicant), 90 ether);
    }

    function testApplicantDefendsAndReceivesLosingChallengeBond() public {
        uint256 applicationId = _apply(applicant, "proof");

        vm.prank(challenger);
        registry.challengeApplication(applicationId, keccak256("low-passport"));

        vm.prank(defender);
        vm.expectRevert(OptimisticIdentityRegistry.ChallengedIdentityOnly.selector);
        registry.defendApplication(applicationId, keccak256("supporting-proof"), 0);
        vm.prank(applicant);
        uint256 disputeId = registry.defendApplication(applicationId, keccak256("supporting-proof"), 0);

        arbitrator.rule(disputeId, 1);
        registry.resolveApplication(applicationId);

        assertTrue(registry.isVerified(applicant));
        assertEq(stakeRegistry.lockedBalanceOf(applicant, StakeContext.IDENTITY_BOND), BOND);
        assertEq(stakeRegistry.lockedBalanceOf(applicant, StakeContext.REGISTRY_RESPONSE_BOND), 0);
        assertEq(stakeRegistry.lockedBalanceOf(challenger, StakeContext.REGISTRY_CHALLENGE_BOND), 0);
        assertEq(token.balanceOf(applicant), 10 ether);
        assertEq(stakeRegistry.totalBalanceOf(challenger), 90 ether);
    }

    function testChallengerWinsApplicationAndReceivesApplicationAndResponseBonds() public {
        uint256 applicationId = _apply(applicant, "proof");

        vm.prank(challenger);
        registry.challengeApplication(applicationId, keccak256("bad-proof"));

        vm.prank(applicant);
        uint256 disputeId = registry.defendApplication(applicationId, keccak256("weak-defense"), 0);

        arbitrator.rule(disputeId, 2);
        registry.resolveApplication(applicationId);

        assertFalse(registry.isVerified(applicant));
        assertEq(uint256(registry.statusOf(applicant)), uint256(IIdentityRegistry.IdentityStatus.Revoked));
        assertEq(stakeRegistry.totalBalanceOf(applicant), 80 ether);
        assertEq(stakeRegistry.totalBalanceOf(challenger), 100 ether);
        assertEq(token.balanceOf(challenger), 20 ether);
    }

    function testNoDecisionClosesApplicationAndReleasesEveryBond() public {
        uint256 applicationId = _apply(applicant, "proof");
        vm.prank(challenger);
        registry.challengeApplication(applicationId, keccak256("challenge"));
        vm.prank(applicant);
        uint256 disputeId = registry.defendApplication(applicationId, keccak256("response"), 0);

        arbitrator.rule(disputeId, 0);
        registry.resolveApplication(applicationId);

        assertFalse(registry.isVerified(applicant));
        assertEq(stakeRegistry.lockedBalanceOf(applicant), 0);
        assertEq(stakeRegistry.lockedBalanceOf(challenger), 0);
        _apply(applicant, "new proof");
    }

    function testNoDecisionClosesMemberChallengeAndAllowsExit() public {
        _verifyUnchallenged(member);
        vm.prank(challenger);
        uint256 challengeId = registry.challengeMember(member, keccak256("challenge"));
        vm.prank(member);
        uint256 disputeId = registry.defendMember(challengeId, keccak256("response"), 0);

        arbitrator.rule(disputeId, 0);
        registry.resolveMemberChallenge(challengeId);
        assertEq(registry.activeMemberChallengeOf(member), 0);
        assertEq(stakeRegistry.lockedBalanceOf(member), BOND);
        assertEq(stakeRegistry.lockedBalanceOf(challenger), 0);
        vm.prank(member);
        registry.requestExit();
        vm.warp(block.timestamp + EXIT_DELAY);
        vm.prank(member);
        registry.finalizeExit();
        assertEq(stakeRegistry.lockedBalanceOf(member), 0);
    }

    function testApplicationFinalizationWaitsForAnAffordableFee() public {
        uint256 id = _apply(applicant, "proof");
        arbitrator.setFee(BOND + 1);
        vm.warp(block.timestamp + CHALLENGE_DURATION);
        vm.expectRevert(OptimisticIdentityRegistry.ArbitrationFeeExceedsBonds.selector);
        registry.finalizeApplication(id);
        assertFalse(registry.isVerified(applicant));
        arbitrator.setFee(BOND);
        registry.finalizeApplication(id);
        assertTrue(registry.isVerified(applicant));
    }

    function testAnApprovedApplicationWaitsForAnAffordableFee() public {
        uint256 id = _apply(applicant, "proof");
        vm.prank(challenger);
        registry.challengeApplication(id, keccak256("challenge"));
        vm.prank(applicant);
        uint256 disputeId = registry.defendApplication(id, keccak256("response"), 0);
        arbitrator.rule(disputeId, 1);
        arbitrator.setFee(BOND + 1);
        vm.expectRevert(OptimisticIdentityRegistry.ArbitrationFeeExceedsBonds.selector);
        registry.resolveApplication(id);
        assertFalse(registry.isVerified(applicant));

        arbitrator.setFee(BOND);
        registry.resolveApplication(id);
        assertTrue(registry.isVerified(applicant));
    }

    function testApplicationDefaultUsesTheOpeningQuote() public {
        uint256 id = _apply(applicant, "proof");
        arbitrator.setFee(BOND + 1);
        vm.prank(challenger);
        registry.challengeApplication(id, keccak256("challenge"));
        arbitrator.setFee(BOND);
        vm.warp(block.timestamp + RESPONSE_DURATION);
        registry.claimApplicationDefault(id);
        assertFalse(registry.isVerified(applicant));
        assertEq(stakeRegistry.lockedBalanceOf(applicant), 0);
        assertEq(stakeRegistry.lockedBalanceOf(challenger), 0);
    }

    function testMemberDefaultUsesTheOpeningQuote() public {
        _verifyUnchallenged(member);
        arbitrator.setFee(BOND + 1);
        vm.prank(challenger);
        uint256 id = registry.challengeMember(member, keccak256("challenge"));
        vm.prank(member);
        vm.expectRevert(RegistryArbitratorMock.FeeAboveLimit.selector);
        registry.defendMember(id, keccak256("response"), type(uint256).max);

        arbitrator.setFee(BOND);
        vm.warp(block.timestamp + RESPONSE_DURATION);
        registry.claimMemberChallengeDefault(id);
        assertTrue(registry.isVerified(member));
        assertEq(registry.activeMemberChallengeOf(member), 0);
        assertEq(stakeRegistry.lockedBalanceOf(member), BOND);
        assertEq(stakeRegistry.lockedBalanceOf(challenger), 0);
    }

    function testApplicationDefaultIfNobodyDefends() public {
        uint256 applicationId = _apply(applicant, "proof");

        vm.prank(challenger);
        registry.challengeApplication(applicationId, keccak256("bad-proof"));
        assertEq(arbitrator.nextDisputeId(), 1);

        vm.warp(block.timestamp + RESPONSE_DURATION);
        registry.claimApplicationDefault(applicationId);

        assertFalse(registry.isVerified(applicant));
        assertEq(stakeRegistry.totalBalanceOf(applicant), 90 ether);
        assertEq(stakeRegistry.totalBalanceOf(challenger), 100 ether);
        assertEq(token.balanceOf(challenger), 10 ether);
    }

    function testMemberDefendsAndReceivesLosingChallengeBond() public {
        _verifyUnchallenged(member);

        vm.prank(challenger);
        uint256 challengeId = registry.challengeMember(member, keccak256("member-suspicious"));

        vm.prank(defender);
        vm.expectRevert(OptimisticIdentityRegistry.ChallengedIdentityOnly.selector);
        registry.defendMember(challengeId, keccak256("member-defense"), 0);
        vm.prank(member);
        uint256 disputeId = registry.defendMember(challengeId, keccak256("member-defense"), 0);

        arbitrator.rule(disputeId, 1);
        registry.resolveMemberChallenge(challengeId);

        assertTrue(registry.isVerified(member));
        assertEq(registry.activeMemberChallengeOf(member), 0);
        assertEq(stakeRegistry.lockedBalanceOf(member, StakeContext.IDENTITY_BOND), BOND);
        assertEq(token.balanceOf(member), 10 ether);
    }

    function testMemberChallengeDefaultRemovesAndSlashesIdentityBond() public {
        _verifyUnchallenged(member);

        vm.prank(challenger);
        uint256 challengeId = registry.challengeMember(member, keccak256("member-suspicious"));

        vm.warp(block.timestamp + RESPONSE_DURATION);
        registry.claimMemberChallengeDefault(challengeId);

        assertFalse(registry.isVerified(member));
        assertEq(uint256(registry.statusOf(member)), uint256(IIdentityRegistry.IdentityStatus.Revoked));
        assertEq(stakeRegistry.totalBalanceOf(member), 90 ether);
        assertEq(token.balanceOf(challenger), 10 ether);
    }

    function testVoluntaryExitIsDelayedAndReleasesRegistryBond() public {
        _verifyUnchallenged(member);

        vm.prank(member);
        registry.requestExit();

        vm.prank(member);
        vm.expectRevert(OptimisticIdentityRegistry.ExitWindowOpen.selector);
        registry.finalizeExit();

        vm.warp(block.timestamp + EXIT_DELAY);

        vm.prank(member);
        registry.finalizeExit();

        assertFalse(registry.isVerified(member));
        assertEq(stakeRegistry.lockedBalanceOf(member, StakeContext.IDENTITY_BOND), 0);
        assertEq(stakeRegistry.withdrawableBalanceOf(member), 100 ether);
    }

    function testExitDisablesEligibilityWhileItsBondRemainsChallengeable() public {
        _verifyUnchallenged(member);
        vm.prank(member);
        registry.requestExit();
        assertFalse(registry.isVerified(member));
        assertFalse(registry.hasUniqueUserId(member));
        assertEq(uint256(registry.statusOf(member)), uint256(IIdentityRegistry.IdentityStatus.Exiting));
        assertEq(stakeRegistry.lockedBalanceOf(member), BOND);
        vm.prank(challenger);
        uint256 challengeId = registry.challengeMember(member, keccak256("review"));

        vm.warp(block.timestamp + RESPONSE_DURATION);
        registry.claimMemberChallengeDefault(challengeId);
        assertEq(registry.exitAvailableAt(member), 0);
        _verifyUnchallenged(member);
        assertEq(registry.exitAvailableAt(member), 0);
        vm.prank(member);
        vm.expectRevert(OptimisticIdentityRegistry.InvalidStatus.selector);
        registry.finalizeExit();
        assertEq(stakeRegistry.lockedBalanceOf(member), BOND);
    }

    function testExitPausedByActiveChallenge() public {
        _verifyUnchallenged(member);

        vm.prank(member);
        registry.requestExit();

        vm.prank(challenger);
        registry.challengeMember(member, keccak256("during-exit"));

        vm.warp(block.timestamp + EXIT_DELAY);

        vm.prank(member);
        vm.expectRevert(OptimisticIdentityRegistry.ActiveChallenge.selector);
        registry.finalizeExit();
    }

    function _newMiniMeRegistry()
        internal
        returns (MockMiniMeHoney hny, StakeRegistry miniStake, OptimisticIdentityRegistry miniId)
    {
        hny = new MockMiniMeHoney("Honey", "HNY");
        miniStake = new StakeRegistry(hny, owner);
        miniId = new OptimisticIdentityRegistry(
            miniStake, arbitrator, BOND, BOND, BOND, CHALLENGE_DURATION, RESPONSE_DURATION, EXIT_DELAY
        );
        vm.startPrank(owner);
        miniStake.setManager(StakeContext.IDENTITY_BOND, address(miniId));
        miniStake.setManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(miniId));
        miniStake.setManager(StakeContext.REGISTRY_RESPONSE_BOND, address(miniId));
        vm.stopPrank();
    }

    function testDepositAndApplyWithStandardERC20Lifecycle() public {
        address fresh = address(0x1234);
        token.mint(fresh, 50 ether);
        vm.startPrank(fresh);
        token.approve(address(stakeRegistry), 20 ether);
        stakeRegistry.deposit(20 ether);
        token.approve(address(registry), BOND);
        uint256 id = registry.depositAndApply(keccak256("direct"));
        vm.stopPrank();

        assertEq(id, 1);
        assertEq(token.balanceOf(address(registry)), 0);
        assertEq(token.allowance(address(registry), address(stakeRegistry)), 0);
        assertEq(token.allowance(fresh, address(registry)), 0);
        assertEq(stakeRegistry.withdrawableBalanceOf(fresh), 20 ether);
        assertEq(stakeRegistry.lockedBalanceOf(fresh, StakeContext.IDENTITY_BOND), BOND);
        assertEq(stakeRegistry.managerAllowance(fresh, StakeContext.IDENTITY_BOND, address(registry)), 0);

        vm.warp(block.timestamp + CHALLENGE_DURATION);
        registry.finalizeApplication(id);
        assertTrue(registry.isVerified(fresh));

        vm.prank(fresh);
        registry.requestExit();
        vm.warp(block.timestamp + EXIT_DELAY);
        vm.prank(fresh);
        registry.finalizeExit();
        assertFalse(registry.isVerified(fresh));
        assertEq(stakeRegistry.withdrawableBalanceOf(fresh), 30 ether);
        assertEq(stakeRegistry.lockedBalanceOf(fresh), 0);
    }

    function testMiniMeApproveAndCallAppliesInOneTransaction() public {
        (MockMiniMeHoney hny, StakeRegistry miniStake, OptimisticIdentityRegistry miniId) = _newMiniMeRegistry();
        address alice = address(0xA11C);
        hny.mint(alice, 40 ether);
        vm.startPrank(alice);
        hny.approve(address(miniStake), 15 ether);
        miniStake.deposit(15 ether);
        bytes32 evidence = keccak256("passport-v3");
        assertTrue(hny.approveAndCall(address(miniId), BOND, abi.encode(evidence)));
        vm.stopPrank();

        assertEq(miniId.applicationCount(), 1);
        assertEq(miniId.latestApplicationOf(alice), 1);
        assertEq(hny.balanceOf(alice), 15 ether);
        assertEq(hny.balanceOf(address(miniId)), 0);
        assertEq(hny.allowance(alice, address(miniId)), 0);
        assertEq(hny.allowance(address(miniId), address(miniStake)), 0);
        assertEq(miniStake.withdrawableBalanceOf(alice), 15 ether);
        assertEq(miniStake.lockedBalanceOf(alice, StakeContext.IDENTITY_BOND), BOND);
        assertEq(miniStake.managerAllowance(alice, StakeContext.IDENTITY_BOND, address(miniId)), 0);

        vm.warp(block.timestamp + CHALLENGE_DURATION);
        miniId.finalizeApplication(1);
        assertTrue(miniId.isVerified(alice));
    }

    function testReceiveApprovalRejectsInvalidCallerTokenAmountDataAndDuplicates() public {
        (MockMiniMeHoney hny,, OptimisticIdentityRegistry miniId) = _newMiniMeRegistry();
        MockERC20 otherToken = new MockERC20("Other", "OTH");
        address alice = address(0xA11C);
        hny.mint(alice, 50 ether);
        bytes memory validData = abi.encode(keccak256("ok"));

        // Wrong msg.sender
        vm.prank(alice);
        vm.expectRevert(OptimisticIdentityRegistry.InvalidToken.selector);
        miniId.receiveApproval(alice, BOND, address(hny), validData);

        // Wrong token arg even when called by stakeToken
        vm.prank(address(hny));
        vm.expectRevert(OptimisticIdentityRegistry.InvalidToken.selector);
        miniId.receiveApproval(alice, BOND, address(otherToken), validData);

        // Zero from or wrong amount
        vm.prank(address(hny));
        vm.expectRevert(OptimisticIdentityRegistry.InvalidAmount.selector);
        miniId.receiveApproval(address(0), BOND, address(hny), validData);

        vm.prank(alice);
        vm.expectRevert(OptimisticIdentityRegistry.InvalidAmount.selector);
        hny.approveAndCall(address(miniId), BOND - 1, validData);

        vm.prank(alice);
        vm.expectRevert(OptimisticIdentityRegistry.InvalidAmount.selector);
        hny.approveAndCall(address(miniId), BOND + 1, validData);

        // Invalid data lengths: 0, 31, 33, 64
        uint256[4] memory badLengths = [uint256(0), 31, 33, 64];
        for (uint256 i; i < badLengths.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(OptimisticIdentityRegistry.InvalidEvidenceData.selector);
            hny.approveAndCall(address(miniId), BOND, new bytes(badLengths[i]));
        }

        // Duplicate pending application rejected
        vm.prank(alice);
        hny.approveAndCall(address(miniId), BOND, validData);
        vm.prank(alice);
        vm.expectRevert(OptimisticIdentityRegistry.AlreadyApplied.selector);
        hny.approveAndCall(address(miniId), BOND, validData);

        // Duplicate verified identity rejected
        vm.warp(block.timestamp + CHALLENGE_DURATION);
        miniId.finalizeApplication(1);
        vm.prank(alice);
        vm.expectRevert(OptimisticIdentityRegistry.AlreadyVerified.selector);
        hny.approveAndCall(address(miniId), BOND, validData);
    }

    function testDepositAndApplyBlocksReentrancy() public {
        ReentrantIdentityToken rToken = new ReentrantIdentityToken();
        StakeRegistry rStake = new StakeRegistry(IERC20(address(rToken)), owner);
        OptimisticIdentityRegistry rId = new OptimisticIdentityRegistry(
            rStake, arbitrator, BOND, BOND, BOND, CHALLENGE_DURATION, RESPONSE_DURATION, EXIT_DELAY
        );
        vm.startPrank(owner);
        rStake.setManager(StakeContext.IDENTITY_BOND, address(rId));
        rStake.setManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(rId));
        rStake.setManager(StakeContext.REGISTRY_RESPONSE_BOND, address(rId));
        vm.stopPrank();

        rToken.mint(applicant, 20 ether);
        rToken.arm(rId);
        vm.startPrank(applicant);
        rToken.approve(address(rId), BOND);
        rId.depositAndApply(keccak256("safe"));
        vm.stopPrank();

        assertEq(rToken.reentrySelector(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        assertEq(rId.applicationCount(), 1);
    }

    function testFuzzMiniMeApproveAndCallEvidenceHash(bytes32 evidenceHash) public {
        (MockMiniMeHoney hny, StakeRegistry miniStake, OptimisticIdentityRegistry miniId) = _newMiniMeRegistry();
        address alice = address(0xA11C);
        hny.mint(alice, BOND);
        vm.prank(alice);
        assertTrue(hny.approveAndCall(address(miniId), BOND, abi.encode(evidenceHash)));
        assertEq(miniId.applicationCount(), 1);
        (,, bytes32 storedEvidence,,,,,,,,,) = miniId.applications(1);
        assertEq(storedEvidence, evidenceHash);
        assertEq(hny.balanceOf(address(miniId)), 0);
        assertEq(miniStake.lockedBalanceOf(alice, StakeContext.IDENTITY_BOND), BOND);
    }

    function testDepositAndApplyChallengeDefenseRejectionAndNoDecision() public {
        address alice = address(0xA11C);
        address bob = address(0xB0BB);
        token.mint(alice, 40 ether);
        token.mint(bob, 40 ether);

        // Alice applies via depositAndApply, is challenged, defends, and loses (ruling = 2).
        vm.startPrank(alice);
        token.approve(address(stakeRegistry), 20 ether);
        stakeRegistry.deposit(20 ether);
        stakeRegistry.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(registry), 20 ether);
        token.approve(address(registry), BOND);
        uint256 appAlice = registry.depositAndApply(keccak256("alice-proof"));
        vm.stopPrank();

        vm.prank(challenger);
        registry.challengeApplication(appAlice, keccak256("challenge-alice"));
        vm.prank(alice);
        uint256 disputeAlice = registry.defendApplication(appAlice, keccak256("defend-alice"), 0);
        arbitrator.rule(disputeAlice, 2);
        registry.resolveApplication(appAlice);

        assertFalse(registry.isVerified(alice));
        assertEq(uint256(registry.statusOf(alice)), uint256(IIdentityRegistry.IdentityStatus.Revoked));
        assertEq(stakeRegistry.lockedBalanceOf(alice), 0);
        assertEq(token.balanceOf(address(registry)), 0);
        assertEq(token.allowance(address(registry), address(stakeRegistry)), 0);

        // Bob applies via depositAndApply, is challenged, defends, and gets no decision (ruling = 0).
        vm.startPrank(bob);
        token.approve(address(stakeRegistry), 20 ether);
        stakeRegistry.deposit(20 ether);
        stakeRegistry.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(registry), 20 ether);
        token.approve(address(registry), BOND);
        uint256 appBob = registry.depositAndApply(keccak256("bob-proof"));
        vm.stopPrank();

        vm.prank(challenger);
        registry.challengeApplication(appBob, keccak256("challenge-bob"));
        vm.prank(bob);
        uint256 disputeBob = registry.defendApplication(appBob, keccak256("defend-bob"), 0);
        arbitrator.rule(disputeBob, 0);
        registry.resolveApplication(appBob);

        assertFalse(registry.isVerified(bob));
        assertEq(stakeRegistry.lockedBalanceOf(bob), 0);
        assertEq(stakeRegistry.withdrawableBalanceOf(bob), 30 ether);
        assertEq(token.balanceOf(address(registry)), 0);
    }

    function testMiniMeApproveAndCallConsecutiveUsersAndSettlements() public {
        (MockMiniMeHoney hny, StakeRegistry miniStake, OptimisticIdentityRegistry miniId) = _newMiniMeRegistry();
        address alice = address(0xA11C);
        address bob = address(0xB0BB);
        address ch = address(0xC4A1);
        hny.mint(alice, 40 ether);
        hny.mint(bob, 40 ether);
        hny.mint(ch, 40 ether);

        // Prep challenger + response bond deposits inside StakeRegistry.
        vm.startPrank(ch);
        hny.approve(address(miniStake), 40 ether);
        miniStake.deposit(40 ether);
        miniStake.approveManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(miniId), 40 ether);
        vm.stopPrank();

        // Consecutive MiniMe approveAndCall applications by distinct accounts.
        vm.prank(alice);
        assertTrue(hny.approveAndCall(address(miniId), BOND, abi.encode(keccak256("alice"))));
        vm.prank(bob);
        assertTrue(hny.approveAndCall(address(miniId), BOND, abi.encode(keccak256("bob"))));

        assertEq(miniId.applicationCount(), 2);
        assertEq(hny.balanceOf(address(miniId)), 0);
        assertEq(hny.allowance(address(miniId), address(miniStake)), 0);
        assertEq(hny.allowance(alice, address(miniId)), 0);
        assertEq(hny.allowance(bob, address(miniId)), 0);
        assertEq(miniStake.lockedBalanceOf(alice, StakeContext.IDENTITY_BOND), BOND);
        assertEq(miniStake.lockedBalanceOf(bob, StakeContext.IDENTITY_BOND), BOND);

        // Fund response bonds and settle Alice as rejected (ruling = 2) and Bob as no-decision (ruling = 0).
        vm.startPrank(alice);
        hny.approve(address(miniStake), BOND);
        miniStake.deposit(BOND);
        miniStake.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(miniId), BOND);
        vm.stopPrank();
        vm.startPrank(bob);
        hny.approve(address(miniStake), BOND);
        miniStake.deposit(BOND);
        miniStake.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(miniId), BOND);
        vm.stopPrank();

        vm.prank(ch);
        miniId.challengeApplication(1, keccak256("c1"));
        vm.prank(alice);
        uint256 d1 = miniId.defendApplication(1, keccak256("r1"), 0);
        arbitrator.rule(d1, 2);
        miniId.resolveApplication(1);
        assertEq(uint256(miniId.statusOf(alice)), uint256(IIdentityRegistry.IdentityStatus.Revoked));
        assertEq(miniStake.lockedBalanceOf(alice), 0);
        assertEq(hny.balanceOf(ch), 20 ether);

        vm.prank(ch);
        miniId.challengeApplication(2, keccak256("c2"));
        vm.prank(bob);
        uint256 d2 = miniId.defendApplication(2, keccak256("r2"), 0);
        arbitrator.rule(d2, 0);
        miniId.resolveApplication(2);
        assertFalse(miniId.isVerified(bob));
        assertEq(miniStake.lockedBalanceOf(bob), 0);
        assertEq(miniStake.withdrawableBalanceOf(bob), 20 ether);
        assertEq(hny.balanceOf(address(miniId)), 0);
    }

    function _verifyUnchallenged(address account) internal returns (uint256 applicationId) {
        applicationId = _apply(account, "proof");
        vm.warp(block.timestamp + CHALLENGE_DURATION);
        registry.finalizeApplication(applicationId);
    }

    function _apply(address account, string memory salt) internal returns (uint256 applicationId) {
        vm.prank(account);
        applicationId = registry.applyForVerification(keccak256(bytes(salt)));
    }

    function _fundAndDeposit(address account, uint256 amount) internal {
        token.mint(account, amount);
        vm.startPrank(account);
        token.approve(address(stakeRegistry), type(uint256).max);
        stakeRegistry.deposit(amount);
        stakeRegistry.approveManager(StakeContext.IDENTITY_BOND, address(registry), type(uint256).max);
        stakeRegistry.approveManager(StakeContext.REGISTRY_CHALLENGE_BOND, address(registry), type(uint256).max);
        stakeRegistry.approveManager(StakeContext.REGISTRY_RESPONSE_BOND, address(registry), type(uint256).max);
        vm.stopPrank();
    }
}
