// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IStakeRegistry} from "./IStakeRegistry.sol";
import {IERC20} from "../token/IERC20.sol";
import {SafeERC20} from "../token/SafeERC20.sol";

/// @notice Generic ERC20 stake and bond ledger for protocol contexts.
/// @dev This contract intentionally does not hardcode HNY. It tracks one configured
///      ERC20 token and lets authorized modules lock/release/slash deposited stake
///      by context and lock id.
contract StakeRegistry is IStakeRegistry, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error ZeroAddress();
    error ZeroAmount();
    error NotOwner();
    error NotManager();
    error InsufficientWithdrawable();
    error InsufficientLocked();
    error InvalidManager();
    error NotDepositor();
    error IncorrectDeposit();
    error InvalidRecipient();
    error LockNotApproved();
    error ManagerChangeNotReady();

    uint64 public constant MANAGER_CHANGE_DELAY = 2 days;

    struct ManagerChange {
        address manager;
        uint64 availableAt;
    }

    IERC20 public immutable override stakeToken;
    address public owner;

    address public pendingOwner;
    uint256 public totalDeposited;
    bool public depositsStarted;
    uint256 public managerContextCount;
    uint256 public pendingManagerCount;
    uint256 public depositorCount;

    mapping(bytes32 context => address manager) public contextManager;
    mapping(bytes32 context => bool) private _managerInitialized;
    mapping(bytes32 context => ManagerChange) public pendingManager;
    mapping(address => bool) public depositors;
    mapping(address account => mapping(bytes32 context => mapping(address manager => uint256))) public managerAllowance;

    mapping(address => uint256) private _totalBalance;
    mapping(address => uint256) private _totalLocked;
    mapping(address => mapping(bytes32 => uint256)) private _lockedByContext;
    mapping(address => mapping(bytes32 => mapping(bytes32 => uint256))) private _locks;

    mapping(address => mapping(bytes32 => mapping(bytes32 => address))) public lockManager;

    event OwnershipTransferStarted(address indexed previousOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event ManagerSet(bytes32 indexed context, address indexed manager);
    event ManagerChangeScheduled(bytes32 indexed context, address indexed manager, uint64 availableAt);
    event DepositorSet(address indexed depositor, bool enabled);
    event ManagerApproved(address indexed account, bytes32 indexed context, address indexed manager, uint256 amount);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(IERC20 stakeToken_, address owner_) {
        if (address(stakeToken_) == address(0) || owner_ == address(0)) revert ZeroAddress();
        stakeToken = stakeToken_;
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner.code.length == 0) revert NotOwner();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        delete pendingOwner;
    }

    function setManager(bytes32 context, address manager) external onlyOwner nonReentrant {
        if (manager != address(0) && manager.code.length == 0) revert InvalidManager();
        if (!_managerInitialized[context] && contextManager[context] == address(0)) {
            if (manager != address(0)) {
                _managerInitialized[context] = true;
                _setManager(context, manager);
            }
        } else {
            uint64 availableAt = uint64(block.timestamp) + MANAGER_CHANGE_DELAY;
            if (pendingManager[context].availableAt == 0) ++pendingManagerCount;
            pendingManager[context] = ManagerChange(manager, availableAt);
            emit ManagerChangeScheduled(context, manager, availableAt);
        }
    }

    function activateManager(bytes32 context) external nonReentrant {
        ManagerChange memory change = pendingManager[context];
        if (change.availableAt == 0 || block.timestamp < change.availableAt) revert ManagerChangeNotReady();
        delete pendingManager[context];
        --pendingManagerCount;
        if (change.manager != address(0) && change.manager.code.length == 0) revert InvalidManager();
        _setManager(context, change.manager);
    }

    function setDepositor(address depositor, bool enabled) external onlyOwner nonReentrant {
        if (enabled && depositor.code.length == 0) revert InvalidManager();
        if (depositors[depositor] == enabled) return;
        depositors[depositor] = enabled;
        if (enabled) ++depositorCount;
        else --depositorCount;
        emit DepositorSet(depositor, enabled);
    }

    function approveManager(bytes32 context, address manager, uint256 amount) external override nonReentrant {
        if (amount != 0 && (manager != contextManager[context] || manager == address(0))) revert NotManager();
        managerAllowance[msg.sender][context][manager] = amount;
        emit ManagerApproved(msg.sender, context, manager, amount);
    }

    function _setManager(bytes32 context, address manager) private {
        address previous = contextManager[context];
        if (previous == manager) return;
        if (previous == address(0)) ++managerContextCount;
        else if (manager == address(0)) --managerContextCount;
        contextManager[context] = manager;
        emit ManagerSet(context, manager);
    }

    function totalBalanceOf(address account) external view override returns (uint256) {
        return _totalBalance[account];
    }

    function lockedBalanceOf(address account) external view override returns (uint256) {
        return _totalLocked[account];
    }

    function withdrawableBalanceOf(address account) public view override returns (uint256) {
        return _totalBalance[account] - _totalLocked[account];
    }

    function lockedBalanceOf(address account, bytes32 context) external view override returns (uint256) {
        return _lockedByContext[account][context];
    }

    function lockedBalanceOf(address account, bytes32 context, bytes32 lockId)
        external
        view
        override
        returns (uint256)
    {
        return _locks[account][context][lockId];
    }

    function deposit(uint256 amount) external override nonReentrant {
        _deposit(msg.sender, msg.sender, amount);
    }

    function depositFor(address account, uint256 amount) external override nonReentrant {
        if (!depositors[msg.sender]) revert NotDepositor();
        _deposit(msg.sender, account, amount);
    }

    function _deposit(address payer, address account, uint256 amount) private {
        if (account == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 beforeBalance = stakeToken.balanceOf(address(this));
        stakeToken.safeTransferFrom(payer, address(this), amount);
        if (stakeToken.balanceOf(address(this)) != beforeBalance + amount) revert IncorrectDeposit();
        _totalBalance[account] += amount;
        totalDeposited += amount;
        depositsStarted = true;
        emit Deposited(account, amount);
    }

    function withdraw(uint256 amount) external override nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (withdrawableBalanceOf(msg.sender) < amount) revert InsufficientWithdrawable();
        _totalBalance[msg.sender] -= amount;
        totalDeposited -= amount;
        stakeToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function allocate(address account, bytes32 context, bytes32 lockId, uint256 amount) external override nonReentrant {
        if (contextManager[context] != msg.sender) revert NotManager();
        if (account == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (withdrawableBalanceOf(account) < amount) revert InsufficientWithdrawable();

        address existingManager = lockManager[account][context][lockId];
        if (existingManager != address(0) && existingManager != msg.sender) revert NotManager();
        uint256 allowed = managerAllowance[account][context][msg.sender];
        if (allowed < amount) revert LockNotApproved();
        if (allowed != type(uint256).max) managerAllowance[account][context][msg.sender] = allowed - amount;
        lockManager[account][context][lockId] = msg.sender;

        _totalLocked[account] += amount;
        _lockedByContext[account][context] += amount;
        _locks[account][context][lockId] += amount;

        emit Allocated(account, context, lockId, amount);
    }

    function depositAndAllocate(address account, bytes32 context, bytes32 lockId, uint256 amount)
        external
        override
        nonReentrant
    {
        if (contextManager[context] != msg.sender) revert NotManager();
        if (account == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        address existingManager = lockManager[account][context][lockId];
        if (existingManager != address(0) && existingManager != msg.sender) revert NotManager();

        _deposit(msg.sender, account, amount);
        lockManager[account][context][lockId] = msg.sender;

        _totalLocked[account] += amount;
        _lockedByContext[account][context] += amount;
        _locks[account][context][lockId] += amount;

        emit Allocated(account, context, lockId, amount);
    }

    function release(address account, bytes32 context, bytes32 lockId, uint256 amount) external override nonReentrant {
        if (lockManager[account][context][lockId] != msg.sender) revert NotManager();
        _decreaseLock(account, context, lockId, amount);
        emit Released(account, context, lockId, amount);
    }

    function slash(address account, bytes32 context, bytes32 lockId, address recipient, uint256 amount)
        external
        override
        nonReentrant
    {
        _transferLocked(account, context, lockId, recipient, amount);
        emit Slashed(account, context, lockId, recipient, amount);
    }

    function spendLocked(address account, bytes32 context, bytes32 lockId, address recipient, uint256 amount)
        external
        override
        nonReentrant
    {
        _transferLocked(account, context, lockId, recipient, amount);
        emit Spent(account, context, lockId, recipient, amount);
    }

    function _transferLocked(address account, bytes32 context, bytes32 lockId, address recipient, uint256 amount)
        internal
    {
        if (lockManager[account][context][lockId] != msg.sender) revert NotManager();
        if (recipient == address(0) || recipient == address(this)) revert InvalidRecipient();
        _decreaseLock(account, context, lockId, amount);
        _totalBalance[account] -= amount;
        totalDeposited -= amount;
        stakeToken.safeTransfer(recipient, amount);
    }

    function _decreaseLock(address account, bytes32 context, bytes32 lockId, uint256 amount) internal {
        if (account == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (_locks[account][context][lockId] < amount) revert InsufficientLocked();

        _locks[account][context][lockId] -= amount;
        if (_locks[account][context][lockId] == 0) delete lockManager[account][context][lockId];
        _lockedByContext[account][context] -= amount;
        _totalLocked[account] -= amount;
    }
}
