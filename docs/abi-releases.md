# ABI releases

The SDK, app and subgraph can pin the same Git commit and release directory under `abi/`.
Each contract file contains the compiler ABI and the function signatures with their
four-byte selectors. `manifest.json` maps contracts to source files and the effective
compiler version and settings recorded by Forge. `SHA256SUMS` covers the manifest and
each contract file. Releases include the first-party ABIs with callable or observable
entries and the vendored Disputes components used by the SDK and deployment checks.

To verify the current release after installing the dependencies, run:

```sh
npm run abi:check
(cd abi/v0.3.0 && sha256sum -c SHA256SUMS)
```

To prepare a new release, bump the version in `package.json` and its lockfile and run
`npm run abi:export`. Commit the new directory alongside the corresponding source.
Keep earlier release directories intact. Consumers should record both the full Git
revision and the ABI release version.

## Upgrade to v0.3.0

Pin the new ABI and deployment addresses together. Historical `v0.1.0` and `v0.2.0`
releases remain available for the contracts they described.

| Contract surface | Consumer change |
| --- | --- |
| `IStakeRegistry`, `StakeRegistry` | Added `depositAndAllocate(address account, bytes32 context, bytes32 lockId, uint256 amount)`. Callable only by the active `contextManager[context]`; pulls tokens from `msg.sender`, credits and locks directly into `context`/`lockId` for `account`, and does not touch `managerAllowance` or `account`'s existing withdrawable balance. |
| `OptimisticIdentityRegistry` | Inherits `IApproveAndCallFallBack` and `ReentrancyGuard`. Keeps `applyForVerification(bytes32)` backwards-compatible (now `nonReentrant`). Added `depositAndApply(bytes32 evidenceHash)` for single-call ERC-20 deposit + application and `receiveApproval(address from, uint256 amount, address token, bytes data)` for single-transaction MiniMe `approveAndCall` (requires exact `applicationBond` and 32-byte ABI-encoded `bytes32` `evidenceHash`). Added errors `InvalidToken`, `InvalidAmount`, `InvalidEvidenceData`, and `TransferFailed`, and now exposes inherited errors `ReentrancyGuardReentrantCall`, `SafeERC20CallFailed`, and `SafeERC20OperationFailed`. |
| `KlerosAgreementAdapter` | Added `AUTO_RESOLVE_GAS_RESERVE` (`50_000`). Inside `rule(uint256 coreId, uint256 ruling)`, strictly after recording `agreementRuling`, setting `finalised = true`, and emitting `RulingReceived`, forwards `gasleft() - AUTO_RESOLVE_GAS_RESERVE` to a best-effort `try IAgreementResolvable(agreement).resolve(id)` call (or skips it if `gasleft() <= AUTO_RESOLVE_GAS_RESERVE`). Emits `AgreementAutoResolved(disputeId, coreId)` on success or `AgreementAutoResolveFailed(disputeId, coreId, reason)` on failure/skip while preserving finality so manual `resolve(disputeId)` still works. |

## Upgrade to v0.2.0

Pin the new ABI and deployment addresses together. Historical v0.1.0 remains
available for the contracts it described.

| Contract surface | Consumer change |
| --- | --- |
| `IdentityDelegationRegistry` | Constructor now takes the selected identity registry and sortition module. `setDelegate(wallet, true)` creates a proposal. The wallet calls `acceptDelegation(root)` before `DelegateSet` reflects an active delegation. Decode invalid delegation addresses with `InvalidDelegate` in place of `ZeroAddress`. |
| `StakeRegistry` | Replace `managers(address)` with `contextManager(bytes32)` or `depositors(address)`. Replace `setManager(address,bool)` with `setManager(bytes32,address)` and use `activateManager(bytes32)` for scheduled changes. The `ManagerSet` event is now `ManagerSet(bytes32,address)`. Members must call `approveManager` before using a manager to allocate deposited stake. Replaced managers retain settlement authority for their existing locks. `depositFor` pulls the tokens from the authorized caller. |
| `ContentChallengeManager` | Replace `challengeByLocalDispute(uint256)` with `challengeByLocalDispute(address,uint256)`. Read `challengeArbitrator` and `settlements` for per-case terms. Index escrow deposits and `ContributionClaimed`, and call `claimContribution` after a terminal outcome. `feeSpent` is recorded at claim time. |
| `KlerosOptimisticArbitratorAdapter` | Extra data, fee token and delay are fixed at deployment. `setAutomationCourtExtraData`, `setFeeToken`, `setOpenRulingFinalityDelay` and `withdrawFeeToken` were removed. Only configured requesters open cases, and only the opening requester submits evidence through the adapter. `createDispute(uint8,bytes,address,uint256)` replaces the two-argument form. Approve fees from the named payer and use `ArbitrationFeePaid` and `arbitrationFeePaid` to read the charge. Fee-limit failures use `FeeLimitExceeded` in place of the old `FeeFundingTooLow` check. The adapter has no shared arbitration fund. |
| `OptimisticExecutor`, `OptimisticIdentityRegistry` | `disputeAction`, `defendApplication` and `defendMember` each take a maximum fee and return the dispute ID on success. `challengeApplication` returns no ID and its `ApplicationChallenged` event drops the dispute ID. Track `ApplicationDisputeOpened` after defense. Use the neutral terminal state or cancellation event for a no-decision ruling. |
| `HoneyApproveAndCallAdapter` | Constructor also takes the fixed manager. Open and fund payloads no longer carry a manager address. Open includes a signed maximum lock and the fund amount caps its allocation. Guide members through the separate `StakeRegistry.approveManager` call before the first open or fund intent. Follow the [signed payload decoder](content-challenge-deployment.md#signed-approve-and-call-data). |
| Ownership | `transferOwnership` or `changeOwner` nominates a contract as pending owner. Call `acceptOwnership` from that address and index the completed ownership event separately from the nomination. |
| Test-only contracts | `HoneyCourtMVP`, `StakeWeightStrategy` and the scaffold's `IStakeWeightStrategy` are absent from v0.2.0. Use `HoneyStakeWeightStrategy` for production sortition. |

The executor requires the exact scheduled call value with `execute(actionId)`.
Targets may return native currency during execution. The executor returns the
remainder to the caller of `execute`, which must accept the refund. The
executor and optimistic identity registry use `ArbitrationFeeExceedsBonds`
while execution or identity application finalization waits for an affordable quote.
The quote at challenge opening determines whether a default closes neutrally. Optimistic identities now report `Exiting` as the new final
enum value while they remain challengeable. The original status values retain
their numbering. Sortition exposes `evictIneligibleStake(account, policyId)`
for permissionless withdrawal of unlocked stake from an ineligible position.

## SDK compatibility

The separate comparison package uses the SDK's declared Kleros ABI export at its pinned
tag. With access to that repository, install the comparison dependency and check the
current build against it:

```sh
npm ci --prefix scripts/sdk-abi-check --ignore-scripts
npm run abi:check
npm run abi:check-sdk
```

The SDK intentionally selects a subset of contract functions. The check compares
each SDK function's canonical input signature, mutability and return layout, including
named fields of returned tuples. Top-level argument labels are descriptive. Public CI
checks the ABI release against the compiler and the SDK comparison runs separately.
