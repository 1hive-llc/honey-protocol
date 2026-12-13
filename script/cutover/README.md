# Disputes cutover for 1Hive Decision Voting

## Vote text

Configure the DAO-owned Disputes deployment and use it for new Agreement actions.
Every Disputes contract is deployed with Decision Voting as its owner from creation,
with no pending owner and no deployer authority. The existing Agreement settings and
case records stay available so actions opened under Celeste can finish there. Keep
the Conviction Voting and Decision Voting rules, collateral requirements, app links
and ACL grants in place.

**Configure Disputes and enroll Keepers (vote 1)**

1. Install the identity stake weighting strategy in sortition.
2. Set eligibility and parameters for Human Disputes (policy 1).
3. Create Automation Disputes (policy 2) under Human Disputes.
4. Set Honey as the Disputes staking token and accepted fee token.
5. Allowlist the optimistic arbitrator adapter and Agreement adapter in Disputes core.
6. Create the optimistic executor agreement.
7. Authorize the Honey approve-and-call adapter in ContentChallengeManager and StakeRegistry.
8. Authorize ContentChallengeManager on StakeRegistry.
9. Authorize ContentChallengeManager and OptimisticExecutor on the optimistic arbitrator adapter.
10. Authorize the sortition proxy as the consumer of the DAO-owned randomness provider.
11. Enroll the approved Keeper addresses listed alongside the payload. Link each
    address to its own identity. Staking stays paused during this vote.

Decision Voting holds authority from creation to upgrade the core, sortition and
Classic kit, pause staking or arbitration, and make arbitrary owner calls from the
core and kit, including calls that move Honey they hold. It can change the guardian,
supported fee tokens and rates, Disputes parameters and allowlists, the sortition
randomness provider and stake limits, and the weighting strategy until staking starts.
It can manage StakeRegistry managers and depositors, executor agreements, adapter
requesters, content challenge settings and identity registry enrollment and revocation.
Existing case and lock rules still apply.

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
text. Confirm the on-chain state check and identity enrollment plan before
publishing each vote. Keep legacy funding and operations available while open
actions, disputes and payout claims remain.

## Build and review

First stage the stack using the [deployment guide](../../docs/deployment.md).
Any funded account can deploy; every owned contract is created directly under
Decision Voting ownership with no pending owner. Use the existing Decision Voting
app as both `dao` and `guardian`. Supply a DAO-owned randomness provider whose
consumer is zero. Set the Agreement's `previousSettingId`, `previousArbitrator`,
title and content to the values in its current setting. The new addresses come from
the staged deployment JSON.

Set `DISPUTES_CONFIG` and `DISPUTES_ADDRESSES` to the deployment inputs and
`CUTOVER_LEGACY_CONFIG` to a JSON object with the keys below. Give Forge read-only
access to those inputs and the readiness policy. Use the [public manifest](../../docs/gnosis-honey-v1.md)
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

Run `CheckDisputes` on live state immediately before submitting each vote and
again before executing it. Run the checker again after vote 1 and before building
vote 2; the DAO owns the configured stack and staking is still paused.

```sh
DISPUTES_CHECK_MODE="$CHECK_MODE" forge script script/CheckDisputes.s.sol:CheckDisputes \
  --rpc-url "$RPC_URL" --fork-block-number "$PINNED_BLOCK"
CUTOVER_PHASE="$PHASE" forge script script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover \
  --rpc-url "$RPC_URL" --fork-block-number "$PINNED_BLOCK"
```

Use `pre-setup` before vote 1 (`setup`), `pre-cutover` after vote 1 and before
vote 2 (`enable-staking`), `before-agreement-switch` after Keepers stake and
before vote 3 (`switch-agreement`), and `post-cutover` after vote 3. Compare the
printed targets, calldata and hash with the published vote before execution.
Resolve any difference or failed check before proceeding.

`CheckDisputes` verifies observable on-chain state: DAO ownership with zero
pending owner across all owned contracts, proxy implementation, admin and beacon
slots, disabled implementation initializers, readiness guard bytecode, exact
configuration matching the config file, zero Core and Classic kit Honey
allowances, and that neither the deployer nor any other EOA holds a protocol role.
Source publication on Sourcify and an optional second independent public RPC
cross-check complement the state check. The builder verifies the Kernel, ACL,
existing Decision Voting permission, disputable app links, the incumbent setting,
and DAO ownership from creation. Compare the legacy inputs with the public manifest.

Build `switch-agreement` once the approved Keepers meet the thresholds. Its
first on-chain action checks readiness again, including if a third party
executes the vote. The builder reads the incumbent cashier. If one is active,
a separate governance decision is required because the new adapter has no
cashier service. The execution-time guard covers Keeper readiness. Run the
[post-cutover checker](../../docs/deployment.md#read-only-check) after the switch
and repeat the holdings inventory before moving legacy funds.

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
script on the loopback chain and loads the deployed addresses into Forge. The
test verifies `pre-setup`, executes all three votes (`setup`, `enable-staking`,
`switch-agreement`) through the real Decision Voting app on the fork, stakes real
Honey, checks the guard rejects execution when stake is withdrawn, and exercises
a new Agreement dispute through ruling zero. Standalone Anvil tests also verify
state checks and that every privileged call from the deployer reverts at each
stage.

Use the public [wrapped xDAI documentation](https://docs.gnosischain.com/about/tokens/xdai/)
for the wrapped native token address. The logged addresses, test actors and
script hash are rehearsal artifacts. Use the separately staged production
deployment outputs to generate the vote payload.
