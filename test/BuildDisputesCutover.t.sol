// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {BuildDisputesCutover} from "../script/cutover/BuildDisputesCutover.s.sol";
import {DisputesReadiness} from "../script/cutover/DisputesReadiness.sol";
import {DeployDisputes} from "../script/DeployDisputes.s.sol";
import {DisputesConfig} from "../script/DisputesConfig.sol";
import {DisputesDaoFixture, DisputesAgreementFixture} from "./DeployDisputes.t.sol";
import {BlockHashRNG} from "../vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";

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
        bytes32 outHash = keccak256(abi.encode(blockHash, vm.getBlockNumber(), ctx, false, true, rngHash, uint256(17)));
        BuildDisputesCutover.Verification memory v = BuildDisputesCutover.Verification({
            blockHash: blockHash,
            blockNumber: vm.getBlockNumber(),
            context: ctx,
            finalized: false,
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
}
