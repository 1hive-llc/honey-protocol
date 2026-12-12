// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {DisputesConfig, IDisputesAgreementSettings, IDisputesRandomnessGovernance} from "../script/DisputesConfig.sol";
import {DeployDisputes} from "../script/DeployDisputes.s.sol";
import {IdentityRegistry} from "../src/identity/IdentityRegistry.sol";
import {SortitionModule} from "../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {MockMiniMeHoney} from "../src/mocks/MockMiniMeHoney.sol";
import {KlerosCore} from "../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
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
            (bool ok,) = targets[i].call(calls[i]);
            require(ok);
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

    function testDeployDisputesAndStakeAfterDaoHandover() public {
        _installFixtures();
        DeployDisputes deployer = new DeployDisputes();
        DisputesConfig.Config memory c = deployer.readConfig(CONFIG);
        vm.setEnv("DISPUTES_CONFIG", CONFIG);
        DisputesConfig.Deployment memory d = deployer.run();
        assertLe(d.coreImplementation.code.length, 24_576);
        KlerosCore core = KlerosCore(payable(d.core));
        assertTrue(core.paused());
        assertTrue(core.arbitrableWhitelistEnabled());
        assertEq(core.pendingOwner(), c.dao);
        assertEq(core.owner(), c.deployer);

        _accept(c, d);
        assertEq(IdentityRegistry(d.identityRegistry).owner(), c.dao);
        assertEq(d.optimisticIdentityRegistry, address(0));
        DisputesDaoFixture(c.dao).execute(d.core, abi.encodeCall(KlerosCore.unpause, ()));

        address[] memory accounts = new address[](1);
        accounts[0] = address(this);
        DisputesDaoFixture(c.dao)
            .execute(d.identityRegistry, abi.encodeCall(IdentityRegistry.verifyIdentity, (address(this), accounts)));
        MockMiniMeHoney honey = MockMiniMeHoney(c.honey);
        honey.mint(address(this), c.human.minStake);
        assertTrue(honey.approve(d.core, c.human.minStake));
        core.setStake(1, c.human.minStake);
        assertTrue(SortitionModule(d.sortition).stakingStarted());
        _switchAgreement(c, d);
        assertEq(IDisputesAgreementSettings(c.agreement.app).getCurrentSettingId(), 1);
        core.setStake(1, 0);
        assertEq(honey.balanceOf(address(this)), c.human.minStake);
    }

    function testOptionalIdentityWiringAndFeeBounds() public {
        _installFixtures();
        vm.writeFile(VARIANT, vm.readFile(CONFIG));
        vm.writeJson("true", VARIANT, ".identity.useOptimisticIdentityRegistry");
        vm.writeJson("1", VARIANT, ".identity.challengeBond");
        DeployDisputes deployer = new DeployDisputes();
        vm.expectRevert(abi.encodeWithSelector(DisputesConfig.InvalidConfig.selector, "round-zero fee exceeds bond"));
        deployer.deploy(VARIANT);
        vm.writeJson(vm.toString(uint256(10 ether)), VARIANT, ".identity.challengeBond");
        DisputesConfig.Config memory c = deployer.readConfig(VARIANT);
        DisputesConfig.Deployment memory d = deployer.deploy(VARIANT);
        assertGt(d.optimisticIdentityRegistry.code.length, 0);
        assertEq(vm.getNonce(c.deployer), deployer.expectedDeployNonce(true));
        _accept(c, d);
        vm.removeFile(VARIANT);
    }

    function _accept(DisputesConfig.Config memory c, DisputesConfig.Deployment memory d) private {
        DisputesDaoFixture dao = DisputesDaoFixture(c.dao);
        address[8] memory owned = [
            d.core,
            d.sortition,
            d.disputeKit,
            d.ratesConverter,
            d.stakeRegistry,
            d.executor,
            d.optimisticAdapter,
            d.contentManager
        ];
        for (uint256 i; i < owned.length; ++i) {
            dao.execute(owned[i], abi.encodeWithSignature("acceptOwnership()"));
        }
        dao.execute(c.rng, abi.encodeCall(IDisputesRandomnessGovernance.changeConsumer, (d.sortition)));
    }

    function _switchAgreement(DisputesConfig.Config memory c, DisputesConfig.Deployment memory d) private {
        DisputesDaoFixture(c.dao)
            .execute(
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
        vm.etch(vm.parseJsonAddress(json, ".rng"), address(new DisputesRngFixture(dao)).code);
        address prior = vm.parseJsonAddress(json, ".agreement.previousArbitrator");
        vm.etch(vm.parseJsonAddress(json, ".agreement.app"), address(new DisputesAgreementFixture(dao, prior)).code);
        bytes memory tokenCode = address(new MockMiniMeHoney("Synthetic Honey", "HNY")).code;
        address honey = vm.parseJsonAddress(json, ".honey");
        vm.etch(honey, tokenCode);
        MockMiniMeHoney(honey).enableTransfers(true);
        vm.etch(vm.parseJsonAddress(json, ".wrappedNative"), tokenCode);
    }
}
