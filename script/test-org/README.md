# New Gnosis test org

Start the stepwise rehearsal from a terminal with Node 22, Foundry 1.7.1, and the
repository dependencies installed.

```bash
script/test-org/live.sh --operator <operator-voter-account> \
  --keeper <second-keeper-account> \
  --run-dir cache/disputes-local/test-org-live
```

Replace the two placeholders with Foundry keystore aliases. By default the
operator also votes, stakes, and deploys Disputes. Supply `--deployer` or
`--voter` if separate accounts should be used. Fund the signers with xDAI first.
Any funded account may deploy Disputes because every Disputes contract is owned
by Decision Voting from creation. The driver delegates all signing and password
prompts to Foundry. Each transaction needs its own `y` confirmation after the
driver shows the signer, destination, value, and gas estimate.

Add `--yes` to enter each keystore password once at the start and broadcast each
transaction after the driver prints it. The passwords stay in the driver's memory.
For each signature the driver writes a password file in a private temporary
directory and deletes it as soon as `cast` exits. Review pauses still wait for a
`y`. A run started without `--yes` can resume with it.

Add `--run-reviews` to have the driver run the printed reviewer commands itself at
each pause, then check their outputs as usual. It stops if any command fails. Leave it
off when a separate reviewer runs the commands.

For a throwaway test org, `--skip-checks` replaces each review pause with the one
verifier read the vote builder needs. It skips the second-RPC comparison, the checker
scripts, the re-check before execution and the post-cutover check, and needs no
confirmation. Never use it for a production cutover.

Review reads use `--review-rpc` (default `https://rpc.gnosis.gateway.fm`) and the
second RPC, not the broadcast RPC, because the public broadcast endpoint rate-limits
the verifier's bulk reads. Both review RPCs must serve historical state. The review
RPC is not part of the run's scope, so it can change when a run resumes.

Use the same command and run directory after stopping. The driver reads its
local journal and reconciles receipts before skipping completed transactions.
While the driver is in use, keep the run directory and checkout in place, and
reserve its signers for the rehearsal so their nonces stay consistent. If another
transaction consumes a planned nonce or a completed receipt leaves the chain,
the driver stops with the relevant error. The run directory is ignored by Git.

The driver waits for Decision Voting to permit execution. It pauses for
`script/cutover/verify-deployment.mjs` (code/creation provenance, runtime
bytecode and immutables, RNG wiring, upgrade/ownership/role/identity/approval
event reconciliation) and `CheckDisputes` on both public RPCs at the same
finalized height before each vote submission and execution, and for the
post-cutover check. The reviewer runs the printed commands from the same
checkout in a separate terminal and compares the verification JSON outputs byte
for byte. Share the run directory so the reviewer can write their verification
and check logs. When the review passes, confirm in the driver. By default the
primary RPC is `https://rpc.gnosischain.com` and the independent RPC is
`https://gnosis.gateway.tenderly.co`. Use the flags shown by `--help` to change
either endpoint.

The driver submits the three votes (`setup`, `enable-staking`,
`switch-agreement`), stakes both Keepers under Human (policy 1) and Automation
(policy 2) between votes 2 and 3, exercises a Human Agreement challenge and an
Automation optimistic action challenge through to rulings, and writes
`preview.json` in the run directory. It also keeps vote builder logs, deployment
receipts, and check results there.

To exercise the driver without signers, run its loopback fork test against a
finalized Gnosis block. It impersonates two fork addresses (operator/voter/deployer
and second Keeper), runs the printed review commands against loopback, and
advances fork time during the waits.

```bash
node script/test-org/test-live-fork.mjs <finalized-block-number> <log-directory>
```
