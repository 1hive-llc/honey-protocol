# New Gnosis test org

Start the stepwise rehearsal from a terminal with Node 22, Foundry 1.7.1, and the
repository dependencies installed.

```bash
script/test-org/live.sh --operator <operator-voter-account> \
  --deployer <fresh-disputes-account> --keeper <second-keeper-account> \
  --run-dir cache/disputes-local/test-org-live
```

Replace the three placeholders with Foundry keystore aliases. The operator
also votes and stakes by default. Supply `--voter` if a separate account should
hold the initial test token instead. Fund the signers with xDAI first. The fresh
Disputes signer must have nonce zero. The driver delegates all signing and
password prompts to Foundry. Each transaction needs its own `y` confirmation
after the driver shows the signer, destination, value, and gas estimate.

Use the same command and run directory after stopping. The driver reads its
local journal and reconciles receipts before skipping completed transactions.
While the driver is in use, keep the run directory and checkout in place, and
reserve its signers for the rehearsal so their nonces stay consistent. If another
transaction consumes a planned nonce or a completed receipt leaves the chain,
the driver stops with the relevant error. The run directory is ignored by Git.

The driver waits for Decision Voting to permit execution. It pauses for the
independent deployment dry-run, for both public RPC scans and the checker before
each vote submission and execution, and for the post-cutover checker. The
reviewer runs the printed commands from the same checkout in a separate
terminal. Share the run directory so the reviewer can provide their manifest and
results. When the review passes, confirm in the driver. By default the primary
RPC is `https://rpc.gnosischain.com` and the independent RPC is
`https://gnosis.gateway.tenderly.co`. Use the flags shown by `--help` to change
either endpoint.

The driver submits the three votes, stakes with the two Keepers between votes 2
and 3, exercises an Agreement challenge, and writes `preview.json` in the run
directory. It also keeps vote builder logs, deployment receipts, and review
results there.

To exercise the driver without signers, run its loopback fork test against a
finalized Gnosis block. It impersonates three fork addresses, runs the printed
review commands against loopback, and advances fork time during the waits.
Anvil can expose later code at an earlier local block, so the fork reviewer
runs both independent Forge simulations before replaying the deployment.
The fork scanner still verifies the mined receipts and logs. Live reviews
re-derive the deployment from historical state on both public RPCs.

```bash
node script/test-org/test-live-fork.mjs <finalized-block-number> <log-directory>
```
