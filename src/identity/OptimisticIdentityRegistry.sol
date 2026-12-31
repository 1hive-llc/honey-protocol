// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IIdentityRegistry} from "./IIdentityRegistry.sol";
import {IStakeRegistry} from "../staking/IStakeRegistry.sol";
import {StakeContext} from "../staking/StakeContext.sol";
import {IOptimisticArbitrator} from "../optimistic/IOptimisticArbitrator.sol";
import {IApproveAndCallFallBack} from "../token/IApproveAndCallFallBack.sol";
import {IERC20} from "../token/IERC20.sol";
import {SafeERC20} from "../token/SafeERC20.sol";

/// @notice MVP optimistic identity registry backed by generic ERC20 stake bonds and court rulings.
/// @dev This contract is an implementation scaffold for the Honey v2 roadmap. It keeps on-chain
///      identity data minimal: accounts, statuses, opaque evidence hashes, bonds, and dispute ids.
contract OptimisticIdentityRegistry is IIdentityRegistry, IApproveAndCallFallBack, ReentrancyGuard {
    using SafeERC20 for IERC20;
    enum ApplicationStatus {
        None,
        Pending,
        Challenged,
        Verified,
        Rejected,
        NoDecision
    }

    enum MemberChallengeStatus {
        None,
        PendingResponse,
        Disputed,
        MemberWon,
        ChallengerWon,
        NoDecision
    }

    struct Application {
        address account;
        address applicant;
        bytes32 evidenceHash;
        uint64 submittedAt;
        uint64 challengeDeadline;
        ApplicationStatus status;
        address challenger;
        address defender;
        uint64 responseDeadline;
        bytes32 challengeEvidenceHash;
        bytes32 responseEvidenceHash;
        uint256 disputeId;
    }

    struct MemberChallenge {
        address member;
        address challenger;
        address defender;
        bytes32 evidenceHash;
        bytes32 responseEvidenceHash;
        uint64 challengedAt;
        uint64 responseDeadline;
        MemberChallengeStatus status;
        uint256 disputeId;
    }

    error ZeroAddress();
    error ZeroDuration();
    error AlreadyVerified();
    error AlreadyApplied();
    error ApplicationNotPending();
    error ChallengeWindowOpen();
    error ChallengeWindowClosed();
    error InvalidStatus();
    error ResponseWindowClosed();
    error ResponseWindowOpen();
    error NotVerified();
    error NotRuled();
    error InvalidRuling();
    error ExitWindowOpen();
    error ActiveChallenge();
    error ChallengedIdentityOnly();
    error ArbitrationFeeExceedsBonds();
    error InvalidToken();
    error InvalidAmount();
    error InvalidEvidenceData();
    error TransferFailed();

    IStakeRegistry public immutable stakeRegistry;
    IOptimisticArbitrator public immutable arbitrator;

    uint256 public immutable applicationBond;
    uint256 public immutable challengeBond;
    uint256 public immutable responseBond;
    uint64 public immutable challengeDuration;
    uint64 public immutable responseDuration;
    uint64 public immutable exitDelay;

    uint256 public applicationCount;
    uint256 public memberChallengeCount;

    mapping(address => IdentityStatus) private _status;
    mapping(address => uint256) public latestApplicationOf;
    mapping(address => uint256) public activeMemberChallengeOf;
    mapping(address => uint64) public exitAvailableAt;
    mapping(uint256 => Application) public applications;
    mapping(uint256 => MemberChallenge) public memberChallenges;

    mapping(uint256 applicationId => uint256 fee) private applicationFeeAtChallenge;
    mapping(uint256 challengeId => uint256 fee) private memberFeeAtChallenge;

    event ApplicationSubmitted(
        uint256 indexed applicationId,
        address indexed account,
        address indexed applicant,
        bytes32 evidenceHash,
        uint64 challengeDeadline
    );
    event ApplicationChallenged(uint256 indexed applicationId, address indexed challenger, bytes32 evidenceHash);
    event ApplicationDisputeOpened(uint256 indexed applicationId, uint256 indexed disputeId);
    event ApplicationNoDecision(uint256 indexed applicationId, address indexed account);
    event ApplicationDefended(uint256 indexed applicationId, address indexed defender, bytes32 evidenceHash);
    event ApplicationFinalized(uint256 indexed applicationId, address indexed account);
    event ApplicationRejected(uint256 indexed applicationId, address indexed account);
    event MemberChallengeSubmitted(
        uint256 indexed challengeId, address indexed member, address indexed challenger, bytes32 evidenceHash
    );
    event MemberChallengeDefended(
        uint256 indexed challengeId, address indexed defender, uint256 disputeId, bytes32 evidenceHash
    );
    event MemberChallengeResolved(uint256 indexed challengeId, address indexed member, uint256 ruling);
    event ExitRequested(address indexed account, uint64 availableAt);
    event ExitFinalized(address indexed account);

    constructor(
        IStakeRegistry stakeRegistry_,
        IOptimisticArbitrator arbitrator_,
        uint256 applicationBond_,
        uint256 challengeBond_,
        uint256 responseBond_,
        uint64 challengeDuration_,
        uint64 responseDuration_,
        uint64 exitDelay_
    ) {
        if (address(stakeRegistry_) == address(0) || address(arbitrator_) == address(0)) {
            revert ZeroAddress();
        }
        if (challengeDuration_ == 0 || responseDuration_ == 0 || exitDelay_ == 0) revert ZeroDuration();
        stakeRegistry = stakeRegistry_;
        arbitrator = arbitrator_;
        applicationBond = applicationBond_;
        challengeBond = challengeBond_;
        responseBond = responseBond_;
        challengeDuration = challengeDuration_;
        responseDuration = responseDuration_;
        exitDelay = exitDelay_;
    }

    function applyForVerification(bytes32 evidenceHash) external nonReentrant returns (uint256 applicationId) {
        address account = msg.sender;
        applicationId = _createApplication(account, account, evidenceHash);
        stakeRegistry.allocate(account, StakeContext.IDENTITY_BOND, _applicationLockId(applicationId), applicationBond);
        emit ApplicationSubmitted(
            applicationId, account, account, evidenceHash, applications[applicationId].challengeDeadline
        );
    }

    /// @notice Deposit the exact application bond and apply in one call (requires ERC20 allowance for this registry).
    function depositAndApply(bytes32 evidenceHash) external nonReentrant returns (uint256 applicationId) {
        return _depositAndApply(msg.sender, evidenceHash);
    }

    /// @notice MiniMe approveAndCall receiver: deposit exact `applicationBond` and apply in a single transaction.
    function receiveApproval(address from, uint256 amount, address token, bytes calldata data)
        external
        override
        nonReentrant
    {
        IERC20 stakeToken = stakeRegistry.stakeToken();
        if (msg.sender != address(stakeToken) || token != address(stakeToken)) revert InvalidToken();
        if (from == address(0) || amount != applicationBond) revert InvalidAmount();
        if (data.length != 32) revert InvalidEvidenceData();
        bytes32 evidenceHash = abi.decode(data, (bytes32));
        _depositAndApply(from, evidenceHash);
    }

    function _createApplication(address account, address applicant, bytes32 evidenceHash)
        internal
        returns (uint256 applicationId)
    {
        if (_status[account] == IdentityStatus.Verified || _status[account] == IdentityStatus.Exiting) {
            revert AlreadyVerified();
        }
        uint256 latest = latestApplicationOf[account];
        if (latest != 0) {
            ApplicationStatus latestStatus = applications[latest].status;
            if (latestStatus == ApplicationStatus.Pending || latestStatus == ApplicationStatus.Challenged) {
                revert AlreadyApplied();
            }
        }

        delete exitAvailableAt[account];
        applicationId = ++applicationCount;
        uint64 deadline = uint64(block.timestamp) + challengeDuration;
        applications[applicationId] = Application({
            account: account,
            applicant: applicant,
            evidenceHash: evidenceHash,
            submittedAt: uint64(block.timestamp),
            challengeDeadline: deadline,
            status: ApplicationStatus.Pending,
            challenger: address(0),
            defender: address(0),
            responseDeadline: 0,
            challengeEvidenceHash: bytes32(0),
            responseEvidenceHash: bytes32(0),
            disputeId: 0
        });
        latestApplicationOf[account] = applicationId;
    }

    function _depositAndApply(address account, bytes32 evidenceHash) internal returns (uint256 applicationId) {
        applicationId = _createApplication(account, account, evidenceHash);
        IERC20 stakeToken = stakeRegistry.stakeToken();
        uint256 beforeBalance = stakeToken.balanceOf(address(this));
        stakeToken.safeTransferFrom(account, address(this), applicationBond);
        if (stakeToken.balanceOf(address(this)) != beforeBalance + applicationBond) revert TransferFailed();
        if (!stakeToken.approve(address(stakeRegistry), applicationBond)) revert TransferFailed();
        stakeRegistry.depositAndAllocate(
            account, StakeContext.IDENTITY_BOND, _applicationLockId(applicationId), applicationBond
        );
        emit ApplicationSubmitted(
            applicationId, account, account, evidenceHash, applications[applicationId].challengeDeadline
        );
    }

    function finalizeApplication(uint256 applicationId) external {
        Application storage application = applications[applicationId];
        if (application.status != ApplicationStatus.Pending) revert ApplicationNotPending();
        if (block.timestamp < application.challengeDeadline) revert ChallengeWindowOpen();
        if (arbitrator.arbitrationCost() > _bondFeeLimit()) revert ArbitrationFeeExceedsBonds();
        application.status = ApplicationStatus.Verified;
        _status[application.account] = IdentityStatus.Verified;
        emit ApplicationFinalized(applicationId, application.account);
    }

    function challengeApplication(uint256 applicationId, bytes32 evidenceHash) external {
        Application storage application = applications[applicationId];
        if (application.status != ApplicationStatus.Pending) revert ApplicationNotPending();
        if (block.timestamp >= application.challengeDeadline) revert ChallengeWindowClosed();

        applicationFeeAtChallenge[applicationId] = arbitrator.arbitrationCost();
        application.status = ApplicationStatus.Challenged;
        application.challenger = msg.sender;
        application.responseDeadline = uint64(block.timestamp) + responseDuration;
        application.challengeEvidenceHash = evidenceHash;
        stakeRegistry.allocate(
            msg.sender, StakeContext.REGISTRY_CHALLENGE_BOND, _applicationChallengeLockId(applicationId), challengeBond
        );
        emit ApplicationChallenged(applicationId, msg.sender, evidenceHash);
    }

    function defendApplication(uint256 applicationId, bytes32 evidenceHash, uint256 maxFee)
        external
        returns (uint256 disputeId)
    {
        Application storage application = applications[applicationId];
        if (msg.sender != application.account) revert ChallengedIdentityOnly();
        if (application.status != ApplicationStatus.Challenged) revert InvalidStatus();
        if (block.timestamp >= application.responseDeadline) revert ResponseWindowClosed();
        if (application.defender != address(0)) revert InvalidStatus();

        application.defender = msg.sender;
        application.responseEvidenceHash = evidenceHash;
        stakeRegistry.allocate(
            msg.sender, StakeContext.REGISTRY_RESPONSE_BOND, _applicationResponseLockId(applicationId), responseBond
        );
        disputeId = arbitrator.createDispute(
            2,
            abi.encode(
                "REGISTRY_APPLICATION",
                applicationId,
                application.account,
                application.challengeEvidenceHash,
                evidenceHash
            ),
            msg.sender,
            _cappedFee(maxFee)
        );
        application.disputeId = disputeId;
        emit ApplicationDisputeOpened(applicationId, disputeId);
        emit ApplicationDefended(applicationId, msg.sender, evidenceHash);
    }

    function claimApplicationDefault(uint256 applicationId) external {
        Application storage application = applications[applicationId];
        if (application.status != ApplicationStatus.Challenged) revert InvalidStatus();
        if (block.timestamp < application.responseDeadline) revert ResponseWindowOpen();
        if (application.defender != address(0)) revert InvalidStatus();
        if (applicationFeeAtChallenge[applicationId] > _bondFeeLimit()) {
            _closeApplicationWithoutDecision(applicationId, application);
            return;
        }
        _rejectApplication(applicationId, application);
    }

    function resolveApplication(uint256 applicationId) external {
        Application storage application = applications[applicationId];
        if (application.status != ApplicationStatus.Challenged) revert InvalidStatus();
        if (application.defender == address(0)) revert InvalidStatus();

        (bool ruled, uint256 ruling) = arbitrator.getRuling(application.disputeId);
        if (!ruled) revert NotRuled();
        if (ruling == 0) {
            _closeApplicationWithoutDecision(applicationId, application);
            return;
        }
        if (ruling == 1) {
            if (arbitrator.arbitrationCost() > _bondFeeLimit()) revert ArbitrationFeeExceedsBonds();
            application.status = ApplicationStatus.Verified;
            _status[application.account] = IdentityStatus.Verified;
            stakeRegistry.release(
                application.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _applicationResponseLockId(applicationId),
                responseBond
            );
            stakeRegistry.slash(
                application.challenger,
                StakeContext.REGISTRY_CHALLENGE_BOND,
                _applicationChallengeLockId(applicationId),
                application.account,
                challengeBond
            );
            emit ApplicationFinalized(applicationId, application.account);
        } else if (ruling == 2) {
            _rejectApplication(applicationId, application);
            stakeRegistry.slash(
                application.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _applicationResponseLockId(applicationId),
                application.challenger,
                responseBond
            );
        } else {
            revert InvalidRuling();
        }
    }

    function challengeMember(address member, bytes32 evidenceHash) external returns (uint256 challengeId) {
        if (_status[member] != IdentityStatus.Verified && _status[member] != IdentityStatus.Exiting) {
            revert NotVerified();
        }
        if (activeMemberChallengeOf[member] != 0) revert ActiveChallenge();

        challengeId = ++memberChallengeCount;
        memberFeeAtChallenge[challengeId] = arbitrator.arbitrationCost();
        uint64 responseDeadline = uint64(block.timestamp) + responseDuration;
        memberChallenges[challengeId] = MemberChallenge({
            member: member,
            challenger: msg.sender,
            defender: address(0),
            evidenceHash: evidenceHash,
            responseEvidenceHash: bytes32(0),
            challengedAt: uint64(block.timestamp),
            responseDeadline: responseDeadline,
            status: MemberChallengeStatus.PendingResponse,
            disputeId: 0
        });
        activeMemberChallengeOf[member] = challengeId;
        stakeRegistry.allocate(
            msg.sender, StakeContext.REGISTRY_CHALLENGE_BOND, _memberChallengeLockId(challengeId), challengeBond
        );
        emit MemberChallengeSubmitted(challengeId, member, msg.sender, evidenceHash);
    }

    function defendMember(uint256 challengeId, bytes32 evidenceHash, uint256 maxFee)
        external
        returns (uint256 disputeId)
    {
        MemberChallenge storage memberChallenge = memberChallenges[challengeId];
        if (msg.sender != memberChallenge.member) revert ChallengedIdentityOnly();
        if (memberChallenge.status != MemberChallengeStatus.PendingResponse) revert InvalidStatus();
        if (block.timestamp >= memberChallenge.responseDeadline) revert ResponseWindowClosed();

        memberChallenge.defender = msg.sender;
        memberChallenge.responseEvidenceHash = evidenceHash;
        memberChallenge.status = MemberChallengeStatus.Disputed;
        stakeRegistry.allocate(
            msg.sender, StakeContext.REGISTRY_RESPONSE_BOND, _memberResponseLockId(challengeId), responseBond
        );
        disputeId = arbitrator.createDispute(
            2,
            abi.encode(
                "REGISTRY_MEMBER", challengeId, memberChallenge.member, memberChallenge.evidenceHash, evidenceHash
            ),
            msg.sender,
            _cappedFee(maxFee)
        );
        memberChallenge.disputeId = disputeId;
        emit MemberChallengeDefended(challengeId, msg.sender, disputeId, evidenceHash);
    }

    function claimMemberChallengeDefault(uint256 challengeId) external {
        MemberChallenge storage memberChallenge = memberChallenges[challengeId];
        if (memberChallenge.status != MemberChallengeStatus.PendingResponse) revert InvalidStatus();
        if (block.timestamp < memberChallenge.responseDeadline) revert ResponseWindowOpen();
        if (memberFeeAtChallenge[challengeId] > _bondFeeLimit()) {
            _closeMemberChallengeWithoutDecision(challengeId, memberChallenge);
            return;
        }
        _memberChallengerWins(challengeId, memberChallenge);
    }

    function resolveMemberChallenge(uint256 challengeId) external {
        MemberChallenge storage memberChallenge = memberChallenges[challengeId];
        if (memberChallenge.status != MemberChallengeStatus.Disputed) revert InvalidStatus();
        (bool ruled, uint256 ruling) = arbitrator.getRuling(memberChallenge.disputeId);
        if (!ruled) revert NotRuled();
        if (ruling == 1) {
            memberChallenge.status = MemberChallengeStatus.MemberWon;
            activeMemberChallengeOf[memberChallenge.member] = 0;
            stakeRegistry.release(
                memberChallenge.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _memberResponseLockId(challengeId),
                responseBond
            );
            stakeRegistry.slash(
                memberChallenge.challenger,
                StakeContext.REGISTRY_CHALLENGE_BOND,
                _memberChallengeLockId(challengeId),
                memberChallenge.member,
                challengeBond
            );
            emit MemberChallengeResolved(challengeId, memberChallenge.member, ruling);
        } else if (ruling == 2) {
            _memberChallengerWins(challengeId, memberChallenge);
            stakeRegistry.slash(
                memberChallenge.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _memberResponseLockId(challengeId),
                memberChallenge.challenger,
                responseBond
            );
        } else if (ruling == 0) {
            _closeMemberChallengeWithoutDecision(challengeId, memberChallenge);
        } else {
            revert InvalidRuling();
        }
    }

    function requestExit() external {
        if (_status[msg.sender] != IdentityStatus.Verified) revert NotVerified();
        if (activeMemberChallengeOf[msg.sender] != 0) revert ActiveChallenge();
        uint64 availableAt = uint64(block.timestamp) + exitDelay;
        _status[msg.sender] = IdentityStatus.Exiting;
        exitAvailableAt[msg.sender] = availableAt;
        emit ExitRequested(msg.sender, availableAt);
    }

    function finalizeExit() external {
        if (_status[msg.sender] != IdentityStatus.Exiting) revert InvalidStatus();
        if (activeMemberChallengeOf[msg.sender] != 0) revert ActiveChallenge();
        uint64 availableAt = exitAvailableAt[msg.sender];
        if (availableAt == 0) revert InvalidStatus();
        if (block.timestamp < availableAt) revert ExitWindowOpen();

        _status[msg.sender] = IdentityStatus.Revoked;
        exitAvailableAt[msg.sender] = 0;
        uint256 applicationId = latestApplicationOf[msg.sender];
        stakeRegistry.release(
            msg.sender, StakeContext.IDENTITY_BOND, _applicationLockId(applicationId), applicationBond
        );
        emit ExitFinalized(msg.sender);
    }

    function isVerified(address account) external view returns (bool) {
        return _status[account] == IdentityStatus.Verified;
    }

    function hasUniqueUserId(address account) external view returns (bool) {
        return _status[account] == IdentityStatus.Verified;
    }

    function uniqueUserId(address account) external pure returns (address) {
        return account;
    }

    function statusOf(address identity) external view returns (IdentityStatus) {
        return _status[identity];
    }

    function _bondFeeLimit() private view returns (uint256) {
        uint256 limit = applicationBond < challengeBond ? applicationBond : challengeBond;
        return limit < responseBond ? limit : responseBond;
    }

    function _cappedFee(uint256 maxFee) private view returns (uint256) {
        uint256 limit = _bondFeeLimit();
        return maxFee < limit ? maxFee : limit;
    }

    function _closeApplicationWithoutDecision(uint256 applicationId, Application storage application) private {
        application.status = ApplicationStatus.NoDecision;
        stakeRegistry.release(
            application.account, StakeContext.IDENTITY_BOND, _applicationLockId(applicationId), applicationBond
        );
        stakeRegistry.release(
            application.challenger,
            StakeContext.REGISTRY_CHALLENGE_BOND,
            _applicationChallengeLockId(applicationId),
            challengeBond
        );
        if (application.defender != address(0)) {
            stakeRegistry.release(
                application.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _applicationResponseLockId(applicationId),
                responseBond
            );
        }
        emit ApplicationNoDecision(applicationId, application.account);
    }

    function _closeMemberChallengeWithoutDecision(uint256 challengeId, MemberChallenge storage memberChallenge)
        private
    {
        memberChallenge.status = MemberChallengeStatus.NoDecision;
        activeMemberChallengeOf[memberChallenge.member] = 0;
        stakeRegistry.release(
            memberChallenge.challenger,
            StakeContext.REGISTRY_CHALLENGE_BOND,
            _memberChallengeLockId(challengeId),
            challengeBond
        );
        if (memberChallenge.defender != address(0)) {
            stakeRegistry.release(
                memberChallenge.defender,
                StakeContext.REGISTRY_RESPONSE_BOND,
                _memberResponseLockId(challengeId),
                responseBond
            );
        }
        emit MemberChallengeResolved(challengeId, memberChallenge.member, 0);
    }

    function _rejectApplication(uint256 applicationId, Application storage application) internal {
        application.status = ApplicationStatus.Rejected;
        _status[application.account] = IdentityStatus.Revoked;
        delete exitAvailableAt[application.account];
        stakeRegistry.slash(
            application.account,
            StakeContext.IDENTITY_BOND,
            _applicationLockId(applicationId),
            application.challenger,
            applicationBond
        );
        stakeRegistry.release(
            application.challenger,
            StakeContext.REGISTRY_CHALLENGE_BOND,
            _applicationChallengeLockId(applicationId),
            challengeBond
        );
        emit ApplicationRejected(applicationId, application.account);
    }

    function _memberChallengerWins(uint256 challengeId, MemberChallenge storage memberChallenge) internal {
        memberChallenge.status = MemberChallengeStatus.ChallengerWon;
        activeMemberChallengeOf[memberChallenge.member] = 0;
        _status[memberChallenge.member] = IdentityStatus.Revoked;
        delete exitAvailableAt[memberChallenge.member];
        uint256 applicationId = latestApplicationOf[memberChallenge.member];
        stakeRegistry.slash(
            memberChallenge.member,
            StakeContext.IDENTITY_BOND,
            _applicationLockId(applicationId),
            memberChallenge.challenger,
            applicationBond
        );
        stakeRegistry.release(
            memberChallenge.challenger,
            StakeContext.REGISTRY_CHALLENGE_BOND,
            _memberChallengeLockId(challengeId),
            challengeBond
        );
        emit MemberChallengeResolved(challengeId, memberChallenge.member, 2);
    }

    function _applicationLockId(uint256 applicationId) internal pure returns (bytes32) {
        return keccak256(abi.encode("IDENTITY_APPLICATION", applicationId));
    }

    function _applicationChallengeLockId(uint256 applicationId) internal pure returns (bytes32) {
        return keccak256(abi.encode("IDENTITY_APPLICATION_CHALLENGE", applicationId));
    }

    function _applicationResponseLockId(uint256 applicationId) internal pure returns (bytes32) {
        return keccak256(abi.encode("IDENTITY_APPLICATION_RESPONSE", applicationId));
    }

    function _memberChallengeLockId(uint256 challengeId) internal pure returns (bytes32) {
        return keccak256(abi.encode("IDENTITY_MEMBER_CHALLENGE", challengeId));
    }

    function _memberResponseLockId(uint256 challengeId) internal pure returns (bytes32) {
        return keccak256(abi.encode("IDENTITY_MEMBER_RESPONSE", challengeId));
    }
}
