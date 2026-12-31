// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {SafeERC20} from "../src/token/SafeERC20.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";

contract RegistryModuleFixture {}

contract DepositTokenFixture is ERC20 {
    StakeRegistry private registry;
    bool private shortTransfer;
    uint256 public observedBalance;
    bytes4 public callbackError;

    constructor() ERC20("Fixture token", "FIX") {}

    function setUpDeposit(StakeRegistry registry_, bool shortTransfer_) external {
        registry = registry_;
        shortTransfer = shortTransfer_;
        _mint(msg.sender, 100 ether);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        observedBalance = registry.totalBalanceOf(from);
        (bool success, bytes memory reason) = address(registry).call(abi.encodeCall(StakeRegistry.deposit, (0)));
        require(!success);
        callbackError = bytes4(reason);
        return super.transferFrom(from, to, shortTransfer ? amount - 1 : amount);
    }
}

contract StakeRegistryTest is Test {
    MockERC20 token;
    StakeRegistry registry;

    address owner = address(0xA11CE);
    address manager;
    address depositor;
    address user = address(0xCAFE);
    address recipient = address(0xDAD);

    bytes32 lockA = keccak256("lock-a");
    bytes32 lockB = keccak256("lock-b");

    function setUp() public {
        token = new MockERC20("Stake Token", "STK");
        registry = new StakeRegistry(token, owner);

        manager = address(new RegistryModuleFixture());
        depositor = address(new RegistryModuleFixture());
        vm.startPrank(owner);
        registry.setManager(StakeContext.IDENTITY_BOND, manager);
        registry.setManager(StakeContext.HUMAN_COURT_ACTIVE, manager);
        registry.setManager(StakeContext.STAKE_COURT_ACTIVE, manager);
        registry.setManager(StakeContext.OPTIMISTIC_EXECUTION_BOND, manager);
        registry.setManager(StakeContext.CONTENT_CHALLENGE, manager);
        registry.setDepositor(depositor, true);
        vm.stopPrank();

        token.mint(user, 1_000 ether);
        vm.startPrank(user);
        token.approve(address(registry), type(uint256).max);
        registry.approveManager(StakeContext.IDENTITY_BOND, manager, type(uint256).max);
        registry.approveManager(StakeContext.HUMAN_COURT_ACTIVE, manager, type(uint256).max);
        registry.approveManager(StakeContext.STAKE_COURT_ACTIVE, manager, type(uint256).max);
        registry.approveManager(StakeContext.OPTIMISTIC_EXECUTION_BOND, manager, type(uint256).max);
        registry.approveManager(StakeContext.CONTENT_CHALLENGE, manager, type(uint256).max);
        vm.stopPrank();
    }

    function testDepositAndWithdraw() public {
        vm.prank(user);
        registry.deposit(100 ether);

        assertEq(registry.totalBalanceOf(user), 100 ether);
        assertEq(registry.lockedBalanceOf(user), 0);
        assertEq(registry.withdrawableBalanceOf(user), 100 ether);
        assertEq(registry.totalDeposited(), 100 ether);
        assertEq(token.balanceOf(address(registry)), 100 ether);

        vm.prank(user);
        registry.withdraw(40 ether);

        assertEq(registry.totalBalanceOf(user), 60 ether);
        assertEq(registry.withdrawableBalanceOf(user), 60 ether);
        assertEq(registry.totalDeposited(), 60 ether);
        assertEq(token.balanceOf(user), 940 ether);
    }

    function testDepositorFundsTheirOwnCredit() public {
        token.mint(address(registry), 25 ether);
        token.mint(depositor, 25 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.NotDepositor.selector);
        registry.depositFor(user, 25 ether);

        vm.startPrank(depositor);
        token.approve(address(registry), 25 ether);
        registry.depositFor(user, 25 ether);
        vm.stopPrank();

        assertEq(registry.totalBalanceOf(user), 25 ether);
        assertEq(registry.totalDeposited(), 25 ether);
        assertEq(token.balanceOf(depositor), 0);
        assertEq(token.balanceOf(address(registry)), 50 ether);
    }

    function testDepositForDoesNotCreditUnallocatedSurplus() public {
        token.mint(address(registry), 25 ether);
        vm.prank(depositor);
        vm.expectRevert(SafeERC20.SafeERC20CallFailed.selector);
        registry.depositFor(user, 1 ether);
        assertEq(registry.totalDeposited(), 0);
    }

    function testDepositCreditsOnlyAfterConfirmedReceipt() public {
        DepositTokenFixture fixture = new DepositTokenFixture();
        StakeRegistry ledger = new StakeRegistry(IERC20(address(fixture)), owner);
        fixture.setUpDeposit(ledger, false);
        fixture.approve(address(ledger), 10 ether);
        ledger.deposit(10 ether);
        assertEq(fixture.observedBalance(), 0);
        assertEq(fixture.callbackError(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        assertEq(ledger.totalBalanceOf(address(this)), 10 ether);
    }

    function testDepositRejectsShortDelivery() public {
        DepositTokenFixture fixture = new DepositTokenFixture();
        StakeRegistry ledger = new StakeRegistry(IERC20(address(fixture)), owner);
        fixture.setUpDeposit(ledger, true);
        fixture.approve(address(ledger), 10 ether);
        vm.expectRevert(StakeRegistry.IncorrectDeposit.selector);
        ledger.deposit(10 ether);
        assertEq(ledger.totalDeposited(), 0);
        assertEq(fixture.balanceOf(address(ledger)), 0);
    }

    function testMiniMeApproveRequiresZeroReset() public {
        MockMiniMeHoney hny = new MockMiniMeHoney("Honey", "HNY");
        hny.mint(user, 100 ether);

        vm.startPrank(user);
        hny.approve(address(registry), 10 ether);
        vm.expectRevert();
        hny.approve(address(registry), 20 ether);
        hny.approve(address(registry), 0);
        hny.approve(address(registry), 20 ether);
        vm.stopPrank();

        assertEq(hny.allowance(user, address(registry)), 20 ether);
    }

    function testApproveAndCallAdapterDepositsInOneTransaction() public {
        MockMiniMeHoney hny = new MockMiniMeHoney("Honey", "HNY");
        StakeRegistry miniMeRegistry = new StakeRegistry(hny, owner);
        HoneyApproveAndCallAdapter adapter =
            new HoneyApproveAndCallAdapter(hny, miniMeRegistry, ContentChallengeManager(address(0)));

        vm.prank(owner);
        miniMeRegistry.setDepositor(address(adapter), true);

        hny.mint(user, 100 ether);
        vm.prank(user);
        hny.approveAndCall(
            address(adapter), 30 ether, abi.encode(HoneyApproveAndCallAdapter.Intent.DepositOnly, bytes(""))
        );

        assertEq(hny.balanceOf(user), 70 ether);
        assertEq(hny.balanceOf(address(miniMeRegistry)), 30 ether);
        assertEq(miniMeRegistry.totalBalanceOf(user), 30 ether);
        assertEq(miniMeRegistry.withdrawableBalanceOf(user), 30 ether);
        assertEq(miniMeRegistry.totalDeposited(), 30 ether);
        assertEq(hny.allowance(user, address(adapter)), 0);
    }

    function testManagerCanAllocateReleaseAndSlashContexts() public {
        _deposit(user, 300 ether);

        vm.startPrank(manager);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 100 ether);
        registry.allocate(user, StakeContext.HUMAN_COURT_ACTIVE, lockB, 60 ether);
        vm.stopPrank();

        assertEq(registry.totalBalanceOf(user), 300 ether);
        assertEq(registry.lockedBalanceOf(user), 160 ether);
        assertEq(registry.withdrawableBalanceOf(user), 140 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND), 100 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.HUMAN_COURT_ACTIVE), 60 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 100 ether);

        vm.prank(manager);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 40 ether);

        assertEq(registry.lockedBalanceOf(user), 120 ether);
        assertEq(registry.withdrawableBalanceOf(user), 180 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 60 ether);

        vm.prank(manager);
        registry.slash(user, StakeContext.HUMAN_COURT_ACTIVE, lockB, recipient, 25 ether);

        assertEq(registry.totalBalanceOf(user), 275 ether);
        assertEq(registry.lockedBalanceOf(user), 95 ether);
        assertEq(registry.withdrawableBalanceOf(user), 180 ether);
        assertEq(token.balanceOf(recipient), 25 ether);
    }

    function testManagerCanSpendLockedStakeForProtocolFees() public {
        _deposit(user, 100 ether);

        vm.startPrank(manager);
        registry.allocate(user, StakeContext.CONTENT_CHALLENGE, lockA, 80 ether);
        registry.spendLocked(user, StakeContext.CONTENT_CHALLENGE, lockA, recipient, 15 ether);
        vm.stopPrank();

        assertEq(registry.totalBalanceOf(user), 85 ether);
        assertEq(registry.lockedBalanceOf(user), 65 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.CONTENT_CHALLENGE, lockA), 65 ether);
        assertEq(registry.withdrawableBalanceOf(user), 20 ether);
        assertEq(token.balanceOf(recipient), 15 ether);
    }

    function testCannotWithdrawLockedStake() public {
        _deposit(user, 100 ether);
        vm.prank(manager);
        registry.allocate(user, StakeContext.STAKE_COURT_ACTIVE, lockA, 80 ether);

        vm.prank(user);
        vm.expectRevert(StakeRegistry.InsufficientWithdrawable.selector);
        registry.withdraw(21 ether);

        vm.prank(user);
        registry.withdraw(20 ether);
        assertEq(registry.totalBalanceOf(user), 80 ether);
        assertEq(registry.lockedBalanceOf(user), 80 ether);
        assertEq(registry.withdrawableBalanceOf(user), 0);
    }

    function testUnauthorizedLockMutationsRevert() public {
        _deposit(user, 100 ether);

        vm.prank(user);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(user);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(user);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.slash(user, StakeContext.IDENTITY_BOND, lockA, recipient, 10 ether);

        vm.prank(user);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.spendLocked(user, StakeContext.IDENTITY_BOND, lockA, recipient, 10 ether);
    }

    function testOwnershipRequiresPendingOwnerAcceptance() public {
        address dao = address(new RegistryModuleFixture());
        vm.prank(user);
        vm.expectRevert(StakeRegistry.NotOwner.selector);
        registry.transferOwnership(dao);

        vm.prank(owner);
        registry.transferOwnership(dao);
        assertEq(registry.owner(), owner);
        assertEq(registry.pendingOwner(), dao);
        vm.prank(dao);
        registry.acceptOwnership();
        assertEq(registry.owner(), dao);
        assertEq(registry.pendingOwner(), address(0));
    }

    function testContextManagerMustBeAContract() public {
        vm.prank(owner);
        vm.expectRevert(StakeRegistry.InvalidManager.selector);
        registry.setManager(StakeContext.REGISTRY_RESPONSE_BOND, user);
        assertEq(registry.contextManager(StakeContext.REGISTRY_RESPONSE_BOND), address(0));
    }

    function testInitialManagerInstallsImmediatelyAfterDepositsAndReplacementKeepsDelay() public {
        StakeRegistry fresh = new StakeRegistry(token, owner);
        token.mint(user, 50 ether);
        vm.startPrank(user);
        token.approve(address(fresh), 50 ether);
        fresh.deposit(20 ether);
        fresh.withdraw(20 ether);
        vm.stopPrank();
        assertTrue(fresh.depositsStarted());
        assertEq(fresh.totalDeposited(), 0);

        // First manager for a context installs immediately even after prior deposits and withdrawal.
        vm.prank(owner);
        fresh.setManager(StakeContext.CONTENT_CHALLENGE, manager);
        assertEq(fresh.contextManager(StakeContext.CONTENT_CHALLENGE), manager);
        assertEq(fresh.pendingManagerCount(), 0);
        assertEq(fresh.managerContextCount(), 1);

        // First manager for another context also installs immediately with active deposits on the ledger.
        vm.prank(user);
        fresh.deposit(10 ether);
        vm.prank(owner);
        fresh.setManager(StakeContext.IDENTITY_BOND, manager);
        assertEq(fresh.contextManager(StakeContext.IDENTITY_BOND), manager);
        assertEq(fresh.pendingManagerCount(), 0);
        assertEq(fresh.managerContextCount(), 2);

        // Any later replacement keeps the 2-day delay.
        address replacement = address(new RegistryModuleFixture());
        vm.prank(owner);
        fresh.setManager(StakeContext.CONTENT_CHALLENGE, replacement);
        assertEq(fresh.contextManager(StakeContext.CONTENT_CHALLENGE), manager);
        assertEq(fresh.pendingManagerCount(), 1);
        vm.expectRevert(StakeRegistry.ManagerChangeNotReady.selector);
        fresh.activateManager(StakeContext.CONTENT_CHALLENGE);
        vm.warp(block.timestamp + fresh.MANAGER_CHANGE_DELAY());
        fresh.activateManager(StakeContext.CONTENT_CHALLENGE);
        assertEq(fresh.contextManager(StakeContext.CONTENT_CHALLENGE), replacement);
        assertEq(fresh.pendingManagerCount(), 0);

        // Removing and re-installing a previously initialized context also keeps the delay.
        vm.prank(owner);
        fresh.setManager(StakeContext.CONTENT_CHALLENGE, address(0));
        assertEq(fresh.pendingManagerCount(), 1);
        vm.warp(block.timestamp + fresh.MANAGER_CHANGE_DELAY());
        fresh.activateManager(StakeContext.CONTENT_CHALLENGE);
        assertEq(fresh.contextManager(StakeContext.CONTENT_CHALLENGE), address(0));

        vm.prank(owner);
        fresh.setManager(StakeContext.CONTENT_CHALLENGE, manager);
        assertEq(fresh.contextManager(StakeContext.CONTENT_CHALLENGE), address(0));
        assertEq(fresh.pendingManagerCount(), 1);
    }

    function testManagerChangeKeepsOldLocksWithTheirCreator() public {
        _deposit(user, 30 ether);
        vm.prank(manager);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        address replacement = address(new RegistryModuleFixture());
        vm.prank(owner);
        registry.setManager(StakeContext.IDENTITY_BOND, replacement);
        assertEq(registry.contextManager(StakeContext.IDENTITY_BOND), manager);
        vm.warp(block.timestamp + registry.MANAGER_CHANGE_DELAY());
        registry.activateManager(StakeContext.IDENTITY_BOND);

        vm.prank(replacement);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 1 ether);
        vm.warp(block.timestamp + 2 * registry.MANAGER_CHANGE_DELAY());
        assertEq(registry.withdrawableBalanceOf(user), 20 ether);
        vm.prank(manager);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);
        assertEq(registry.withdrawableBalanceOf(user), 30 ether);
    }

    function testManagerAllocationRequiresAccountConsentForItsContext() public {
        _deposit(user, 10 ether);
        vm.prank(user);
        registry.approveManager(StakeContext.IDENTITY_BOND, manager, 5 ether);
        vm.startPrank(manager);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 5 ether);
        vm.expectRevert(StakeRegistry.LockNotApproved.selector);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockB, 1 ether);
        vm.stopPrank();
        assertEq(registry.withdrawableBalanceOf(user), 5 ether);
    }

    function testStakeCannotBeTransferredToItsOwnLedger() public {
        _deposit(user, 20 ether);
        vm.startPrank(manager);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);
        vm.expectRevert(StakeRegistry.InvalidRecipient.selector);
        registry.spendLocked(user, StakeContext.IDENTITY_BOND, lockA, address(registry), 10 ether);
        vm.stopPrank();
        assertEq(registry.totalDeposited(), 20 ether);
        assertEq(registry.lockedBalanceOf(user), 10 ether);
    }

    function testInsufficientAndZeroAmountReverts() public {
        vm.prank(user);
        vm.expectRevert(StakeRegistry.ZeroAmount.selector);
        registry.deposit(0);

        _deposit(user, 10 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.InsufficientWithdrawable.selector);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 11 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.ZeroAmount.selector);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 0);

        vm.prank(manager);
        registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.InsufficientLocked.selector);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 11 ether);
    }

    function testMultiLockSameContext() public {
        _deposit(user, 100 ether);

        vm.startPrank(manager);
        registry.allocate(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockA, 25 ether);
        registry.allocate(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockB, 35 ether);
        vm.stopPrank();

        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND), 60 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockA), 25 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockB), 35 ether);

        vm.prank(manager);
        registry.release(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockA, 25 ether);

        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND), 35 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockA), 0);
        assertEq(registry.lockedBalanceOf(user, StakeContext.OPTIMISTIC_EXECUTION_BOND, lockB), 35 ether);
    }

    function testFuzzDepositAllocateReleaseSlashInvariant(
        uint96 depositAmount,
        uint96 identityAmount,
        uint96 courtAmount,
        uint96 releaseAmount,
        uint96 slashAmount
    ) public {
        vm.assume(depositAmount > 0);
        uint256 depositValue = uint256(depositAmount);
        token.mint(user, depositValue);
        vm.prank(user);
        registry.deposit(depositValue);

        uint256 identityValue = bound(uint256(identityAmount), 0, depositValue);
        uint256 remaining = depositValue - identityValue;
        uint256 courtValue = bound(uint256(courtAmount), 0, remaining);

        vm.startPrank(manager);
        if (identityValue > 0) registry.allocate(user, StakeContext.IDENTITY_BOND, lockA, identityValue);
        if (courtValue > 0) registry.allocate(user, StakeContext.HUMAN_COURT_ACTIVE, lockB, courtValue);

        if (identityValue > 0) {
            uint256 releaseValue = bound(uint256(releaseAmount), 0, identityValue);
            if (releaseValue > 0) registry.release(user, StakeContext.IDENTITY_BOND, lockA, releaseValue);
            identityValue -= releaseValue;
        }

        if (courtValue > 0) {
            uint256 slashValue = bound(uint256(slashAmount), 0, courtValue);
            if (slashValue > 0) registry.slash(user, StakeContext.HUMAN_COURT_ACTIVE, lockB, recipient, slashValue);
            courtValue -= slashValue;
        }
        vm.stopPrank();

        assertEq(registry.totalBalanceOf(user), registry.withdrawableBalanceOf(user) + registry.lockedBalanceOf(user));
        assertEq(registry.lockedBalanceOf(user), identityValue + courtValue);
    }

    function testDepositAndAllocateLocksWithoutAllowanceOrTouchingWithdrawable() public {
        _deposit(user, 50 ether);
        vm.prank(user);
        registry.approveManager(StakeContext.IDENTITY_BOND, manager, 5 ether);

        token.mint(manager, 30 ether);
        vm.startPrank(manager);
        token.approve(address(registry), 30 ether);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 30 ether);
        vm.stopPrank();

        assertEq(registry.totalBalanceOf(user), 80 ether);
        assertEq(registry.withdrawableBalanceOf(user), 50 ether);
        assertEq(registry.lockedBalanceOf(user), 30 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 30 ether);
        assertEq(registry.managerAllowance(user, StakeContext.IDENTITY_BOND, manager), 5 ether);
        assertEq(registry.totalDeposited(), 80 ether);
        assertEq(token.balanceOf(manager), 0);
        assertEq(token.allowance(manager, address(registry)), 0);

        vm.prank(manager);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);
        assertEq(registry.withdrawableBalanceOf(user), 60 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 20 ether);

        vm.prank(manager);
        registry.slash(user, StakeContext.IDENTITY_BOND, lockA, recipient, 8 ether);
        assertEq(token.balanceOf(recipient), 8 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 12 ether);

        vm.prank(manager);
        registry.spendLocked(user, StakeContext.IDENTITY_BOND, lockA, recipient, 12 ether);
        assertEq(token.balanceOf(recipient), 20 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 0);
        assertEq(registry.lockManager(user, StakeContext.IDENTITY_BOND, lockA), address(0));
        assertEq(registry.totalDeposited(), 60 ether);
    }

    function testDepositAndAllocateChecksAuthZeroAndExistingLockManager() public {
        address otherManager = address(new RegistryModuleFixture());
        token.mint(manager, 20 ether);
        token.mint(otherManager, 20 ether);
        vm.prank(manager);
        token.approve(address(registry), 20 ether);
        vm.prank(otherManager);
        token.approve(address(registry), 20 ether);

        vm.prank(otherManager);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.ZeroAddress.selector);
        registry.depositAndAllocate(address(0), StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(manager);
        vm.expectRevert(StakeRegistry.ZeroAmount.selector);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 0);

        vm.prank(manager);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);

        vm.prank(owner);
        registry.setManager(StakeContext.IDENTITY_BOND, otherManager);
        vm.warp(block.timestamp + registry.MANAGER_CHANGE_DELAY());
        registry.activateManager(StakeContext.IDENTITY_BOND);

        vm.prank(otherManager);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 5 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 10 ether);
        assertEq(token.balanceOf(otherManager), 20 ether);
    }

    function testDepositAndAllocateRejectsShortDelivery() public {
        DepositTokenFixture fixture = new DepositTokenFixture();
        StakeRegistry ledger = new StakeRegistry(IERC20(address(fixture)), owner);
        fixture.setUpDeposit(ledger, true);
        vm.prank(owner);
        ledger.setManager(StakeContext.IDENTITY_BOND, address(this));
        fixture.approve(address(ledger), 10 ether);

        vm.expectRevert(StakeRegistry.IncorrectDeposit.selector);
        ledger.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);
        assertEq(ledger.totalDeposited(), 0);
        assertEq(ledger.lockedBalanceOf(user), 0);
        assertEq(fixture.balanceOf(address(ledger)), 0);
    }

    function testFuzzDepositAndAllocatePreservesWithdrawableAndAllowance(
        uint96 existingDeposit,
        uint96 existingAllowance,
        uint96 directAmount
    ) public {
        vm.assume(directAmount > 0);
        if (existingDeposit > 0) {
            token.mint(user, existingDeposit);
            _deposit(user, existingDeposit);
        }
        vm.prank(user);
        registry.approveManager(StakeContext.IDENTITY_BOND, manager, existingAllowance);

        token.mint(manager, directAmount);
        vm.startPrank(manager);
        token.approve(address(registry), directAmount);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, directAmount);
        vm.stopPrank();

        assertEq(registry.withdrawableBalanceOf(user), existingDeposit);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), directAmount);
        assertEq(registry.totalBalanceOf(user), uint256(existingDeposit) + uint256(directAmount));
        assertEq(registry.totalDeposited(), uint256(existingDeposit) + uint256(directAmount));
        assertEq(registry.managerAllowance(user, StakeContext.IDENTITY_BOND, manager), existingAllowance);
    }

    function testDepositAndAllocateRepeatedAndAcrossManagerRotation() public {
        address replacement = address(new RegistryModuleFixture());
        token.mint(manager, 60 ether);
        token.mint(replacement, 25 ether);

        vm.startPrank(manager);
        token.approve(address(registry), 60 ether);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 15 ether);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 10 ether);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockB, 15 ether);
        vm.stopPrank();

        // Schedule rotation: original manager stays active until activateManager after delay.
        vm.prank(owner);
        registry.setManager(StakeContext.IDENTITY_BOND, replacement);
        assertEq(registry.contextManager(StakeContext.IDENTITY_BOND), manager);

        vm.prank(manager);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 20 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 45 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockB), 15 ether);
        assertEq(registry.totalDeposited(), 60 ether);

        // Activate replacement: replacement cannot mutate old locks, only create new ones.
        vm.warp(block.timestamp + registry.MANAGER_CHANGE_DELAY());
        registry.activateManager(StakeContext.IDENTITY_BOND);
        assertEq(registry.contextManager(StakeContext.IDENTITY_BOND), replacement);

        vm.startPrank(replacement);
        token.approve(address(registry), 25 ether);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 1 ether);
        vm.expectRevert(StakeRegistry.NotManager.selector);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, lockA, 1 ether);
        registry.depositAndAllocate(user, StakeContext.IDENTITY_BOND, keccak256("lock-c"), 25 ether);
        vm.stopPrank();

        // Original lock creator retains settlement authority over locks it created.
        vm.startPrank(manager);
        registry.release(user, StakeContext.IDENTITY_BOND, lockA, 20 ether);
        registry.slash(user, StakeContext.IDENTITY_BOND, lockA, recipient, 10 ether);
        registry.spendLocked(user, StakeContext.IDENTITY_BOND, lockA, recipient, 15 ether);
        vm.stopPrank();

        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockA), 0);
        assertEq(registry.lockManager(user, StakeContext.IDENTITY_BOND, lockA), address(0));
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, lockB), 15 ether);
        assertEq(registry.lockedBalanceOf(user, StakeContext.IDENTITY_BOND, keccak256("lock-c")), 25 ether);
        assertEq(registry.withdrawableBalanceOf(user), 20 ether);
        assertEq(token.balanceOf(recipient), 25 ether);
        assertEq(registry.totalDeposited(), 60 ether);
    }

    function _deposit(address account, uint256 amount) internal {
        vm.prank(account);
        registry.deposit(amount);
    }
}
