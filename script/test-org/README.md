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

Use the same command and run directory after stopping. The driver reads its
local journal and reconciles receipts before skipping completed transactions.
While the driver is in use, keep the run directory and checkout in place, and
reserve its signers for the rehearsal so their nonces stay consistent. If another
transaction consumes a planned nonce or a completed receipt leaves the chain,
the driver stops with the relevant error. The run directory is ignored by Git.

The driver waits for Decision Voting to permit execution. It pauses for the
`CheckDisputes` state checks on both public RPCs before each vote submission
and execution, and for the post-cutover check. The reviewer runs the printed
commands from the same checkout in a separate terminal. Share the run directory
so the reviewer can write their check logs. When the review passes, confirm in
the driver. By default the primary RPC is `https://rpc.gnosischain.com` and the
independent RPC is `https://gnosis.gateway.tenderly.co`. Use the flags shown by
`--help` to change either endpoint.

The driver submits the three votes (`setup`, `enable-staking`,
`switch-agreement`), stakes with the two Keepers between votes 2 and 3,
exercises an Agreement challenge, and writes `preview.json` in the run
directory. It also keeps vote builder logs, deployment receipts, and check
results there.

To exercise the driver without signers, run its loopback fork test against a
finalized Gnosis block. It impersonates two fork addresses (operator/voter/deployer
and second Keeper), runs the printed review commands against loopback, and
advances fork time during the waits.

```bash
node script/test-org/test-live-fork.mjs <finalized-block-number> <log-directory>
```
