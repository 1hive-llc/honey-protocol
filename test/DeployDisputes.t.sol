// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "../script/DisputesConfig.sol";
import {DeployDisputes} from "../script/DeployDisputes.s.sol";
import {CheckDisputes} from "../script/CheckDisputes.s.sol";
import {DisputesReadiness} from "../script/cutover/DisputesReadiness.sol";
import {BlockHashRNG} from "../vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {IOptimisticArbitrator} from "../src/optimistic/IOptimisticArbitrator.sol";
import {KlerosOptimisticArbitratorAdapter} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {OptimisticExecutor} from "../src/optimistic/OptimisticExecutor.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {IERC20} from "../src/token/IERC20.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {HoneyStakeWeightStrategy} from "../vendor/kleros-v2/contracts/src/honey/HoneyStakeWeightStrategy.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {IERC20 as CoreToken, KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {ICourtEligibility} from "../vendor/kleros-v2/contracts/src/arbitration/interfaces/ICourtEligibility.sol";
import {IRNG} from "../vendor/kleros-v2/contracts/src/rng/IRNG.sol";

contract DisputesDaoFixture {
    address private immutable operator = msg.sender;

    function execute(address target, bytes calldata data) external {
        require(msg.sender == operator);
        (bool ok, bytes memory reason) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(reason, 32), mload(reason))
            }
        }
    }

    function executeBatch(address[] calldata targets, bytes[] calldata calls) external {
        require(msg.sender == operator && targets.length == calls.length);
        for (uint256 i; i < targets.length; ++i) {
            (bool ok, bytes memory reason) = targets[i].call(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(reason, 32), mload(reason))
                }
            }
        }
    }
}

contract DisputesRngFixture is IDisputesRandomnessGovernance, IRNG {
    address public immutable owner;
    address public consumer;

    constructor(address dao) {
        owner = dao;
    }

    function changeConsumer(address consumer_) external {
        require(msg.sender == owner);
        consumer = consumer_;
    }

    function requestRandomness() external view {
        require(msg.sender == consumer);
    }

    function receiveRandomness() external view returns (uint256) {
        require(msg.sender == consumer);
        return 1;
    }
}

contract DisputesAgreementFixture is IDisputesAgreementSettings {
    address private immutable dao;
    address private immutable oldArbitrator;
    address private current;
    string private title;
    bytes private content;

    constructor(address dao_, address oldArbitrator_) {
        dao = dao_;
        oldArbitrator = oldArbitrator_;
    }

    function changeSetting(address arbitrator, bool enableCashier, string calldata title_, bytes calldata content_)
        external
    {
        require(msg.sender == dao && !enableCashier);
        current = arbitrator;
        title = title_;
        content = content_;
    }

    function getCurrentSettingId() external view returns (uint256) {
        return current == address(0) ? 0 : 1;
    }

    function getSetting(uint256 id) external view returns (address, address, string memory, bytes memory) {
        return id == 0 ? (oldArbitrator, address(0), "", bytes("")) : (current, address(0), title, content);
    }
}

contract DeployDisputesTest is Test {
    string private constant VARIANT = "cache/disputes-test-variant.json";
    string private constant CONFIG = "script/config/disputes.example.json";

    function testDeployDisputesAndStakeAfterDaoSetup() public {
        _installFixtures();
        DeployDisputes deployer = new DeployDisputes();
        CheckDisputes checker = new CheckDisputes();
        DisputesConfig.Config memory c = deployer.readConfig(CONFIG);
        // Any funded account may deploy, including one with a non-zero nonce.
        vm.setNonce(c.deployer, 7);
        vm.setEnv("DISPUTES_CONFIG", CONFIG);
        DisputesConfig.Deployment memory d = deployer.run();
        assertLe(d.coreImplementation.code.length, 24_576);
        KlerosCore core = KlerosCore(payable(d.core));
        assertTrue(core.paused());
        assertTrue(core.arbitrableWhitelistEnabled());
        assertEq(core.owner(), c.dao);
        assertEq(core.pendingOwner(), address(0));
        assertEq(IdentityRegistry(d.identityRegistry).owner(), c.dao);
        assertEq(d.optimisticIdentityRegistry, address(0));

        DisputesReadiness.Policy memory policy = _policy(address(this), c.human.minStake);
        checker.check(CONFIG, d, CheckDisputes.Mode.PreSetup, policy);

        _configureAsDao(c, d, address(this));
        checker.check(CONFIG, d, CheckDisputes.Mode.PreCutover, policy);
        _assertIntakeRefusedBeforeSwitch(c, d);

        DisputesDaoFixture(c.dao).execute(d.core, abi.encodeCall(KlerosCore.unpause, ()));

        MockMiniMeHoney honey = MockMiniMeHoney(c.honey);
        honey.mint(address(this), c.human.minStake);
        assertTrue(honey.approve(d.core, c.human.minStake));
        core.setStake(1, c.human.minStake);
        assertTrue(SortitionModule(d.sortition).stakingStarted());
        checker.check(CONFIG, d, CheckDisputes.Mode.BeforeAgreementSwitch, policy);
        _assertIntakeRefusedBeforeSwitch(c, d);
        _switchAgreement(c, d);
        assertEq(IDisputesAgreementSettings(c.agreement.app).getCurrentSettingId(), 1);
        checker.check(CONFIG, d, CheckDisputes.Mode.PostCutover, policy);
        core.setStake(1, 0);
        assertEq(honey.balanceOf(address(this)), c.human.minStake);
    }

    function testOptionalIdentityWiringAndFeeBounds() public {
        _installFixtures();
        vm.writeFile(VARIANT, vm.readFile(CONFIG));
        vm.writeJson("true", VARIANT, ".identity.useOptimisticIdentityRegistry");
        vm.writeJson("1", VARIANT, ".identity.challengeBond");
        DeployDisputes deployer = new DeployDisputes();
        CheckDisputes checker = new CheckDisputes();
        vm.expectRevert(abi.encodeWithSelector(DisputesConfig.InvalidConfig.selector, "round-zero fee exceeds bond"));
        deployer.deploy(VARIANT);
        vm.writeJson(vm.toString(uint256(10 ether)), VARIANT, ".identity.challengeBond");
        DisputesConfig.Config memory c = deployer.readConfig(VARIANT);
        DisputesConfig.Deployment memory d = deployer.deploy(VARIANT);
        assertGt(d.optimisticIdentityRegistry.code.length, 0);
        DisputesReadiness.Policy memory policy = _policy(address(this), c.human.minStake);
        checker.check(VARIANT, d, CheckDisputes.Mode.PreSetup, policy);
        _configureAsDao(c, d, address(this));
        checker.check(VARIANT, d, CheckDisputes.Mode.PreCutover, policy);
        vm.removeFile(VARIANT);
    }

    function _policy(address keeper, uint256 minStake) private pure returns (DisputesReadiness.Policy memory policy) {
        policy.keepers = new address[](1);
        policy.keepers[0] = keeper;
        policy.minimumKeepers = 1;
        policy.minimumStake = minStake;
    }

    function _configureAsDao(DisputesConfig.Config memory c, DisputesConfig.Deployment memory d, address keeper)
        private
    {
        DisputesDaoFixture dao = DisputesDaoFixture(c.dao);
        dao.execute(
            d.sortition,
            abi.encodeCall(SortitionModule.changeStakeWeightStrategy, (HoneyStakeWeightStrategy(d.weighting)))
        );
        uint256[4] memory humanPeriods =
            [c.human.periods[0], c.human.periods[1], c.human.periods[2], c.human.periods[3]];
        dao.execute(
            d.core,
            abi.encodeCall(
                KlerosCore.changeCourtParameters,
                (
                    1,
                    c.human.hiddenVotes,
                    c.human.minStake,
                    c.human.alpha,
                    c.human.feePerKeeper,
                    c.human.keepersForAppealJump,
                    humanPeriods,
                    ICourtEligibility(d.eligibility)
                )
            )
        );
        uint256[] memory kits = new uint256[](1);
        kits[0] = c.core.classicKit;
        uint256[4] memory autoPeriods =
            [c.automation.periods[0], c.automation.periods[1], c.automation.periods[2], c.automation.periods[3]];
        dao.execute(
            d.core,
            abi.encodeCall(
                KlerosCore.createCourt,
                (
                    1,
                    c.automation.hiddenVotes,
                    c.automation.minStake,
                    c.automation.alpha,
                    c.automation.feePerKeeper,
                    c.automation.keepersForAppealJump,
                    autoPeriods,
                    abi.encode(c.core.treeBranching),
                    kits,
                    ICourtEligibility(d.eligibility)
                )
            )
        );
        dao.execute(d.core, abi.encodeCall(KlerosCore.changePinakion, (CoreToken(c.honey))));
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeAcceptedFeeTokens, (CoreToken(c.honey), true)));
        dao.execute(c.rng, abi.encodeCall(IDisputesRandomnessGovernance.changeConsumer, (d.sortition)));
        if (!c.identity.useOptimisticIdentityRegistry) {
            address[] memory accounts = new address[](1);
            accounts[0] = keeper;
            dao.execute(d.identityRegistry, abi.encodeCall(IdentityRegistry.verifyIdentity, (keeper, accounts)));
        }
    }

    function _assertIntakeRefusedBeforeSwitch(DisputesConfig.Config memory c, DisputesConfig.Deployment memory d)
        private
    {
        address[] memory targets = new address[](1);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = c.honey;
        calls[0] = abi.encodeCall(IERC20.balanceOf, (address(this)));
        vm.expectRevert(OptimisticExecutor.ActionNotFound.selector);
        OptimisticExecutor(payable(d.executor)).scheduleAction(1, targets, values, calls, "Before cutover");

        vm.expectRevert(StakeRegistry.NotManager.selector);
        ContentChallengeManager(d.contentManager)
            .openChallenge(keccak256("content"), keccak256("case"), address(0xBEEF), "Before cutover");

        vm.expectRevert(KlerosOptimisticArbitratorAdapter.RequesterOnly.selector);
        KlerosOptimisticArbitratorAdapter(d.optimisticAdapter).createDispute(2, "", address(this), 0);

        vm.expectRevert();
        SortitionModule(d.sortition).passPhase();

        vm.expectRevert();
        BlockHashRNG(c.rng).requestRandomness();

        assertEq(BlockHashRNG(c.rng).requestTimestamp(), 0);
        assertEq(SortitionModule(d.sortition).randomNumber(), 0);
        assertEq(SortitionModule(d.sortition).disputesWithoutJurors(), 0);
    }

    function _switchAgreement(DisputesConfig.Config memory c, DisputesConfig.Deployment memory d) private {
        DisputesDaoFixture dao = DisputesDaoFixture(c.dao);
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.optimisticAdapter, true)));
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.agreementAdapter, true)));
        dao.execute(
            d.executor,
            abi.encodeCall(
                OptimisticExecutor.createAgreement,
                (
                    IERC20(c.honey),
                    IOptimisticArbitrator(d.optimisticAdapter),
                    c.executor.submitterBond,
                    c.executor.challengerBond,
                    c.executor.challengeDuration,
                    c.executor.responseDuration,
                    c.executor.executionWindow,
                    c.executor.metadataURI
                )
            )
        );
        dao.execute(
            d.contentManager, abi.encodeCall(ContentChallengeManager.setIntentExecutor, (d.approveAndCallAdapter, true))
        );
        dao.execute(d.stakeRegistry, abi.encodeCall(StakeRegistry.setDepositor, (d.approveAndCallAdapter, true)));
        dao.execute(
            d.stakeRegistry,
            abi.encodeCall(StakeRegistry.setManager, (StakeContext.CONTENT_CHALLENGE, d.contentManager))
        );
        dao.execute(
            d.optimisticAdapter,
            abi.encodeCall(KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.contentManager, true))
        );
        dao.execute(
            d.optimisticAdapter,
            abi.encodeCall(KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.executor, true))
        );
        if (c.identity.useOptimisticIdentityRegistry) {
            dao.execute(
                d.stakeRegistry,
                abi.encodeCall(StakeRegistry.setManager, (StakeContext.IDENTITY_BOND, d.optimisticIdentityRegistry))
            );
            dao.execute(
                d.stakeRegistry,
                abi.encodeCall(
                    StakeRegistry.setManager, (StakeContext.REGISTRY_CHALLENGE_BOND, d.optimisticIdentityRegistry)
                )
            );
            dao.execute(
                d.stakeRegistry,
                abi.encodeCall(
                    StakeRegistry.setManager, (StakeContext.REGISTRY_RESPONSE_BOND, d.optimisticIdentityRegistry)
                )
            );
            dao.execute(
                d.optimisticAdapter,
                abi.encodeCall(
                    KlerosOptimisticArbitratorAdapter.setDisputeRequester, (d.optimisticIdentityRegistry, true)
                )
            );
        }
        dao.execute(
            c.agreement.app,
            abi.encodeCall(
                IDisputesAgreementSettings.changeSetting,
                (d.agreementAdapter, false, c.agreement.title, c.agreement.content)
            )
        );
    }

    function _installFixtures() private {
        string memory json = vm.readFile(CONFIG);
        address dao = vm.parseJsonAddress(json, ".dao");
        vm.etch(dao, address(new DisputesDaoFixture()).code);
        address rngAddr = vm.parseJsonAddress(json, ".rng");
        vm.etch(rngAddr, address(new BlockHashRNG(dao, address(0), 30)).code);
        vm.store(rngAddr, bytes32(0), bytes32(uint256(uint160(dao))));
        address prior = vm.parseJsonAddress(json, ".agreement.previousArbitrator");
        vm.etch(vm.parseJsonAddress(json, ".agreement.app"), address(new DisputesAgreementFixture(dao, prior)).code);
        bytes memory tokenCode = address(new MockMiniMeHoney("Synthetic Honey", "HNY")).code;
        address honey = vm.parseJsonAddress(json, ".honey");
        vm.etch(honey, tokenCode);
        MockMiniMeHoney(honey).enableTransfers(true);
        vm.etch(vm.parseJsonAddress(json, ".wrappedNative"), tokenCode);
    }
}
