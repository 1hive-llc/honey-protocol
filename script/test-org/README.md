# New Gnosis test org

Start the stepwise rehearsal from a terminal with Node 22, Foundry 1.7.1, and the
repository dependencies installed.

```bash
script/test-org/live.sh --operator <operator-voter-account> \
  --keeper <second-keeper-account> \
  --run-dir cache/disputes-local/test-org-live
```

Replace the two placeholders with Foundry keystore aliases. By default the
operator also opens Decisions, is the first Keeper, and deploys Disputes. Supply
`--deployer` or `--voter` if separate accounts should be used. Fund the signers
with xDAI first. The driver delegates all signing and password prompts to Foundry.
Each transaction needs its own `y` confirmation after the driver shows the signer,
destination, value, and gas estimate.

## What the org follows

The org is built to the documented decisions, and `check-decisions.mjs` fails the
run if any of them does not hold on chain:

| | Decision | Where it is set |
| --- | --- | --- |
| D1 | Test HNY is a MiniMe clone of HNY at a snapshot block, so holders use their own balances | `honey`, `snapshotBlock` in `script/config/test-org.gnosis.json` |
| D2 | Keeper identity is self-serve (apply, challenge window, finalize; challenge and defend) | `identity.useOptimisticIdentityRegistry` in `script/config/disputes.test-org.json`; setup step in `ConfigureTestOrg.s.sol` |
| D3 | Anyone can create Conviction proposals | `CREATE_PROPOSALS_ROLE` for any account in `DeployTestOrg.s.sol` |
| D4 | Anyone can challenge proposals and Decisions | `CHALLENGE_ROLE` for any account in `DeployTestOrg.s.sol` |
| D5 | Only the admin opens Decisions | `CREATE_VOTES_ROLE` for `--voter` in `DeployTestOrg.s.sol` |
| D6 | The common pool is funded (10,000 test HNY) | `COMMON_POOL` mint in `DeployTestOrg.s.sol` |
| D7 | Dispute votes are public | `hiddenVotes: false` in `script/config/disputes.test-org.json` |
| D8 | The DAO owns everything; admin rights pass to the DAO after deployment | Agent owns Disputes (`prepare-disputes.mjs`); handover in `live.mjs` |
| D9 | No setup votes | `live.mjs` configures through the Agent; no Decision votes |

Besides the clone balances, the bootstrap mints 5 test HNY to each rehearsal
account for collateral, bonds and Keeper stake.

## Steps

1. One transaction deploys the org. The DAO's Agent (the vault) owns the
   randomness provider and every Disputes contract from creation.
2. The operator runs the setup step through the Agent: Dispute policies, token,
   randomness, self-serve identity bonds and dispute requests, then staking opens.
3. Each Keeper deposits its identity bond, applies, waits out the challenge
   window and finalizes its own identity, then stakes under Human (policy 1) and
   Automation (policy 2).
4. The operator runs the switch step through the Agent: readiness check, case
   intake, and the Agreement switch to Disputes.
5. The operator revokes its temporary Agent and Agreement rights and hands their
   management to Decision Voting. The decision check runs and must pass.
6. The driver rehearses a Human case (a Conviction signaling proposal,
   challenged and disputed) and an Automation case through to rulings, then writes
   `preview.json`.

Add `--yes` to enter each keystore password once at the start and broadcast each
transaction after the driver prints it. The passwords stay in the driver's memory.
For each signature the driver writes a password file in a private temporary
directory and deletes it as soon as `cast` exits. A run started without `--yes`
can resume with it.

After the Disputes deployment, the driver pauses for
`script/cutover/verify-deployment.mjs` (code/creation provenance, runtime bytecode
and immutables, RNG wiring, ownership) on two RPCs at the same finalized height and
compares their outputs byte for byte. Add `--run-reviews` to have the driver run the
printed commands itself, or `--skip-checks` to skip this pause. The decision check
always runs. Review reads use `--review-rpc` (default `https://rpc.gnosis.gateway.fm`);
both review RPCs must serve historical state.

Use the same command and run directory after stopping. The driver reads its
local journal and reconciles receipts before skipping completed transactions.
While the driver is in use, keep the run directory and checkout in place, and
reserve its signers for the rehearsal so their nonces stay consistent. If another
transaction consumes a planned nonce or a completed receipt leaves the chain,
the driver stops with the relevant error. The run directory is ignored by Git.

To check a deployed org again later:

```bash
node script/test-org/check-decisions.mjs --run-dir <run-dir> --rpc-url <archive-rpc> \
  --operator <operator-address> --voter <voter-address>
```

To exercise the driver without signers, run its loopback fork test against a
finalized Gnosis block. It impersonates two fork addresses (operator/voter/deployer
and second Keeper), runs the printed review commands against loopback, and
advances fork time during the waits.

```bash
node script/test-org/test-live-fork.mjs <finalized-block-number> <log-directory>
```
