# Disputes cutover for 1Hive Decision Voting

## Vote text

Accept the staged Disputes deployment under Decision Voting ownership and use it
for new Agreement actions. The existing Agreement settings and case records stay
available so actions opened under Celeste can finish there. Keep the Conviction
Voting and Decision Voting rules, collateral requirements, app links and ACL grants
in place.

**Handover and Keeper enrollment (vote 1)**

1. Accept ownership of the Disputes core proxy.
2. Accept ownership of the sortition proxy.
3. Accept ownership of the Classic dispute kit proxy.
4. Accept ownership of the Honey fee converter.
5. Accept ownership of StakeRegistry.
6. Accept ownership of the optimistic executor.
7. Accept ownership of the optimistic arbitrator adapter.
8. Accept ownership of the content challenge manager.
9. Authorize the new sortition proxy as the consumer of the DAO-owned randomness provider.
10. Enroll the approved Keeper addresses listed alongside the payload. Link each
    address to its own identity. Staking stays paused during this vote.

Decision Voting gains authority to upgrade the core, sortition and Classic kit,
pause staking or arbitration, and make arbitrary owner calls from the core and
kit, including calls that move Honey they hold. It can change the guardian,
supported fee tokens and rates, Disputes parameters and allowlists, the
sortition randomness provider and stake limits, and the weighting strategy
until staking starts. It can manage StakeRegistry managers and depositors,
executor agreements, adapter requesters and content challenge settings. Existing case and lock rules still apply.
The DAO-managed identity registry is deployed under Decision Voting ownership,
which controls enrollment and revocation.

**Enable staking (vote 2)**

1. Enable staking in Disputes.

**Switch the Agreement (vote 3)**

1. Require the approved minimum number of eligible Keepers and amount of
   eligible stake at execution.
2. Create an Agreement setting that uses the new Disputes adapter for future
   actions. Retain the Community Covenant title and content and keep the cashier disabled.

Members must re-sign the Agreement before opening new proposals or decisions
after the switch.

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
access to those inputs, the readiness policy and the attestation output. Use the [public manifest](../../docs/gnosis-honey-v1.md)
for the legacy addresses.

| Key | Contract |
| --- | --- |
| `acl` | Aragon ACL |
| `convictionVoting` | Conviction Voting |
| `decisionVoting` | Decision Voting |
| `kernel` | DAO Kernel |

`CUTOVER_READINESS_CONFIG` names the JSON policy approved with the vote. Set
`keepers` to the approved staking addresses, `minimumKeepers` to a positive
count of distinct eligible identities, and `minimumStake` to the minimum
eligible HNY stake in base units as a decimal string. The guard counts only
currently eligible, still identity-bound stake in policies 1 and 2. For an
identity with multiple wallets, it counts the first qualifying listed wallet
and counts its identity once. Set thresholds for the expected workload across
both policies. Vote 1 enrolls this list through the DAO-managed identity
registry. Use that registry for the cutover.

Run the history attestation and deployment checker immediately before submitting
each vote and again before executing it. Use an explicit finalized block for
the attestation and record its number and hash. Run the checker on real state
again after vote 1 and before building vote 2. The DAO now owns the stack and
staking is still paused.

The reviewer runs the deployment dry-run from the reviewed checkout and
approved config, using the exact build profile at the recorded pre-deployment
block. Archive the Forge `dry-run` manifest before deployment. The reviewer
runs the scanner themselves. It re-runs that simulation, derives CREATE
addresses from the deployer and nonces, and compares transaction contents and
addresses with both the reviewer's manifest and the completed receipts. The
pre-deployment block must precede the first deployer transaction.

```sh
forge script script/DeployDisputes.s.sol:DeployDisputes --rpc-url "$RPC_URL" \
  --sender "$DEPLOYER" --fork-block-number "$PRE_DEPLOY_BLOCK"
node script/cutover/attest-deployment.mjs "$DISPUTES_CONFIG" "$DISPUTES_ADDRESSES" \
  "$CUTOVER_READINESS_CONFIG" "$TRUSTED_DRY_RUN" "$DEPLOY_BROADCAST" \
  "$PRE_DEPLOY_BLOCK" "$ATTESTED_BLOCK" > "$CUTOVER_ATTESTATION"
DISPUTES_CHECK_MODE="$CHECK_MODE" forge script script/CheckDisputes.s.sol:CheckDisputes \
  --rpc-url "$RPC_URL" --fork-block-number "$ATTESTED_BLOCK"
CUTOVER_PHASE="$PHASE" forge script script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover \
  --rpc-url "$RPC_URL" --fork-block-number "$ATTESTED_BLOCK"
```

Use `pre-handover` before vote 1, `pre-cutover` after vote 1 and before vote 2,
and
`before-agreement-switch` after Keepers stake. The builder binds the passing
attestation to the exact pinned build block, its hash, the addresses and
readiness policy. It checks a Keccak-256 digest of the attestation fields.
Keep the report with the reviewer's inputs. The digest checks file consistency.
Compare the printed targets,
calldata and hash with the published vote before execution. Resolve any
difference or failed check before proceeding.

The attestation accepts only the reviewed deployer transactions and verifies
each stack creation against its receipt. It scans stack events and Honey
transfers and allowances touching the stack through the supplied block. It
permits the staged handover and self-linked enrollments in vote 1, then
activation and ordinary stake movements. It matches individual Core transfers
to each Keeper's stake change or a documented payout. Incoming gifts, member
delegation, executor actions, content challenges and ordinary deposits are
compatible with the scan. Temporary approvals must match the corresponding
deposit or arbitration payment. Source
publication, the trusted simulation, the RPC data, and governance custody of
the config and passing record remain part of the provenance check. The randomness provider and legacy
apps are pre-existing inputs. The builder verifies the Kernel, ACL, existing
Decision Voting permission, disputable app links and the incumbent setting.
Compare the legacy inputs with the public manifest.

Simulate the handover locally with staking paused. After the real handover,
run the history attestation and checker before submitting `enable-staking`.
Retire the deployer key once ownership transfers.

The reviewer runs the scan again using a second independent public Gnosis RPC
with `DISPUTES_ATTEST_RPC` set to its URL and the same pinned inputs. Compare
the finalized block hash, receipts, logs and reports. Resolve any disagreement
before building the vote. The [deployment limitations](../../docs/deployment.md#known-limitations-and-trust-assumptions)
describe the remaining RPC trust.

Build `switch-agreement` once the approved Keepers meet the thresholds. Its
first on-chain action checks readiness again, including if a third party
executes the vote. The builder reads the incumbent cashier. If one is active,
a separate governance decision is required because the new adapter has no
cashier service. The execution-time guard covers Keeper readiness. The
attestation and checker cover the reviewed block, so repeat them as close to
execution as possible. Run the [post-cutover checker](../../docs/deployment.md#read-only-check)
after the switch and repeat the holdings inventory before moving legacy funds.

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
and uses the same PublicNode endpoint upstream. It runs the actual deploy
script on the loopback chain, scans its receipts and loads the passing
attestation into Forge. The test executes all three votes through the real
Decision Voting app on the fork. It stakes real Honey, checks the guard
rejects execution when stake is withdrawn, and exercises a new Agreement
dispute through ruling zero. Standalone Anvil tests also scan and check
real staged deployments after handover and staking.

Use the public [wrapped xDAI documentation](https://docs.gnosischain.com/about/tokens/xdai/)
for the wrapped native token address. The logged addresses, test actors and
script hash are rehearsal artifacts. Use the separately staged production
deployment outputs to generate the vote payload.
