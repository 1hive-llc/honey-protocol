# Agreement integration with Kleros

[`KlerosAgreementAdapter.sol`](../src/optimistic/KlerosAgreementAdapter.sol) implements
the existing Agreement arbitrator interface. Optimistic execution uses its own adapter.

## Configuration and funds

The constructor binds a single Agreement, Core, Honey token and court/dispute-kit
`extraData`. The configured token must match Core's staking token at construction and
dispute creation. The bindings are immutable. Review the bound implementations and any
proxy upgrade authority before proposing an Agreement setting.

`getDisputeFees()` returns the adapter as spender and recipient, Honey as fee token
and Core's current ERC-20 arbitration quote. Agreement escrows the challenger fee
separately. It approves the adapter to pull the submitter fee and send it to Core
when Agreement opens the dispute. The adapter has no shared fee pool or withdrawal
authority. `getSubscriptionFees(address)` returns a zero cashier and zero fees. Set
the Agreement's optional app-fees flag to false for this integration.

## Disputes and resolution

Agreement indexes challenges by a single arbitrator ID. Each adapter generates a
namespace-qualified ID using `keccak256(abi.encode(adapterAddress, coreDisputeId))`.
The creation event and reverse mapping link it to the Core ID. Keep these IDs as
bigints or decimal strings across API and indexer boundaries.

Agreement can submit evidence for a known unfinished dispute. Track the evidence
event under the adapter ID and use the creation event to associate it with Core.
Core controls the evidence period. The adapter reverts on direct
`closeEvidencePeriod` calls, and the pinned Agreement handles that failure in its
low-level early-close attempt.

Only Core can deliver the final callback. Unknown disputes, repeat callbacks and
choices above 2 revert.

| Core choice | Agreement outcome |
| --- | --- |
| 0, refuse or tie | 2, void |
| 1, challenger | 3, reject action |
| 2, submitter | 4, accept action |

Once Core delivers a ruling, the adapter records `agreementRuling`, sets `finalised = true`,
emits `RulingReceived`, and then makes a best-effort call to `agreement.resolve(adapterDisputeId)`
forwarding `gasleft() - AUTO_RESOLVE_GAS_RESERVE` (`50_000` gas reserved). Reserving gas ensures
emitting `AgreementAutoResolveFailed` and returning to `KlerosCore.executeRuling()` succeed even
if `agreement.resolve()` runs out of gas inside its subcall. If auto-resolve succeeds, the adapter
emits `AgreementAutoResolved(disputeId, coreId)` and the disputable application settles in the
same transaction. If `agreement.resolve` reverts, panics, or exhausts its forwarded gas — or if
remaining gas at that point is at or below `AUTO_RESOLVE_GAS_RESERVE` (skipping auto-resolve with
empty `reason`) — the adapter emits `AgreementAutoResolveFailed(disputeId, coreId, reason)` and
keeps the ruling finalised so anyone can call `agreement.resolve(adapterDisputeId)` manually later.
Callers still must supply enough gas to execute `KlerosCore.executeRuling()`, record finality, emit
`RulingReceived`, and cover `AUTO_RESOLVE_GAS_RESERVE`. Calling `rule(adapterDisputeId)` returns
the address subject and finalised ruling. The disputable application controls the resulting
proposal and execution.

## Local proof and deployment review

The fixture builder uses Agreement source pinned to
[`faf3df6d`](https://github.com/1Hive/agreement-app/tree/faf3df6d23845deeab515a02c7517743c620bbed).
Unit tests cover fees, namespaced IDs, callback authorization, evidence boundaries
and ruling mapping. [HoneyAppeals](../test/HoneyAppeals.t.sol) tests a full appeal
with Core, the Classic dispute kit and a synthetic Agreement harness.

The optional [Agreement integration suite](../test/AgreementIntegration.t.sol)
runs the pinned Agreement with Aragon Kernel and ACL proxies, StakingFactory and
Staking, a synthetic disputable application, and local Core and Classic contracts.
It checks escrow, collateral and payouts for all three outcomes, plus ACL enforcement
and the need to sign a new setting. Build its ignored artefacts using the
[fixture instructions](../test/fixtures/agreement/README.md).

For a setting change, verify the specific Agreement proxy and ACL, the collateral
and arbitration-token bindings, outstanding obligations and the disputable
application's callbacks. Review the ABI and deployed bytecode used by the signer,
and verify that evidence and ruling labels appear correctly through the indexer.
