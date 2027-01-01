// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {KlerosAgreementAdapter, IKlerosAgreementCore} from "../src/optimistic/KlerosAgreementAdapter.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {IERC20} from "../src/token/IERC20.sol";

contract AgreementCoreStub {
    address public pinakion;
    uint256 public nextId;

    constructor(address token) {
        pinakion = token;
    }

    function arbitrationCost(bytes calldata, IERC20) external pure returns (uint256) {
        return 10 ether;
    }

    function createDispute(uint256, bytes calldata, IERC20 token, uint256 amount) external returns (uint256) {
        require(token.transferFrom(msg.sender, address(this), amount));
        return nextId++;
    }

    function deliver(KlerosAgreementAdapter adapter, uint256 id, uint256 ruling) external {
        adapter.rule(id, ruling);
    }
}

contract ResolvingAgreementStub {
    enum Mode {
        Succeed,
        RevertCustom,
        Panic,
        OutOfGas,
        TryReenter
    }

    KlerosAgreementAdapter public adapter;
    AgreementCoreStub public core;
    Mode public mode;
    uint256 public resolvedCount;
    uint256 public resolveAttempts;
    uint256 public lastDisputeId;
    uint256 public observedRuling;
    address public observedSubject;
    bool public reentryReverted;

    error CustomBoom();
    error AlreadyResolved();

    function configure(KlerosAgreementAdapter adapter_, AgreementCoreStub core_) external {
        adapter = adapter_;
        core = core_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function create(uint256 choices, bytes calldata context) external returns (uint256) {
        return adapter.createDispute(choices, context);
    }

    function resolve(uint256 disputeId) external {
        resolveAttempts++;
        if (mode == Mode.RevertCustom) revert CustomBoom();
        if (mode == Mode.Panic) assert(false);
        if (mode == Mode.OutOfGas) {
            uint256[] memory sink = new uint256[](100_000);
            for (uint256 i; i < sink.length; ++i) {
                sink[i] = i;
            }
            return;
        }
        if (mode == Mode.TryReenter) {
            (bool ok,) = address(adapter).call(abi.encodeWithSignature("rule(uint256,uint256)", uint256(0), uint256(1)));
            reentryReverted = !ok;
        }
        if (resolvedCount > 0) revert AlreadyResolved();
        (observedSubject, observedRuling) = adapter.rule(disputeId);
        resolvedCount++;
        lastDisputeId = disputeId;
    }
}

contract KlerosAgreementAdapterTest is Test {
    MockERC20 honey;
    AgreementCoreStub core;
    KlerosAgreementAdapter adapter;

    function setUp() public {
        honey = new MockERC20("Honey", "HNY");
        core = new AgreementCoreStub(address(honey));
        adapter = new KlerosAgreementAdapter(IKlerosAgreementCore(address(core)), honey, address(this), hex"01");
        honey.mint(address(this), 100 ether);
        honey.approve(address(adapter), 100 ether);
    }

    function testPullsQuotedHoneyAndNamespacesIds() public {
        (address recipient, IERC20 token, uint256 cost) = adapter.getDisputeFees();
        assertEq(recipient, address(adapter));
        assertEq(address(token), address(honey));
        assertEq(cost, 10 ether);
        uint256 id = adapter.createDispute(2, "context");
        assertEq(id, uint256(keccak256(abi.encode(address(adapter), uint256(0)))));
        assertEq(honey.balanceOf(address(core)), cost);
        assertEq(honey.balanceOf(address(adapter)), 0);
        assertEq(honey.allowance(address(adapter), address(core)), 0);
        assertTrue(adapter.createDispute(2, "second") != id);
    }

    function testFuzzMapsOnlyFinalNativeRulings(uint8 choice) public {
        choice = uint8(bound(choice, 0, 2));
        uint256 id = adapter.createDispute(2, "context");
        vm.expectRevert(KlerosAgreementAdapter.NotFinal.selector);
        adapter.rule(id);
        core.deliver(adapter, 0, choice);
        (address subject, uint256 ruling) = adapter.rule(id);
        assertEq(subject, address(this));
        assertEq(ruling, uint256(choice) + 2);
        vm.expectRevert(KlerosAgreementAdapter.AlreadyFinal.selector);
        core.deliver(adapter, 0, choice);
    }

    function testRejectsUnknownForgedAndInvalidCallbacks() public {
        uint256 id = adapter.createDispute(2, "context");
        vm.expectRevert(KlerosAgreementAdapter.CoreOnly.selector);
        adapter.rule(0, 1);
        vm.expectRevert(KlerosAgreementAdapter.UnknownDispute.selector);
        core.deliver(adapter, 999, 1);
        vm.expectRevert(KlerosAgreementAdapter.InvalidRuling.selector);
        core.deliver(adapter, 0, 3);
        vm.expectRevert(KlerosAgreementAdapter.NotFinal.selector);
        adapter.rule(id);
    }

    function testOnlyAgreementCanCreateOrAttributeEvidence() public {
        uint256 id = adapter.createDispute(2, "context");
        vm.startPrank(address(123));
        vm.expectRevert(KlerosAgreementAdapter.AgreementOnly.selector);
        adapter.createDispute(2, "context");
        vm.expectRevert(KlerosAgreementAdapter.AgreementOnly.selector);
        adapter.submitEvidence(id, address(this), "forged");
        vm.stopPrank();
        adapter.submitEvidence(id, address(123), "legitimate forwarding");
        vm.expectRevert(KlerosAgreementAdapter.EarlyEvidenceCloseUnsupported.selector);
        adapter.closeEvidencePeriod(id);
    }

    function testInsufficientAllowanceAndUnsupportedChoicesDoNotConsumeFunds() public {
        honey.approve(address(adapter), 0);
        vm.expectRevert();
        adapter.createDispute(2, "context");
        assertEq(honey.balanceOf(address(core)), 0);
        vm.expectRevert(KlerosAgreementAdapter.UnsupportedChoices.selector);
        adapter.createDispute(3, "context");
    }

    function _newResolvingAdapter()
        internal
        returns (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId)
    {
        resolving = new ResolvingAgreementStub();
        resolvingAdapter =
            new KlerosAgreementAdapter(IKlerosAgreementCore(address(core)), honey, address(resolving), hex"01");
        resolving.configure(resolvingAdapter, core);
        honey.mint(address(resolving), 20 ether);
        vm.prank(address(resolving));
        honey.approve(address(resolvingAdapter), 20 ether);
        disputeId = resolving.create(2, "auto-resolve");
    }

    function testAutoResolvesAgreementAndBlocksReentry() public {
        (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId) =
            _newResolvingAdapter();
        resolving.setMode(ResolvingAgreementStub.Mode.TryReenter);

        vm.expectEmit(true, true, false, false, address(resolvingAdapter));
        emit KlerosAgreementAdapter.AgreementAutoResolved(disputeId, 0);
        core.deliver(resolvingAdapter, 0, 2);

        assertEq(resolving.resolvedCount(), 1);
        assertEq(resolving.lastDisputeId(), disputeId);
        assertEq(resolving.observedSubject(), address(resolving));
        assertEq(resolving.observedRuling(), 4);
        assertTrue(resolving.reentryReverted());
        vm.prank(address(resolving));
        (address subject, uint256 ruling) = resolvingAdapter.rule(disputeId);
        assertEq(subject, address(resolving));
        assertEq(ruling, 4);
    }

    function _assertManualRetrySettlesOnce(
        ResolvingAgreementStub resolving,
        KlerosAgreementAdapter resolvingAdapter,
        uint256 disputeId,
        uint256 expectedRuling
    ) internal {
        assertEq(resolving.resolvedCount(), 0);
        vm.prank(address(resolving));
        (address subject, uint256 ruling) = resolvingAdapter.rule(disputeId);
        assertEq(subject, address(resolving));
        assertEq(ruling, expectedRuling);

        resolving.setMode(ResolvingAgreementStub.Mode.Succeed);
        resolving.resolve(disputeId);
        assertEq(resolving.resolvedCount(), 1);
        assertEq(resolving.lastDisputeId(), disputeId);
        assertEq(resolving.observedSubject(), address(resolving));
        assertEq(resolving.observedRuling(), expectedRuling);

        vm.expectRevert(ResolvingAgreementStub.AlreadyResolved.selector);
        resolving.resolve(disputeId);
    }

    function testAutoResolveRevertFallsBackWithoutBlockingFinality() public {
        (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId) =
            _newResolvingAdapter();
        resolving.setMode(ResolvingAgreementStub.Mode.RevertCustom);

        vm.expectEmit(true, true, false, true, address(resolvingAdapter));
        emit KlerosAgreementAdapter.AgreementAutoResolveFailed(
            disputeId, 0, abi.encodeWithSelector(ResolvingAgreementStub.CustomBoom.selector)
        );
        core.deliver(resolvingAdapter, 0, 1);

        _assertManualRetrySettlesOnce(resolving, resolvingAdapter, disputeId, 3);
    }

    function testAutoResolvePanicFallsBackWithoutBlockingFinality() public {
        (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId) =
            _newResolvingAdapter();
        resolving.setMode(ResolvingAgreementStub.Mode.Panic);

        vm.expectEmit(true, true, false, true, address(resolvingAdapter));
        emit KlerosAgreementAdapter.AgreementAutoResolveFailed(
            disputeId, 0, abi.encodeWithSignature("Panic(uint256)", 0x01)
        );
        core.deliver(resolvingAdapter, 0, 0);

        _assertManualRetrySettlesOnce(resolving, resolvingAdapter, disputeId, 2);
    }

    function testAutoResolveOutOfGasFallsBackUnderTightGasWithReserve() public {
        (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId) =
            _newResolvingAdapter();
        resolving.setMode(ResolvingAgreementStub.Mode.OutOfGas);

        vm.expectEmit(true, true, false, true, address(resolvingAdapter));
        emit KlerosAgreementAdapter.AgreementAutoResolveFailed(disputeId, 0, "");
        // Bare 63/64 forwarding leaves ~2.8k gas at 180k total; AUTO_RESOLVE_GAS_RESERVE protects finality.
        core.deliver{gas: 180_000}(resolvingAdapter, 0, 2);

        _assertManualRetrySettlesOnce(resolving, resolvingAdapter, disputeId, 4);
    }

    function testAutoResolveSkipsWhenGasAtOrBelowReserve() public {
        (ResolvingAgreementStub resolving, KlerosAgreementAdapter resolvingAdapter, uint256 disputeId) =
            _newResolvingAdapter();
        // Record baseline: even in Succeed mode, if remaining gas <= AUTO_RESOLVE_GAS_RESERVE, resolve() is skipped.
        vm.expectEmit(true, true, false, true, address(resolvingAdapter));
        emit KlerosAgreementAdapter.AgreementAutoResolveFailed(disputeId, 0, "");
        core.deliver{gas: 70_000}(resolvingAdapter, 0, 2);

        assertEq(resolving.resolveAttempts(), 0);
        _assertManualRetrySettlesOnce(resolving, resolvingAdapter, disputeId, 4);
        assertEq(resolving.resolveAttempts(), 1);
    }
}
