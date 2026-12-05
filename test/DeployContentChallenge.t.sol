// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployContentChallengeLayer} from "../script/DeployContentChallengeLayer.s.sol";
import {
    DeployContentChallengeManagerOnCanonicalStake
} from "../script/DeployContentChallengeManagerOnCanonicalStake.s.sol";
import {ContentChallengeManager} from "../src/content/ContentChallengeManager.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {KlerosOptimisticArbitratorAdapter} from "../src/optimistic/KlerosOptimisticArbitratorAdapter.sol";
import {HoneyApproveAndCallAdapter} from "../src/staking/HoneyApproveAndCallAdapter.sol";
import {StakeRegistry} from "../src/staking/StakeRegistry.sol";
import {KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {ContentArbitratorMock} from "./ContentChallengeManager.t.sol";

contract DeployContentChallengeTest is Test {
    MockMiniMeHoney private token;
    KlerosCore private core;
    StakeRegistry private canonicalRegistry;
    ContentArbitratorMock private existingArbitrator;
    DeployContentChallengeLayer private layerScript;
    DeployContentChallengeManagerOnCanonicalStake private canonicalScript;

    string private deployerKey;
    address private deployer;
    address private registryOwner = makeAddr("registry owner");
    address private managerOwner = makeAddr("manager owner");
    address private arbitratorOwner = makeAddr("arbitrator owner");
    address private treasury = makeAddr("treasury");
    uint256 private constant FUNDING_TARGET = 25 ether;
    uint64 private constant RESPONSE_DURATION = 30 hours;
    uint64 private constant FINALITY_DELAY = 2 hours;

    function setUp() public {
        uint256 key;
        (deployer, key) = makeAddrAndKey("synthetic deployer");
        token = new MockMiniMeHoney("Synthetic Honey", "HNY");
        core = new KlerosCore();
        canonicalRegistry = new StakeRegistry(token, deployer);
        existingArbitrator = new ContentArbitratorMock(1 ether);
        layerScript = new DeployContentChallengeLayer();
        canonicalScript = new DeployContentChallengeManagerOnCanonicalStake();

        deployerKey = vm.toString(bytes32(key));
        vm.setEnv("DEPLOYER_PRIVATE_KEY", deployerKey);
        vm.setEnv("STAKE_TOKEN", vm.toString(address(token)));
        vm.setEnv("STAKE_REGISTRY_OWNER", vm.toString(registryOwner));
        vm.setEnv("STAKE_REGISTRY", vm.toString(address(canonicalRegistry)));
        vm.setEnv("KLEROS_CORE", vm.toString(address(core)));
        vm.setEnv("CONTENT_CHALLENGE_OWNER", vm.toString(managerOwner));
        vm.setEnv("CONTENT_CHALLENGE_TREASURY", vm.toString(treasury));
        vm.setEnv("CONTENT_CHALLENGE_ARBITRATOR_OWNER", vm.toString(arbitratorOwner));
        vm.setEnv("CONTENT_CHALLENGE_ARBITRATOR", vm.toString(address(existingArbitrator)));
        vm.setEnv("CONTENT_CHALLENGE_SIDE_FUNDING_TARGET", vm.toString(FUNDING_TARGET));
        vm.setEnv("CONTENT_CHALLENGE_RESPONSE_DURATION", vm.toString(uint256(RESPONSE_DURATION)));
        vm.setEnv("CONTENT_CHALLENGE_FINALITY_DELAY", vm.toString(uint256(FINALITY_DELAY)));
        vm.setEnv("AUTOMATION_COURT_ID", "2");
        vm.setEnv("CONTENT_CHALLENGE_JURORS", "3");
        vm.setEnv("DISPUTE_KIT_CLASSIC_ID", "1");
    }

    // Environment cheatcodes are process-wide. Run the input variants in order.
    function testDeploymentScriptsOnSyntheticStake() public {
        _checkFreshLayer();
        _checkCanonicalRegistry();
        _checkRejectedInputs();
    }

    function _checkFreshLayer() private {
        (
            KlerosOptimisticArbitratorAdapter arbitrator,
            StakeRegistry registry,
            ContentChallengeManager manager,
            HoneyApproveAndCallAdapter adapter
        ) = layerScript.run();

        assertEq(registry.owner(), registryOwner);
        assertEq(arbitrator.owner(), arbitratorOwner);
        assertEq(address(arbitrator.klerosCore()), address(core));
        assertEq(address(arbitrator.feeToken()), address(token));
        assertEq(arbitrator.automationCourtExtraData(), abi.encode(uint256(2), uint256(3), uint256(1)));
        assertEq(arbitrator.openRulingFinalityDelay(), FINALITY_DELAY);
        _assertWiring(registry, manager, adapter, address(arbitrator));
        _openChallenge(registry, manager, adapter);
    }

    function _checkCanonicalRegistry() private {
        vm.setEnv("STAKE_REGISTRY_OWNER", vm.toString(deployer));
        address member = makeAddr("existing staker");
        token.mint(member, 10 ether);
        vm.startPrank(member);
        token.approve(address(canonicalRegistry), 10 ether);
        canonicalRegistry.deposit(10 ether);
        vm.stopPrank();

        (ContentChallengeManager manager, HoneyApproveAndCallAdapter adapter) = canonicalScript.run();

        assertEq(canonicalRegistry.owner(), deployer);
        assertEq(canonicalRegistry.totalBalanceOf(member), 10 ether);
        _assertWiring(canonicalRegistry, manager, adapter, address(existingArbitrator));
        _openChallenge(canonicalRegistry, manager, adapter);
    }

    function _checkRejectedInputs() private {
        vm.setEnv("DEPLOYER_PRIVATE_KEY", "");
        vm.expectRevert();
        layerScript.run();
        vm.setEnv("DEPLOYER_PRIVATE_KEY", deployerKey);

        vm.setEnv("CONTENT_CHALLENGE_TREASURY", vm.toString(address(0)));
        vm.expectRevert(DeployContentChallengeLayer.ZeroRoleAddress.selector);
        layerScript.run();
        vm.setEnv("CONTENT_CHALLENGE_TREASURY", vm.toString(treasury));

        vm.setEnv("CONTENT_CHALLENGE_RESPONSE_DURATION", vm.toString(uint256(type(uint64).max) + 1));
        vm.expectRevert(DeployContentChallengeLayer.InvalidResponseDuration.selector);
        layerScript.run();
        vm.setEnv("CONTENT_CHALLENGE_RESPONSE_DURATION", vm.toString(uint256(RESPONSE_DURATION)));

        vm.setEnv("STAKE_REGISTRY_OWNER", vm.toString(registryOwner));
        vm.expectRevert(DeployContentChallengeManagerOnCanonicalStake.RegistryOwnerMismatch.selector);
        canonicalScript.run();

        vm.setEnv("STAKE_REGISTRY_OWNER", vm.toString(deployer));
        vm.setEnv("STAKE_TOKEN", vm.toString(address(new MockMiniMeHoney("Other Token", "OTHER"))));
        vm.expectRevert(DeployContentChallengeManagerOnCanonicalStake.RegistryStakeTokenMismatch.selector);
        canonicalScript.run();
    }

    function _assertWiring(
        StakeRegistry registry,
        ContentChallengeManager manager,
        HoneyApproveAndCallAdapter adapter,
        address arbitrator
    ) private view {
        assertEq(address(registry.stakeToken()), address(token));
        assertEq(address(adapter.honey()), address(token));
        assertEq(address(adapter.stakeRegistry()), address(registry));
        assertEq(address(manager.stakeRegistry()), address(registry));
        assertEq(address(manager.arbitrator()), arbitrator);
        assertEq(manager.treasury(), treasury);
        assertEq(manager.owner(), managerOwner);
        assertEq(manager.sideFundingTarget(), FUNDING_TARGET);
        assertEq(manager.responseDuration(), RESPONSE_DURATION);
        assertTrue(registry.managers(address(manager)));
        assertTrue(registry.managers(address(adapter)));
        assertTrue(manager.intentExecutors(address(adapter)));
    }

    function _openChallenge(StakeRegistry registry, ContentChallengeManager manager, HoneyApproveAndCallAdapter adapter)
        private
    {
        address challenger = makeAddr("challenger");
        token.mint(challenger, FUNDING_TARGET);
        HoneyApproveAndCallAdapter.OpenContentChallengeIntent memory payload =
            HoneyApproveAndCallAdapter.OpenContentChallengeIntent({
                manager: manager,
                contentId: keccak256("synthetic content"),
                localCaseIdHash: keccak256("synthetic case"),
                respondent: makeAddr("respondent"),
                evidenceURI: "ipfs://synthetic-evidence"
            });
        bytes memory intent = abi.encode(HoneyApproveAndCallAdapter.Intent.OpenContentChallenge, abi.encode(payload));
        vm.prank(challenger);
        assertTrue(token.approveAndCall(address(adapter), FUNDING_TARGET, intent));
        assertEq(manager.nextChallengeId(), 2);
        assertEq(registry.lockedBalanceOf(challenger), FUNDING_TARGET);
    }
}
