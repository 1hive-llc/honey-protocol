// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IIdentityDelegationRegistry} from "./IIdentityDelegationRegistry.sol";
import {IIdentityRegistry} from "./IIdentityRegistry.sol";

interface IDelegationStakeLookup {
    function isJurorStaked(address account) external view returns (bool);
}

/// @notice Connects an operational wallet to a verified identity with both wallets' consent.
contract IdentityDelegationRegistry is IIdentityDelegationRegistry {
    error InvalidDelegate();
    error DelegateAlreadyAssigned(address currentRoot);
    error NotDelegate();
    error NoProposal();

    IIdentityRegistry public immutable identityRegistry;
    IDelegationStakeLookup public immutable sortition;
    mapping(address delegate => address root) public delegatedRootOf;
    mapping(address root => mapping(address delegate => bool enabled)) public isDelegateOf;
    mapping(address root => mapping(address delegate => bool proposed)) public proposedDelegate;

    event DelegateProposed(address indexed root, address indexed delegate, bool proposed);
    event DelegateSet(address indexed root, address indexed delegate, bool enabled);

    constructor(IIdentityRegistry identityRegistry_, IDelegationStakeLookup sortition_) {
        if (address(identityRegistry_).code.length == 0 || address(sortition_).code.length == 0) {
            revert InvalidDelegate();
        }
        identityRegistry = identityRegistry_;
        sortition = sortition_;
    }

    /// @notice Proposes a delegation, or revokes a proposal or accepted delegation.
    function setDelegate(address delegate, bool enabled) external {
        if (delegate == address(0) || delegate == msg.sender) revert InvalidDelegate();
        if (enabled) {
            proposedDelegate[msg.sender][delegate] = true;
            emit DelegateProposed(msg.sender, delegate, true);
        } else if (delegatedRootOf[delegate] == msg.sender) {
            _revoke(msg.sender, delegate);
        } else {
            if (!proposedDelegate[msg.sender][delegate]) revert NotDelegate();
            delete proposedDelegate[msg.sender][delegate];
            emit DelegateProposed(msg.sender, delegate, false);
        }
    }

    function acceptDelegation(address root) external {
        if (!proposedDelegate[root][msg.sender]) revert NoProposal();
        address currentRoot = delegatedRootOf[msg.sender];
        if (currentRoot != address(0)) revert DelegateAlreadyAssigned(currentRoot);
        if (
            !identityRegistry.isVerified(root) || identityRegistry.isVerified(msg.sender)
                || sortition.isJurorStaked(msg.sender)
        ) {
            revert InvalidDelegate();
        }
        delete proposedDelegate[root][msg.sender];
        delegatedRootOf[msg.sender] = root;
        isDelegateOf[root][msg.sender] = true;
        emit DelegateSet(root, msg.sender, true);
    }

    function renounceDelegation() external {
        address root = delegatedRootOf[msg.sender];
        if (root == address(0)) revert NotDelegate();
        _revoke(root, msg.sender);
    }

    function identityRootOf(address account) external view returns (address root) {
        root = delegatedRootOf[account];
        return root == address(0) || identityRegistry.isVerified(account) ? account : root;
    }

    function _revoke(address root, address delegate) private {
        delete delegatedRootOf[delegate];
        delete isDelegateOf[root][delegate];
        emit DelegateSet(root, delegate, false);
    }
}
