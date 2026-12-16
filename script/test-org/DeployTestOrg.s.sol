// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

interface ITestOrgFactory {
    function newDAO(address root) external returns (address);
}

interface ITestOrgKernel {
    function acl() external view returns (address);
    function newAppInstance(bytes32 appId, address base, bytes calldata data, bool makeDefault)
        external
        returns (address);
    function setRecoveryVaultAppId(bytes32 appId) external;
    function hasPermission(address who, address where, bytes32 role, bytes calldata params) external view returns (bool);
}

interface ITestOrgACL {
    function createPermission(address who, address where, bytes32 role, address manager) external;
    function grantPermission(address who, address where, bytes32 role) external;
    function revokePermission(address who, address where, bytes32 role) external;
    function setPermissionManager(address manager, address where, bytes32 role) external;
    function getPermissionManager(address where, bytes32 role) external view returns (address);
}

interface ITestOrgTokenFactory {
    function createCloneToken(
        address parent,
        uint256 snapshot,
        string calldata name,
        uint8 decimals,
        string calldata symbol,
        bool transferable
    ) external returns (address);
}

interface ITestOrgToken {
    function changeController(address controller) external;
    function balanceOf(address account) external view returns (uint256);
}

interface ITestOrgTokenManager {
    function initialize(address token, bool transferable, uint256 maxAccountTokens) external;
    function mint(address to, uint256 amount) external;
    function registerHook(address hook) external returns (uint256);
}

interface ITestOrgDecision {
    function initialize(
        address token,
        uint64 voteTime,
        uint64 support,
        uint64 quorum,
        uint64 delegation,
        uint64 quietEnding,
        uint64 quietExtension,
        uint64 executionDelay
    ) external;
}

interface ITestOrgConviction {
    function initialize(
        address stakeToken,
        address requestToken,
        address stableToken,
        address oracle,
        address vault,
        uint256 decay,
        uint256 maxRatio,
        uint256 weight,
        uint256 threshold
    ) external;
}

interface ITestOrgAgreement {
    function initialize(
        address arbitrator,
        bool cashier,
        string calldata title,
        bytes calldata content,
        address factory
    ) external;
    function activate(
        address app,
        address token,
        uint64 duration,
        uint256 actionCollateral,
        uint256 challengeCollateral
    ) external;
}

interface ITestOrgStakingFactory {
    function getInstance(address token) external view returns (address);
}

/// @dev Supplies the initial Agreement setting until the Disputes switch.
contract TestOrgIncumbent {
    error DisputesUnavailable();

    address public immutable token;

    constructor(address token_) {
        token = token_;
    }

    function getDisputeFees() external view returns (address, address, uint256) {
        return (address(this), token, 0);
    }

    function createDispute(uint256, bytes calldata) external pure returns (uint256) {
        revert DisputesUnavailable();
    }
}

/// @dev Deploys and wires the org in one transaction. The bootstrap retains no permissions.
contract TestOrgBootstrap {
    struct App {
        bytes32 appId;
        address base;
    }

    struct Config {
        App agreement;
        uint256 chainId;
        App convictionVoting;
        address daoFactory;
        App decisionVoting;
        address honey;
        uint256 snapshotBlock;
        address stakingFactory;
        address tokenFactory;
        App tokenManager;
        App vault;
    }

    struct Addresses {
        address acl;
        address agreement;
        address convictionVoting;
        address decisionVoting;
        address incumbent;
        address kernel;
        address staking;
        address token;
        address tokenManager;
        address vault;
    }

    /// @dev Test HNY for the two rehearsal accounts' collateral, bonds and Keeper stake.
    uint256 private constant REHEARSAL_SUPPLY = 5 ether;
    /// @dev Common pool funding, matching the earlier pilot (D6).
    uint256 private constant COMMON_POOL = 10_000 ether;
    uint256 private constant COLLATERAL = 1 ether;
    uint64 private constant COLLATERAL_WINDOW = 10 minutes;
    string private constant COVENANT_TITLE = "Test Disputes covenant";
    bytes private constant COVENANT_CONTENT =
        "This test org rehearses governance and dispute resolution using test tokens.";
    bytes32 private constant APP_MANAGER = keccak256("APP_MANAGER_ROLE");
    bytes32 private constant CREATE_PERMISSIONS = keccak256("CREATE_PERMISSIONS_ROLE");
    bytes32 private constant CHANGE_AGREEMENT = keccak256("CHANGE_AGREEMENT_ROLE");
    bytes32 private constant MANAGE_DISPUTABLE = keccak256("MANAGE_DISPUTABLE_ROLE");
    bytes32 private constant SET_AGREEMENT = keccak256("SET_AGREEMENT_ROLE");
    bytes32 private constant CHALLENGE = keccak256("CHALLENGE_ROLE");
    bytes32 private constant MINT = keccak256("MINT_ROLE");
    bytes32 private constant SET_HOOK = keccak256("SET_HOOK_ROLE");
    bytes32 private constant CREATE_PROPOSALS = keccak256("CREATE_PROPOSALS_ROLE");
    bytes32 private constant CREATE_VOTES = keccak256("CREATE_VOTES_ROLE");
    bytes32 private constant RUN_SCRIPT = keccak256("RUN_SCRIPT_ROLE");
    bytes32 private constant EXECUTE = keccak256("EXECUTE_ROLE");
    address private constant ANY_ENTITY = address(type(uint160).max);

    Addresses private org;

    error InvalidTestOrg();

    /// @param operator Configures Disputes through the Agent until it hands its temporary roles to Decision Voting.
    /// @param voter Opens Decisions (the admin grant from the earlier pilot) and is the first rehearsal Keeper.
    /// @param keeper The second rehearsal Keeper.
    constructor(Config memory c, address operator, address voter, address keeper) {
        if (
            block.chainid != c.chainId || operator == address(0) || operator == ANY_ENTITY || voter == address(0)
                || voter == ANY_ENTITY || keeper == address(0) || keeper == ANY_ENTITY || voter == keeper
                || c.honey.code.length == 0 || c.snapshotBlock == 0 || c.snapshotBlock >= block.number
        ) revert InvalidTestOrg();
        ITestOrgKernel kernel = ITestOrgKernel(ITestOrgFactory(c.daoFactory).newDAO(address(this)));
        ITestOrgACL acl = ITestOrgACL(kernel.acl());
        org.kernel = address(kernel);
        org.acl = address(acl);
        acl.createPermission(address(this), address(kernel), APP_MANAGER, address(this));

        // D1: a MiniMe clone of HNY at a snapshot block, so holders use their own balances.
        org.token = ITestOrgTokenFactory(c.tokenFactory)
            .createCloneToken(c.honey, c.snapshotBlock, "Disputes Rehearsal Honey", 18, "TESTHNY", true);
        org.tokenManager = _install(kernel, c.tokenManager);
        ITestOrgToken(org.token).changeController(org.tokenManager);
        ITestOrgTokenManager(org.tokenManager).initialize(org.token, true, 0);
        org.decisionVoting = _install(kernel, c.decisionVoting);
        ITestOrgDecision(org.decisionVoting)
            .initialize(org.token, 10 minutes, 0.5 ether, 0.1 ether, 0, 1 minutes, 1 minutes, 1 minutes);
        org.vault = kernel.newAppInstance(c.vault.appId, c.vault.base, abi.encodeWithSignature("initialize()"), true);
        kernel.setRecoveryVaultAppId(c.vault.appId);
        org.convictionVoting = _install(kernel, c.convictionVoting);
        ITestOrgConviction(org.convictionVoting)
            .initialize(
                org.token, org.token, address(0), address(0), org.vault, 9_999_799, 2_000_000, 10_000, 0.2 ether
            );
        org.agreement = _install(kernel, c.agreement);
        org.incumbent = address(new TestOrgIncumbent(org.token));
        ITestOrgAgreement(org.agreement)
            .initialize(org.incumbent, false, COVENANT_TITLE, COVENANT_CONTENT, c.stakingFactory);
        _wire(acl, operator, voter, keeper, c.stakingFactory);
        if (
            ITestOrgToken(org.token).balanceOf(org.vault) < COMMON_POOL
                || !kernel.hasPermission(org.decisionVoting, org.agreement, CHANGE_AGREEMENT, "")
                || !kernel.hasPermission(org.vault, org.agreement, CHANGE_AGREEMENT, "")
                || acl.getPermissionManager(org.agreement, CHANGE_AGREEMENT) != operator
                || !kernel.hasPermission(operator, org.vault, RUN_SCRIPT, "")
                || !kernel.hasPermission(org.decisionVoting, org.vault, RUN_SCRIPT, "")
                || acl.getPermissionManager(org.vault, RUN_SCRIPT) != operator
                || !kernel.hasPermission(address(uint160(0xdead)), org.convictionVoting, CREATE_PROPOSALS, "")
                || kernel.hasPermission(address(this), address(kernel), APP_MANAGER, "")
                || kernel.hasPermission(address(this), address(acl), CREATE_PERMISSIONS, "")
        ) revert InvalidTestOrg();
    }

    function deployed() external view returns (Addresses memory) {
        return org;
    }

    function _install(ITestOrgKernel kernel, App memory app) private returns (address) {
        return kernel.newAppInstance(app.appId, app.base, "", true);
    }

    function _wire(ITestOrgACL acl, address operator, address voter, address keeper, address stakingFactory)
        private
    {
        address decision = org.decisionVoting;
        address conviction = org.convictionVoting;
        address agreement = org.agreement;
        // The Agent switches the Agreement once Disputes is ready; the operator revokes that and hands the
        // role manager to Decision Voting afterwards. No setup votes (D9).
        acl.createPermission(decision, agreement, CHANGE_AGREEMENT, address(this));
        acl.grantPermission(org.vault, agreement, CHANGE_AGREEMENT);
        acl.setPermissionManager(operator, agreement, CHANGE_AGREEMENT);
        // The Agent owns Disputes. Decision Voting keeps script and execute rights on it; the operator's
        // script right is temporary and revoked at handover.
        acl.createPermission(decision, org.vault, RUN_SCRIPT, address(this));
        acl.grantPermission(operator, org.vault, RUN_SCRIPT);
        acl.setPermissionManager(operator, org.vault, RUN_SCRIPT);
        acl.createPermission(decision, org.vault, EXECUTE, decision);
        acl.createPermission(address(this), agreement, MANAGE_DISPUTABLE, address(this));
        acl.createPermission(agreement, decision, SET_AGREEMENT, decision);
        acl.createPermission(agreement, conviction, SET_AGREEMENT, decision);
        acl.createPermission(ANY_ENTITY, decision, CHALLENGE, decision);
        acl.createPermission(ANY_ENTITY, conviction, CHALLENGE, decision);
        acl.createPermission(voter, decision, CREATE_VOTES, decision);
        // D3: anyone may create Conviction proposals.
        acl.createPermission(ANY_ENTITY, conviction, CREATE_PROPOSALS, decision);
        acl.createPermission(conviction, org.vault, keccak256("TRANSFER_ROLE"), address(this));
        acl.grantPermission(decision, org.vault, keccak256("TRANSFER_ROLE"));
        acl.setPermissionManager(decision, org.vault, keccak256("TRANSFER_ROLE"));
        acl.createPermission(decision, conviction, keccak256("UPDATE_SETTINGS_ROLE"), decision);
        acl.createPermission(decision, conviction, keccak256("PAUSE_CONTRACT_ROLE"), decision);
        acl.createPermission(decision, conviction, keccak256("CANCEL_PROPOSALS_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_VOTE_TIME_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_SUPPORT_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_QUORUM_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_DELEGATED_VOTING_PERIOD_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_QUIET_ENDING_ROLE"), decision);
        acl.createPermission(decision, decision, keccak256("CHANGE_EXECUTION_DELAY_ROLE"), decision);
        acl.createPermission(address(this), org.tokenManager, MINT, address(this));
        acl.createPermission(address(this), org.tokenManager, SET_HOOK, address(this));
        ITestOrgTokenManager(org.tokenManager).registerHook(conviction);
        ITestOrgTokenManager(org.tokenManager).mint(org.vault, COMMON_POOL);
        ITestOrgTokenManager(org.tokenManager).mint(voter, REHEARSAL_SUPPLY);
        ITestOrgTokenManager(org.tokenManager).mint(keeper, REHEARSAL_SUPPLY);
        ITestOrgAgreement(agreement).activate(decision, org.token, COLLATERAL_WINDOW, COLLATERAL, COLLATERAL);
        ITestOrgAgreement(agreement).activate(conviction, org.token, COLLATERAL_WINDOW, COLLATERAL, COLLATERAL);
        org.staking = ITestOrgStakingFactory(stakingFactory).getInstance(org.token);
        _reassign(acl, org.tokenManager, MINT);
        _reassign(acl, org.tokenManager, SET_HOOK);
        _reassign(acl, agreement, MANAGE_DISPUTABLE);
        _reassign(acl, org.kernel, APP_MANAGER);
        _reassign(acl, address(acl), CREATE_PERMISSIONS);
    }

    function _reassign(ITestOrgACL acl, address target, bytes32 role) private {
        acl.grantPermission(org.decisionVoting, target, role);
        acl.revokePermission(address(this), target, role);
        acl.setPermissionManager(org.decisionVoting, target, role);
    }
}

contract DeployTestOrg is Script {
    function run() external returns (TestOrgBootstrap.Addresses memory) {
        TestOrgBootstrap.Config memory config =
            abi.decode(vm.parseJson(vm.readFile(vm.envString("TEST_ORG_CONFIG"))), (TestOrgBootstrap.Config));
        address operator = vm.envAddress("TEST_ORG_OPERATOR");
        address voter = vm.envAddress("TEST_ORG_VOTER");
        address keeper = vm.envAddress("TEST_ORG_KEEPER");
        vm.startBroadcast(operator);
        TestOrgBootstrap bootstrap = new TestOrgBootstrap(config, operator, voter, keeper);
        vm.stopBroadcast();
        TestOrgBootstrap.Addresses memory org = bootstrap.deployed();
        console2.log(
            vm.serializeJsonType(
                "TestOrg(address acl,address agreement,address convictionVoting,address decisionVoting,address incumbent,address kernel,address staking,address token,address tokenManager,address vault)",
                abi.encode(org)
            )
        );
        return org;
    }
}
