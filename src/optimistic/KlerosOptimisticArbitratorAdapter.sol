// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IOptimisticArbitrator} from "./IOptimisticArbitrator.sol";
import {SafeERC20} from "../token/SafeERC20.sol";
import {IERC20} from "../token/IERC20.sol";

interface IKlerosCoreForOptimisticAdapter {
    function arbitrationCost(bytes calldata extraData, IERC20 feeToken) external view returns (uint256);
    function createDispute(uint256 numberOfChoices, bytes calldata extraData, IERC20 feeToken, uint256 feeAmount)
        external
        returns (uint256 disputeID);
}

/// @notice Adapts Kleros v2's ERC20-fee arbitrator API to Honey's optimistic executor interface.
/// @dev Each authorized request pulls its own fee from the payer and consumes it in the same transaction.
contract KlerosOptimisticArbitratorAdapter is IOptimisticArbitrator, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error OwnerOnly();
    error RequesterOnly();
    error CoreOnly();
    error FeeLimitExceeded(uint256 required, uint256 maximum);
    error FeeTransferMismatch();
    error ZeroAddress();
    error DisputeNotFound();
    error FeeApprovalFailed();

    struct DisputeLink {
        uint256 klerosDisputeId;
        bool openRuled;
        uint256 openRuling;
        uint64 openRuledAt;
    }

    event RequesterSet(address indexed requester, bool allowed);
    event ArbitrationFeePaid(uint256 indexed disputeId, address indexed payer, address indexed token, uint256 amount);
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnerChanged(address indexed previousOwner, address indexed newOwner);
    event ExtraDataChanged(bytes automationCourtExtraData);
    event FeeTokenChanged(IERC20 indexed feeToken);
    event FinalityDelayChanged(uint64 openRulingFinalityDelay);
    event KlerosDisputeCreated(
        uint256 indexed localDisputeId, uint256 indexed klerosDisputeId, address indexed requester, bytes metadata
    );
    event KlerosRulingReceived(
        uint256 indexed localDisputeId, uint256 indexed klerosDisputeId, uint256 ruling, bool finalRuling
    );
    event EvidenceSubmitted(uint256 indexed disputeId, address indexed submitter, bytes evidence);

    address public owner;
    address public pendingOwner;
    IKlerosCoreForOptimisticAdapter public immutable klerosCore;
    IERC20 public immutable feeToken;
    bytes public automationCourtExtraData;
    uint64 public immutable openRulingFinalityDelay;
    uint256 public nextLocalDisputeId;

    mapping(address requester => bool allowed) public disputeRequesters;
    uint256 public disputeRequesterCount;

    mapping(uint256 localDisputeId => DisputeLink link) public disputes;
    mapping(uint256 localDisputeId => address requester) public disputeRequester;
    mapping(uint256 localDisputeId => uint256 fee) public arbitrationFeePaid;
    mapping(uint256 klerosDisputeId => uint256 localDisputeId) public localDisputeByKlerosDispute;

    modifier onlyOwner() {
        if (msg.sender != owner) revert OwnerOnly();
        _;
    }

    constructor(
        IKlerosCoreForOptimisticAdapter klerosCore_,
        IERC20 feeToken_,
        bytes memory automationCourtExtraData_,
        uint64 openRulingFinalityDelay_,
        address owner_
    ) {
        if (address(klerosCore_) == address(0) || address(feeToken_) == address(0) || owner_ == address(0)) {
            revert ZeroAddress();
        }
        klerosCore = klerosCore_;
        feeToken = feeToken_;
        automationCourtExtraData = automationCourtExtraData_;
        openRulingFinalityDelay = openRulingFinalityDelay_;
        owner = owner_;
        emit OwnerChanged(address(0), owner_);
        emit FeeTokenChanged(feeToken_);
        emit ExtraDataChanged(automationCourtExtraData_);
        emit FinalityDelayChanged(openRulingFinalityDelay_);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner.code.length == 0) revert OwnerOnly();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert OwnerOnly();
        emit OwnerChanged(owner, msg.sender);
        owner = msg.sender;
        delete pendingOwner;
    }

    function setDisputeRequester(address requester, bool allowed) external onlyOwner {
        if (allowed && requester.code.length == 0) revert RequesterOnly();
        if (disputeRequesters[requester] == allowed) return;
        disputeRequesters[requester] = allowed;
        if (allowed) ++disputeRequesterCount;
        else --disputeRequesterCount;
        emit RequesterSet(requester, allowed);
    }

    function arbitrationCost() public view returns (uint256) {
        return klerosCore.arbitrationCost(automationCourtExtraData, feeToken);
    }

    function createDispute(uint8 numberOfChoices, bytes calldata metadata, address payer, uint256 maxFee)
        external
        nonReentrant
        returns (uint256 localDisputeId)
    {
        if (!disputeRequesters[msg.sender]) revert RequesterOnly();
        uint256 cost = arbitrationCost();
        if (cost > maxFee) revert FeeLimitExceeded(cost, maxFee);
        IERC20 token = feeToken;
        uint256 beforeBalance = token.balanceOf(address(this));
        token.safeTransferFrom(payer, address(this), cost);
        if (token.balanceOf(address(this)) != beforeBalance + cost) revert FeeTransferMismatch();
        if (!token.approve(address(klerosCore), cost)) revert FeeApprovalFailed();

        uint256 klerosDisputeId = klerosCore.createDispute(numberOfChoices, automationCourtExtraData, token, cost);
        if (token.balanceOf(address(this)) != beforeBalance || token.allowance(address(this), address(klerosCore)) != 0)
        {
            revert FeeTransferMismatch();
        }
        localDisputeId = nextLocalDisputeId++;
        disputes[localDisputeId].klerosDisputeId = klerosDisputeId;
        disputeRequester[localDisputeId] = msg.sender;
        arbitrationFeePaid[localDisputeId] = cost;
        localDisputeByKlerosDispute[klerosDisputeId] = localDisputeId;

        emit ArbitrationFeePaid(localDisputeId, payer, address(token), cost);
        emit KlerosDisputeCreated(localDisputeId, klerosDisputeId, msg.sender, metadata);
    }

    function submitEvidence(uint256 disputeId, address submitter, bytes calldata evidence) external {
        if (disputeId >= nextLocalDisputeId) revert DisputeNotFound();
        if (msg.sender != disputeRequester[disputeId]) revert RequesterOnly();
        emit EvidenceSubmitted(disputeId, submitter, evidence);
    }

    function getRuling(uint256 localDisputeId) external view returns (bool isRuled, uint256 finalRuling) {
        if (localDisputeId >= nextLocalDisputeId) return (false, 0);
        DisputeLink storage link = disputes[localDisputeId];
        if (link.openRuled) {
            uint256 readyAt = uint256(link.openRuledAt) + openRulingFinalityDelay;
            if (block.timestamp >= readyAt) return (true, link.openRuling);
        }
        return (false, 0);
    }

    /// @notice KlerosCore callback invoked by `executeRuling`.
    function rule(uint256 klerosDisputeId, uint256 ruling) external {
        if (msg.sender != address(klerosCore)) revert CoreOnly();
        uint256 localDisputeId = localDisputeByKlerosDispute[klerosDisputeId];
        if (localDisputeId >= nextLocalDisputeId) revert DisputeNotFound();
        DisputeLink storage link = disputes[localDisputeId];
        if (link.klerosDisputeId != klerosDisputeId || link.openRuled) revert DisputeNotFound();
        link.openRuled = true;
        link.openRuling = ruling;
        link.openRuledAt = uint64(block.timestamp);
        emit KlerosRulingReceived(localDisputeId, klerosDisputeId, ruling, true);
    }
}
