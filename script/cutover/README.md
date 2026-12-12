# Disputes cutover for 1Hive Decision Voting

## Vote text

Accept the staged Disputes deployment under Decision Voting ownership and use it
for new Agreement actions. The existing Agreement settings and case records stay
available so actions opened under Celeste can finish there. Keep the Conviction
Voting and Decision Voting rules, collateral requirements, app links and ACL grants
in place.

**Handover vote**

1. Accept ownership of the Disputes core proxy.
2. Accept ownership of the sortition proxy.
3. Accept ownership of the Classic dispute kit proxy.
4. Accept ownership of the Honey fee converter.
5. Accept ownership of StakeRegistry.
6. Accept ownership of the optimistic executor.
7. Accept ownership of the optimistic arbitrator adapter.
8. Accept ownership of the content challenge manager.
9. Authorize the new sortition proxy as the consumer of the DAO-owned randomness provider.

The DAO-managed identity registry is deployed under DAO ownership.

**Enable-staking vote**

1. Enable staking in Disputes.

**Agreement switch vote**

1. Create an Agreement setting that uses the new Disputes adapter for future
   actions. Retain the Community Covenant title and content and keep the cashier disabled.

Use the builder's target addresses, calldata and EVMScript hash alongside this
text. Confirm the final deployment receipts and identity enrollment plan before
publishing the vote. Keep legacy funding and operations available while open
actions, disputes and payout claims remain.

## Build and review

First stage the stack using the [deployment guide](../../docs/deployment.md).
Use the existing Decision Voting app as both `dao` and `guardian`. Supply a fresh
DAO-owned randomness provider whose consumer is zero. Set the Agreement's
`previousSettingId`, `previousArbitrator`, title and content to the values in
its current setting. The new addresses come from the staged deployment JSON.

Set `DISPUTES_CONFIG` and `DISPUTES_ADDRESSES` to the deployment inputs and
`CUTOVER_LEGACY_CONFIG` to a JSON object with the keys below. Give Forge read-only
permission for those exact JSON files. Use the [public manifest](../../docs/gnosis-honey-v1.md)
for the legacy addresses.

| Key | Contract |
| --- | --- |
| `acl` | Aragon ACL |
| `convictionVoting` | Conviction Voting |
| `decisionVoting` | Decision Voting |
| `kernel` | DAO Kernel |

```sh
CUTOVER_PHASE=handover forge script script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover --rpc-url "$RPC_URL"
```

The builder reads the Kernel and ACL, verifies Decision Voting already manages
and holds the Agreement setting permission, and checks both disputable app
links. It also checks the staged ownership nominations, core pause, weighting
and adapter bindings. It prints the CallsScript bytes without submitting them.
The CallsScript calls the existing Agreement proxy and the new standalone
Disputes contracts. Each action must succeed for the vote execution to complete.

Run the pre-cutover deployment checker against a local simulation of the
handover with core staking still paused. After acceptance, generate the
`enable-staking` payload using the same builder. For the DAO-managed identity
registry, enroll approved Keepers through a separately authorized DAO action.

Confirm that approved Keepers have staked and can handle the expected workload
before generating the `switch-agreement` payload. The builder checks for
positive total stake and frozen weighting at generation time. Recheck readiness
before executing the vote because stake and other configuration can change.
After the switch, run the [post-cutover deployment checker](../../docs/deployment.md#read-only-check).
Run the holdings inventory again before any decision to retire Celeste or move
legacy funds.

## Holdings and rehearsal

```sh
node script/cutover/legacy-holdings.mjs "$FINALIZED_BLOCK" > "$HOLDINGS_REPORT"
bash script/cutover/rehearse-gnosis.sh "$FINALIZED_BLOCK" "$WRAPPED_XDAI" "$REHEARSAL_LOG_DIRECTORY"
```

The holdings script defaults to the finalized block when the optional block
argument is omitted. It uses PublicNode read calls in spaced batches. Its custody
scope includes the pinned 1Hive token list for the Common Pool and Celeste
Treasury and observed protocol tokens for related contracts. ERC20 custody and
collateral or fee records are separate measurements and can overlap.

The rehearsal starts a loopback-only Anvil fork with zero generated accounts
and uses the same PublicNode endpoint upstream. The rehearsal executes all three
votes through the real Decision Voting app and its registered CallsScript on
forked state. It checks the paused handover and switches Agreement only after
a Keeper stakes. Run the rehearsal separately from the synthetic deployment
tests because they share the repository's configured Disputes test scratch
file. Transfers from the Common Pool, the vote
using its voting power and the lab-only Keeper registration happen on the fork.
Use the public [wrapped xDAI documentation](https://docs.gnosischain.com/about/tokens/xdai/)
for the wrapped native token address. The logged addresses, test actors and
script hash are rehearsal artifacts. Use the separately staged production
deployment outputs to generate the vote payload.
