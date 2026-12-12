// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "../token/IERC20.sol";
import {SafeERC20} from "../token/SafeERC20.sol";
import {IOptimisticArbitrator} from "../optimistic/IOptimisticArbitrator.sol";
import {IStakeRegistry} from "../staking/IStakeRegistry.sol";
import {StakeContext} from "../staking/StakeContext.sol";

/// @notice Production-path manager for 1Hive content challenge side-pool funding.
/// @dev Uses deposited StakeRegistry HNY. The manager must be authorized as a StakeRegistry manager.
contract ContentChallengeManager is ReentrancyGuard {
    using SafeERC20 for IERC20;
    enum Status {
        None,
        ResponseFunding,
        Disputed,
        Defaulted,
        Settled
    }

    enum Side {
        None,
        Remove,
        Restore
    }

    uint256 public constant RULING_REMOVE = 1;
    uint256 public constant RULING_RESTORE = 2;

    struct Contribution {
        uint256 amount;
        uint256 feeSpent;
        bool exists;
    }

    struct Challenge {
        bytes32 contentId;
        bytes32 localCaseIdHash;
        address challenger;
        address respondent;
        uint64 responseDeadline;
        Status status;
        uint256 removeFunded;
        uint256 restoreFunded;
        uint256 localDisputeId;
        uint256 ruling;
    }

    struct Settlement {
        uint64 disputeDeadline;
        uint256 removeFee;
        uint256 restoreFee;
    }

    error ZeroAddress();
    error ZeroAmount();
    error InvalidTarget();
    error InvalidStatus();
    error ResponseWindowOpen();
    error ResponseWindowClosed();
    error RestoreNotFunded();
    error DisputeNotRuled();
    error UnknownChallenge();
    error NotIntentExecutor();
    error InvalidArbitrationCost();
    error FeeApprovalFailed();
    error FeeTransferMismatch();
    error NothingToClaim();

    IStakeRegistry public immutable stakeRegistry;
    IOptimisticArbitrator public arbitrator;
    address public owner;
    address public pendingOwner;
    address public treasury;
    uint256 public sideFundingTarget;
    uint64 public responseDuration;
    uint256 public nextChallengeId = 1;
    uint256 public intentExecutorCount;

    mapping(address executor => bool enabled) public intentExecutors;
    mapping(uint256 challengeId => Challenge challenge) public challenges;
    mapping(uint256 challengeId => mapping(Side side => address[] contributors)) private _contributors;
    mapping(uint256 challengeId => mapping(Side side => mapping(address contributor => Contribution contribution)))
        public contributions;
    mapping(uint256 challengeId => Settlement) public settlements;
    mapping(uint256 challengeId => mapping(Side side => uint256)) private _claimedTotals;
    mapping(uint256 challengeId => mapping(Side side => mapping(address contributor => bool))) public claimed;
    mapping(uint256 challengeId => IOptimisticArbitrator) public challengeArbitrator;
    mapping(address => mapping(uint256 localDisputeId => uint256 challengeId)) public challengeByLocalDispute;

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnerChanged(address indexed previousOwner, address indexed newOwner);
    event ConfigChanged(
        address indexed arbitrator, address indexed treasury, uint256 sideFundingTarget, uint64 responseDuration
    );
    event IntentExecutorSet(address indexed executor, bool enabled);
    event ContentChallengeOpened(
        uint256 indexed challengeId,
        bytes32 indexed contentId,
        bytes32 indexed localCaseIdHash,
        address challenger,
        address respondent,
        uint256 amount,
        uint64 responseDeadline,
        string evidenceURI
    );
    event RestoreFunded(
        uint256 indexed challengeId, address indexed contributor, uint256 amount, uint256 total, string evidenceURI
    );
    event ContentChallengeDisputed(
        uint256 indexed challengeId, uint256 indexed localDisputeId, uint256 arbitrationCost, string evidenceURI
    );
    event ContentChallengeDefaulted(uint256 indexed challengeId);
    event ContributionClaimed(
        uint256 indexed challengeId, Side indexed side, address indexed contributor, uint256 principal, uint256 reward
    );
    event ContentChallengeSettled(uint256 indexed challengeId, uint256 ruling);

    modifier onlyOwner() {
        if (msg.sender != owner) revert InvalidStatus();
        _;
    }

    modifier onlyIntentExecutor() {
        if (!intentExecutors[msg.sender]) revert NotIntentExecutor();
        _;
    }

    constructor(
        IStakeRegistry stakeRegistry_,
        IOptimisticArbitrator arbitrator_,
        address treasury_,
        uint256 sideFundingTarget_,
        uint64 responseDuration_,
        address owner_
    ) {
        if (address(stakeRegistry_) == address(0) || address(arbitrator_) == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (sideFundingTarget_ == 0 || responseDuration_ == 0) revert ZeroAmount();
        stakeRegistry = stakeRegistry_;
        arbitrator = arbitrator_;
        treasury = treasury_;
        sideFundingTarget = sideFundingTarget_;
        responseDuration = responseDuration_;
        owner = owner_ == address(0) ? msg.sender : owner_;
        emit OwnerChanged(address(0), owner);
        emit ConfigChanged(address(arbitrator_), treasury_, sideFundingTarget_, responseDuration_);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner.code.length == 0) revert InvalidStatus();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert InvalidStatus();
        emit OwnerChanged(owner, msg.sender);
        owner = msg.sender;
        delete pendingOwner;
    }

    function setConfig(
        IOptimisticArbitrator arbitrator_,
        address treasury_,
        uint256 sideFundingTarget_,
        uint64 responseDuration_
    ) external onlyOwner {
        if (address(arbitrator_) == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (sideFundingTarget_ == 0 || responseDuration_ == 0) revert ZeroAmount();
        arbitrator = arbitrator_;
        treasury = treasury_;
        sideFundingTarget = sideFundingTarget_;
        responseDuration = responseDuration_;
        emit ConfigChanged(address(arbitrator_), treasury_, sideFundingTarget_, responseDuration_);
    }

    function setIntentExecutor(address executor, bool enabled) external onlyOwner {
        if (executor == address(0)) revert ZeroAddress();
        if (intentExecutors[executor] == enabled) return;
        intentExecutors[executor] = enabled;
        if (enabled) ++intentExecutorCount;
        else --intentExecutorCount;
        emit IntentExecutorSet(executor, enabled);
    }

    function openChallenge(bytes32 contentId, bytes32 localCaseIdHash, address respondent, string calldata evidenceURI)
        external
        nonReentrant
        returns (uint256 challengeId)
    {
        return _openChallenge(msg.sender, contentId, localCaseIdHash, respondent, evidenceURI);
    }

    function openChallengeFor(
        address challenger,
        bytes32 contentId,
        bytes32 localCaseIdHash,
        address respondent,
        string calldata evidenceURI
    ) external onlyIntentExecutor nonReentrant returns (uint256 challengeId) {
        return _openChallenge(challenger, contentId, localCaseIdHash, respondent, evidenceURI);
    }

    function fundRestore(uint256 challengeId, uint256 amount, string calldata evidenceURI) external nonReentrant {
        _fundRestore(challengeId, msg.sender, amount, evidenceURI);
    }

    function fundRestoreFor(uint256 challengeId, address contributor, uint256 amount, string calldata evidenceURI)
        external
        onlyIntentExecutor
        nonReentrant
    {
        _fundRestore(challengeId, contributor, amount, evidenceURI);
    }

    function createDispute(uint256 challengeId, string calldata evidenceURI)
        external
        nonReentrant
        returns (uint256 localDisputeId)
    {
        Challenge storage c = _challenge(challengeId);
        Settlement storage settlement = settlements[challengeId];
        if (c.status != Status.ResponseFunding) revert InvalidStatus();
        if (block.timestamp > settlement.disputeDeadline) revert ResponseWindowClosed();
        if (c.restoreFunded < c.removeFunded) revert RestoreNotFunded();

        IOptimisticArbitrator caseArbitrator = challengeArbitrator[challengeId];
        uint256 cost = caseArbitrator.arbitrationCost();
        settlement.removeFee = cost / 2;
        settlement.restoreFee = cost - settlement.removeFee;
        if (settlement.restoreFee > c.restoreFunded) revert InvalidArbitrationCost();
        c.status = Status.Disputed;
        IERC20 token = stakeRegistry.stakeToken();
        uint256 balance = token.balanceOf(address(this));
        if (cost > 0 && !token.approve(address(caseArbitrator), cost)) revert FeeApprovalFailed();
        localDisputeId = caseArbitrator.createDispute(2, bytes(evidenceURI), address(this), cost);
        if (
            token.balanceOf(address(this)) != balance - cost
                || token.allowance(address(this), address(caseArbitrator)) != 0
        ) {
            revert FeeTransferMismatch();
        }
        c.localDisputeId = localDisputeId;
        challengeByLocalDispute[address(caseArbitrator)][localDisputeId] = challengeId;
        emit ContentChallengeDisputed(challengeId, localDisputeId, cost, evidenceURI);
    }

    function executeDefault(uint256 challengeId) external nonReentrant {
        Challenge storage c = _challenge(challengeId);
        if (c.status != Status.ResponseFunding) revert InvalidStatus();
        if (block.timestamp <= c.responseDeadline) revert ResponseWindowOpen();
        if (c.restoreFunded == c.removeFunded) {
            if (block.timestamp <= settlements[challengeId].disputeDeadline) revert ResponseWindowOpen();
            c.status = Status.Settled;
            emit ContentChallengeSettled(challengeId, 0);
        } else {
            c.status = Status.Defaulted;
            c.ruling = RULING_REMOVE;
            emit ContentChallengeDefaulted(challengeId);
        }
    }

    function executeRuling(uint256 challengeId) external nonReentrant {
        Challenge storage c = _challenge(challengeId);
        if (c.status != Status.Disputed) revert InvalidStatus();
        (bool ruled, uint256 ruling) = challengeArbitrator[challengeId].getRuling(c.localDisputeId);
        if (!ruled) revert DisputeNotRuled();
        c.ruling = ruling;
        c.status = Status.Settled;
        emit ContentChallengeSettled(challengeId, ruling);
    }

    /// @notice Pays principal and any reward directly to the contributor's wallet.
    /// @dev Anyone can process a claim. Only the recorded contributor receives funds.
    function claimContribution(uint256 challengeId, Side side, address contributor) external nonReentrant {
        Challenge storage c = _challenge(challengeId);
        if (c.status != Status.Settled && c.status != Status.Defaulted) revert InvalidStatus();
        Contribution storage contribution = contributions[challengeId][side][contributor];
        if (!contribution.exists || claimed[challengeId][side][contributor]) revert NothingToClaim();
        (uint256 total, uint256 fee, uint256 rewardPool, bool lost) = _sidePools(challengeId, c, side);
        uint256 principal = _share(challengeId, side, contribution.amount, total, total - fee);
        uint256 reward = _share(challengeId, side, contribution.amount, total, rewardPool);

        claimed[challengeId][side][contributor] = true;
        _claimedTotals[challengeId][side] += contribution.amount;
        contribution.feeSpent = contribution.amount - principal;
        if (lost) principal = 0;
        uint256 payout = principal + reward;
        if (payout > 0) stakeRegistry.stakeToken().safeTransfer(contributor, payout);
        emit ContributionClaimed(challengeId, side, contributor, principal, reward);
    }

    function contributors(uint256 challengeId, Side side) external view returns (address[] memory) {
        return _contributors[challengeId][side];
    }

    function lockId(uint256 challengeId, Side side, address contributor) public pure returns (bytes32) {
        return keccak256(abi.encode("CONTENT_CHALLENGE", challengeId, side, contributor));
    }

    function remainingContribution(uint256 challengeId, Side side, address contributor) public view returns (uint256) {
        Contribution storage contribution = contributions[challengeId][side][contributor];
        if (!contribution.exists || claimed[challengeId][side][contributor]) return 0;
        (uint256 total, uint256 fee,, bool lost) = _sidePools(challengeId, challenges[challengeId], side);
        return lost ? 0 : _share(challengeId, side, contribution.amount, total, total - fee);
    }

    function _challenge(uint256 challengeId) internal view returns (Challenge storage c) {
        c = challenges[challengeId];
        if (c.status == Status.None) revert UnknownChallenge();
    }

    function _openChallenge(
        address challenger,
        bytes32 contentId,
        bytes32 localCaseIdHash,
        address respondent,
        string calldata evidenceURI
    ) internal returns (uint256 challengeId) {
        if (contentId == bytes32(0) || challenger == address(0) || respondent == address(0) || respondent == challenger)
        {
            revert InvalidTarget();
        }
        challengeId = nextChallengeId++;
        uint64 deadline = uint64(block.timestamp) + responseDuration;
        Challenge storage c = challenges[challengeId];
        c.contentId = contentId;
        c.localCaseIdHash = localCaseIdHash;
        c.challenger = challenger;
        c.respondent = respondent;
        c.responseDeadline = deadline;
        c.status = Status.ResponseFunding;
        c.removeFunded = sideFundingTarget;
        challengeArbitrator[challengeId] = arbitrator;
        settlements[challengeId].disputeDeadline = deadline + responseDuration;

        _addContribution(challengeId, Side.Remove, challenger, sideFundingTarget);
        _escrow(challengeId, Side.Remove, challenger, sideFundingTarget);

        emit ContentChallengeOpened(
            challengeId, contentId, localCaseIdHash, challenger, respondent, sideFundingTarget, deadline, evidenceURI
        );
    }

    function _fundRestore(uint256 challengeId, address contributor, uint256 amount, string calldata evidenceURI)
        internal
    {
        if (contributor == address(0)) revert ZeroAddress();
        Challenge storage c = _challenge(challengeId);
        if (c.status != Status.ResponseFunding) revert InvalidStatus();
        if (block.timestamp > c.responseDeadline) revert ResponseWindowClosed();
        if (amount == 0) revert ZeroAmount();
        uint256 remaining = c.removeFunded - c.restoreFunded;
        if (remaining == 0) revert InvalidStatus();
        if (amount > remaining) amount = remaining;
        c.restoreFunded += amount;
        _addContribution(challengeId, Side.Restore, contributor, amount);
        _escrow(challengeId, Side.Restore, contributor, amount);
        emit RestoreFunded(challengeId, contributor, amount, c.restoreFunded, evidenceURI);
    }

    function _addContribution(uint256 challengeId, Side side, address contributor, uint256 amount) internal {
        Contribution storage contribution = contributions[challengeId][side][contributor];
        if (!contribution.exists) {
            contribution.exists = true;
            _contributors[challengeId][side].push(contributor);
        }
        contribution.amount += amount;
    }

    function _escrow(uint256 challengeId, Side side, address account, uint256 amount) private {
        bytes32 id = lockId(challengeId, side, account);
        stakeRegistry.allocate(account, StakeContext.CONTENT_CHALLENGE, id, amount);
        stakeRegistry.spendLocked(account, StakeContext.CONTENT_CHALLENGE, id, address(this), amount);
    }

    function _sidePools(uint256 challengeId, Challenge storage c, Side side)
        private
        view
        returns (uint256 total, uint256 fee, uint256 rewardPool, bool lost)
    {
        Settlement storage settlement = settlements[challengeId];
        bool remove = side == Side.Remove;
        total = remove ? c.removeFunded : c.restoreFunded;
        fee = remove ? settlement.removeFee : settlement.restoreFee;
        if (c.status != Status.Settled || (c.ruling != RULING_REMOVE && c.ruling != RULING_RESTORE)) {
            return (total, fee, 0, false);
        }

        uint256 oppositeNet = remove ? c.restoreFunded - settlement.restoreFee : c.removeFunded - settlement.removeFee;
        bool winner = c.ruling == (remove ? RULING_REMOVE : RULING_RESTORE);
        if (winner && total > fee) rewardPool = oppositeNet;
        if (!winner && oppositeNet > 0) lost = true;
    }

    /// @dev Cumulative shares distribute rounding dust exactly without exceeding any contribution's principal.
    function _share(uint256 challengeId, Side side, uint256 amount, uint256 total, uint256 pool)
        private
        view
        returns (uint256)
    {
        uint256 beforeClaim = _claimedTotals[challengeId][side];
        return Math.mulDiv(beforeClaim + amount, pool, total) - Math.mulDiv(beforeClaim, pool, total);
    }
}
