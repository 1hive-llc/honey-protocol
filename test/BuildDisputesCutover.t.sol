// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {BuildDisputesCutover} from "../script/cutover/BuildDisputesCutover.s.sol";
import {CheckDisputes} from "../script/CheckDisputes.s.sol";
import {DisputesReadiness} from "../script/cutover/DisputesReadiness.sol";
import {DeployDisputes} from "../script/DeployDisputes.s.sol";
import {DisputesConfig} from "../script/DisputesConfig.sol";
import {DisputesDaoFixture, DisputesAgreementFixture} from "./DeployDisputes.t.sol";
import {KlerosCore, ICourtEligibility} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {BlockHashRNG} from "../vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {StakeContext} from "../src/staking/StakeContext.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";

contract BuildDisputesCutoverTest is Test {
    string private constant CONFIG = "script/config/disputes.example.json";
    DisputesConfig.Config private c;
    DisputesConfig.Deployment private d;
    BuildDisputesCutover private builder;

    function setUp() public {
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

        DeployDisputes deployer = new DeployDisputes();
        c = deployer.readConfig(CONFIG);
        vm.setNonce(c.deployer, 17);
        d = deployer.deploy(CONFIG);
        builder = new BuildDisputesCutover();
    }

    function testVerificationContextCommitsToCompleteConfigAndLegacy() public view {
        BuildDisputesCutover.Legacy memory legacy = BuildDisputesCutover.Legacy(c.dao, c.dao, c.dao, c.dao);
        address[] memory keepers = new address[](1);
        keepers[0] = c.deployer;
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(keepers, 1, c.human.minStake);

        bytes32 base = builder.verificationContext(c, legacy, d, policy, 17, BuildDisputesCutover.Phase.Setup);

        DisputesConfig.Config memory changedAuto = c;
        changedAuto.automation.alpha = c.automation.alpha + 1;
        assertTrue(
            builder.verificationContext(changedAuto, legacy, d, policy, 17, BuildDisputesCutover.Phase.Setup) != base
        );

        DisputesConfig.Config memory changedExec = c;
        changedExec.executor.metadataURI = "ipfs://synthetic-policy-v2";
        assertTrue(
            builder.verificationContext(changedExec, legacy, d, policy, 17, BuildDisputesCutover.Phase.Setup) != base
        );

        BuildDisputesCutover.Legacy memory changedLegacy = legacy;
        changedLegacy.acl = address(0x123456);
        assertTrue(
            builder.verificationContext(c, changedLegacy, d, policy, 17, BuildDisputesCutover.Phase.Setup) != base
        );
    }

    function testVerificationRejectsUnfinalizedReport() public {
        BuildDisputesCutover.Legacy memory legacy = BuildDisputesCutover.Legacy(c.dao, c.dao, c.dao, c.dao);
        address[] memory keepers = new address[](1);
        keepers[0] = c.deployer;
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(keepers, 1, c.human.minStake);
        bytes32 ctx = builder.verificationContext(c, legacy, d, policy, 17, BuildDisputesCutover.Phase.Setup);
        bytes32 blockHash = bytes32(uint256(1));
        bytes32 rngHash = c.rng.codehash;
        bytes32 outHash =
            keccak256(abi.encode(blockHash, vm.getBlockNumber(), ctx, false, bytes32(0), true, rngHash, uint256(17)));
        BuildDisputesCutover.Verification memory v = BuildDisputesCutover.Verification({
            blockHash: blockHash,
            blockNumber: vm.getBlockNumber(),
            context: ctx,
            finalized: false,
            finalizedBlockHash: bytes32(0),
            outputHash: outHash,
            passed: true,
            rngRuntimeHash: rngHash,
            startNonce: 17
        });
        vm.expectRevert(
            abi.encodeWithSelector(
                BuildDisputesCutover.CutoverCheckFailed.selector, "Verification must use a finalized block"
            )
        );
        builder.build(c, d, legacy, BuildDisputesCutover.Phase.Setup, policy, v);
    }

    function testReadinessGuardRequiresBothHumanAndAutomationCoverage() public {
        address keeper1 = address(0x1111);
        address keeper2 = address(0x2222);
        address keeper1Alt = address(0x1112);
        address[] memory twoKeepers = new address[](2);
        twoKeepers[0] = keeper1;
        twoKeepers[1] = keeper2;

        _setupAndUnpause(twoKeepers);
        // Link a second operational wallet to keeper1's identity to test deduplication.
        DisputesDaoFixture(c.dao)
            .execute(d.identityRegistry, abi.encodeCall(IdentityRegistry.linkAccount, (keeper1, keeper1Alt)));

        KlerosCore core = KlerosCore(payable(d.core));
        SortitionModule sortition = SortitionModule(d.sortition);
        DisputesReadiness guard = DisputesReadiness(d.readinessGuard);
        MockMiniMeHoney honey = MockMiniMeHoney(c.honey);
        uint256 humanMin = c.human.minStake;
        uint256 autoMin = c.automation.minStake;

        // 1. Human-only stake for both Keepers must revert because Automation (2) has 0 drawable Keepers.
        _stake(honey, core, keeper1, 1, humanMin);
        _stake(honey, core, keeper2, 1, humanMin);
        DisputesReadiness.Policy memory policy = DisputesReadiness.Policy(twoKeepers, 2, 2 * humanMin);
        vm.expectRevert(abi.encodeWithSelector(DisputesReadiness.DisputesNotReady.selector, 2 * humanMin, 0));
        guard.requireReady(core, sortition, d.weighting, policy);

        // 2. Adding Automation stake for only 1 of 2 required Keepers still reverts.
        _stake(honey, core, keeper1, 2, autoMin);
        vm.expectRevert(abi.encodeWithSelector(DisputesReadiness.DisputesNotReady.selector, 2 * humanMin + autoMin, 1));
        guard.requireReady(core, sortition, d.weighting, policy);

        // 3. Adding Automation stake for the second Keeper satisfies both policies.
        _stake(honey, core, keeper2, 2, autoMin);
        guard.requireReady(core, sortition, d.weighting, policy);

        // 4. Automation-only stake (after withdrawing Human stake) must also revert.
        vm.prank(keeper1);
        core.setStake(1, 0);
        vm.prank(keeper2);
        core.setStake(1, 0);
        DisputesReadiness.Policy memory autoThreshold = DisputesReadiness.Policy(twoKeepers, 2, 2 * autoMin);
        vm.expectRevert(abi.encodeWithSelector(DisputesReadiness.DisputesNotReady.selector, 2 * autoMin, 0));
        guard.requireReady(core, sortition, d.weighting, autoThreshold);

        // 5. Two operational wallets for the same identity count as only one Keeper.
        _stake(honey, core, keeper1, 1, humanMin);
        _stake(honey, core, keeper1Alt, 1, humanMin);
        _stake(honey, core, keeper1Alt, 2, autoMin);
        address[] memory sameIdentityWallets = new address[](2);
        sameIdentityWallets[0] = keeper1;
        sameIdentityWallets[1] = keeper1Alt;
        DisputesReadiness.Policy memory dupPolicy = DisputesReadiness.Policy(sameIdentityWallets, 2, humanMin + autoMin);
        vm.expectRevert(abi.encodeWithSelector(DisputesReadiness.DisputesNotReady.selector, humanMin + autoMin, 1));
        guard.requireReady(core, sortition, d.weighting, dupPolicy);
    }

    function testStakeRegistryDepositsBeforeSetupAndBeforeSwitchStillInstallContentManagerImmediately() public {
        address keeper1 = address(0x3333);
        address[] memory keepers = new address[](1);
        keepers[0] = keeper1;
        DisputesReadiness.Policy memory policy =
            DisputesReadiness.Policy(keepers, 1, c.human.minStake + c.automation.minStake);
        CheckDisputes checker = new CheckDisputes();
        StakeRegistry ledger = StakeRegistry(d.stakeRegistry);
        DisputesReadiness guard = DisputesReadiness(d.readinessGuard);
        MockMiniMeHoney honey = MockMiniMeHoney(c.honey);
        address member = address(0x4444);

        // Reproduction A: deposit and full withdrawal before setup.
        uint256 snap = vm.snapshotState();
        honey.mint(member, 5 ether);
        vm.startPrank(member);
        honey.approve(d.stakeRegistry, 5 ether);
        ledger.deposit(5 ether);
        ledger.withdraw(5 ether);
        vm.stopPrank();
        assertTrue(ledger.depositsStarted());
        assertEq(ledger.totalDeposited(), 0);

        checker.check(CONFIG, d, CheckDisputes.Mode.PreSetup, policy);
        _setupAndUnpause(keepers);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 1, c.human.minStake);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 2, c.automation.minStake);
        checker.check(CONFIG, d, CheckDisputes.Mode.BeforeAgreementSwitch, policy);

        // Before setManager, requireManagerActive must revert.
        vm.expectRevert(
            abi.encodeWithSelector(DisputesReadiness.StakeManagerNotActive.selector, address(0), uint64(0), uint256(0))
        );
        guard.requireManagerActive(ledger, StakeContext.CONTENT_CHALLENGE, d.contentManager);

        _executeSwitch();
        assertEq(ledger.contextManager(StakeContext.CONTENT_CHALLENGE), d.contentManager);
        assertEq(ledger.pendingManagerCount(), 0);
        guard.requireManagerActive(ledger, StakeContext.CONTENT_CHALLENGE, d.contentManager);
        checker.check(CONFIG, d, CheckDisputes.Mode.PostCutover, policy);

        // After installation, a subsequent replacement is delayed and requireManagerActive rejects pending changes.
        DisputesDaoFixture(c.dao)
            .execute(
                d.stakeRegistry, abi.encodeCall(StakeRegistry.setManager, (StakeContext.CONTENT_CHALLENGE, d.executor))
            );
        assertEq(ledger.pendingManagerCount(), 1);
        vm.expectRevert();
        guard.requireManagerActive(ledger, StakeContext.CONTENT_CHALLENGE, d.contentManager);
        assertTrue(vm.revertToState(snap));

        // Reproduction B: direct deposit between setup/build and switch execution.
        snap = vm.snapshotState();
        _setupAndUnpause(keepers);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 1, c.human.minStake);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 2, c.automation.minStake);
        honey.mint(member, 2 ether);
        vm.startPrank(member);
        honey.approve(d.stakeRegistry, 2 ether);
        ledger.deposit(2 ether);
        vm.stopPrank();
        assertTrue(ledger.depositsStarted());
        assertEq(ledger.totalDeposited(), 2 ether);
        _executeSwitch();
        assertEq(ledger.contextManager(StakeContext.CONTENT_CHALLENGE), d.contentManager);
        assertEq(ledger.pendingManagerCount(), 0);
        guard.requireManagerActive(ledger, StakeContext.CONTENT_CHALLENGE, d.contentManager);
        checker.check(CONFIG, d, CheckDisputes.Mode.PostCutover, policy);
        assertTrue(vm.revertToState(snap));

        // Control: no deposits at all.
        _setupAndUnpause(keepers);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 1, c.human.minStake);
        _stake(honey, KlerosCore(payable(d.core)), keeper1, 2, c.automation.minStake);
        _executeSwitch();
        assertEq(ledger.contextManager(StakeContext.CONTENT_CHALLENGE), d.contentManager);
        assertEq(ledger.pendingManagerCount(), 0);
        guard.requireManagerActive(ledger, StakeContext.CONTENT_CHALLENGE, d.contentManager);
        checker.check(CONFIG, d, CheckDisputes.Mode.PostCutover, policy);
    }

    function _setupAndUnpause(address[] memory keepers) private {
        DisputesDaoFixture dao = DisputesDaoFixture(c.dao);
        dao.execute(d.sortition, abi.encodeWithSignature("changeStakeWeightStrategy(address)", d.weighting));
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
        uint256[4] memory autoPeriods =
            [c.automation.periods[0], c.automation.periods[1], c.automation.periods[2], c.automation.periods[3]];
        uint256[] memory kits = new uint256[](1);
        kits[0] = 1;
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
        dao.execute(d.core, abi.encodeCall(KlerosCore.changePinakion, (IERC20(c.honey))));
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeAcceptedFeeTokens, (IERC20(c.honey), true)));
        dao.execute(c.rng, abi.encodeWithSignature("changeConsumer(address)", d.sortition));
        for (uint256 i; i < keepers.length; ++i) {
            address[] memory list = new address[](1);
            list[0] = keepers[i];
            dao.execute(d.identityRegistry, abi.encodeCall(IdentityRegistry.verifyIdentity, (keepers[i], list)));
        }
        dao.execute(d.core, abi.encodeCall(KlerosCore.unpause, ()));
    }

    function _stake(MockMiniMeHoney honey, KlerosCore core, address keeper, uint96 courtId, uint256 amount) private {
        honey.mint(keeper, amount);
        vm.startPrank(keeper);
        honey.approve(address(core), 0);
        honey.approve(address(core), amount);
        core.setStake(courtId, amount);
        vm.stopPrank();
    }

    function _executeSwitch() private {
        DisputesDaoFixture dao = DisputesDaoFixture(c.dao);
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.optimisticAdapter, true)));
        dao.execute(d.core, abi.encodeCall(KlerosCore.changeArbitrableWhitelist, (d.agreementAdapter, true)));
        dao.execute(
            d.executor,
            abi.encodeWithSignature(
                "createAgreement(address,address,uint256,uint256,uint64,uint64,uint64,string)",
                c.honey,
                d.optimisticAdapter,
                c.executor.submitterBond,
                c.executor.challengerBond,
                c.executor.challengeDuration,
                c.executor.responseDuration,
                c.executor.executionWindow,
                c.executor.metadataURI
            )
        );
        dao.execute(
            d.contentManager, abi.encodeWithSignature("setIntentExecutor(address,bool)", d.approveAndCallAdapter, true)
        );
        dao.execute(d.stakeRegistry, abi.encodeCall(StakeRegistry.setDepositor, (d.approveAndCallAdapter, true)));
        dao.execute(
            d.stakeRegistry,
            abi.encodeCall(StakeRegistry.setManager, (StakeContext.CONTENT_CHALLENGE, d.contentManager))
        );
        dao.execute(
            d.optimisticAdapter, abi.encodeWithSignature("setDisputeRequester(address,bool)", d.contentManager, true)
        );
        dao.execute(d.optimisticAdapter, abi.encodeWithSignature("setDisputeRequester(address,bool)", d.executor, true));
        dao.execute(
            d.readinessGuard,
            abi.encodeCall(
                DisputesReadiness.requireManagerActive,
                (StakeRegistry(d.stakeRegistry), StakeContext.CONTENT_CHALLENGE, d.contentManager)
            )
        );
        dao.execute(
            c.agreement.app,
            abi.encodeWithSignature(
                "changeSetting(address,bool,string,bytes)",
                d.agreementAdapter,
                false,
                c.agreement.title,
                c.agreement.content
            )
        );
    }
}
