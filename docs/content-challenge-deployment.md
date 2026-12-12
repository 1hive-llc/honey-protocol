# Content challenge deployment scripts

Use the [Disputes deployment guide](deployment.md#deploy-disputes) for a full stack.
These two scripts attach a content challenge layer to existing infrastructure.
Run them using Foundry's keystore or hardware signer controls with the configured
`DEPLOYER` address. Review chain, bytecode and governance inputs before broadcast.

| Variable | Use |
| --- | --- |
| `DEPLOYER` | The signer address. |
| `STAKE_TOKEN` | Existing Honey-compatible token. It also funds fees for a new optimistic adapter. |
| `STAKE_REGISTRY_OWNER` | Proposed owner of the new registry, or existing DAO owner of the canonical registry. |
| `CONTENT_CHALLENGE_OWNER` | Proposed DAO owner of the new manager. |
| `CONTENT_CHALLENGE_TREASURY` | Reserved address carried in configuration and events. Settlement sends it no funds. |
| `CONTENT_CHALLENGE_SIDE_FUNDING_TARGET` | Positive target per side in token base units. |
| `CONTENT_CHALLENGE_RESPONSE_DURATION` | Positive response period in seconds, fitting a `uint64`. A fully funded challenge gets a second period of the same length to open a dispute. |

## New content challenge layer

[`DeployContentChallengeLayer`](../script/DeployContentChallengeLayer.s.sol) creates
an optimistic arbitrator adapter, registry, content manager and approve-and-call
adapter. It authorizes the content manager for its registry context and as a
dispute requester. The token adapter gets only the registry depositor role and the
manager's intent permission. The proposed owners must each call
`acceptOwnership()`.

| Additional variable | Use |
| --- | --- |
| `KLEROS_CORE` | Existing Disputes core. Governance must add the new optimistic adapter to the core allowlist. |
| `CONTENT_CHALLENGE_ARBITRATOR_OWNER` | Proposed DAO owner of the new optimistic adapter. |
| `AUTOMATION_COURT_ID` | ID of the initial Disputes policy. |
| `CONTENT_CHALLENGE_JURORS` | Initial Keeper count encoded in core extra data. |
| `DISPUTE_KIT_CLASSIC_ID` | Classic dispute kit ID. |
| `CONTENT_CHALLENGE_FINALITY_DELAY` | Delay in seconds after a ruling arrives, fitting a `uint64`. |

Review the configured Disputes policy, fee token, conversion rate and kit. Content
challenges pay the fee from the two escrow pools.

## Canonical stake registry

[`DeployContentChallengeManagerOnCanonicalStake`](../script/DeployContentChallengeManagerOnCanonicalStake.s.sol)
creates the manager and its token adapter. The canonical registry must implement
the current per-context manager and depositor controls. Its existing DAO owner
authorizes the adapter as a depositor and proposes the manager for the content
challenge context. After deposits have started, wait for the registry manager
change delay and call `activateManager(context)`. The proposed manager owner
calls `acceptOwnership()`. The DAO controlling the existing optimistic adapter
must authorize the new manager as a dispute requester.

| Additional variable | Use |
| --- | --- |
| `STAKE_REGISTRY` | Existing registry whose token and DAO owner must match the inputs. |
| `CONTENT_CHALLENGE_ARBITRATOR` | Existing optimistic arbitrator adapter with the per-dispute payer and fee-limit interface. |

## Funding and claims

Before the first direct or approve-and-call open or fund, the member sends a
separate `StakeRegistry.approveManager(context, manager, amount)` transaction for
the content challenge context. The amount caps cumulative allocations until
the member renews the approval. Opening
or funding a challenge moves that amount from free registry stake into the
manager's escrow. Contributions are accepted through the response deadline,
inclusive. After that deadline a partially funded challenge defaults to Remove
and returns all its contributions. A fully funded challenge stays eligible for
arbitration through its dispute-opening deadline. If the window ends without
a dispute, the challenge closes without a decision.

After settlement or default, `claimContribution(challengeId, side, contributor)`
pays the contributor's wallet. Winners get remaining principal and their share of
the losing pool. No decision returns both sides' remaining principal. Each side
funds its share of fees once a dispute opens. Claims round cumulative shares in
claim order, so all escrow is accounted for and the maximum rounding difference
for each share is one token base unit.

## Signed approve-and-call data

Signers must decode the Honey token call and its nested payload before approval.
The adapter address selects a fixed manager, which a signer can verify through
`manager()`. The top-level token amount is the deposit. The payload separately
bounds the amount allocated from the member's available stake.

1. Decode the arguments of `approveAndCall(address,uint256,bytes)` after removing
   the selector. Confirm the spender address and the deposit amount.
2. For nonempty data, run `cast decode-abi --input 'intent(uint8,bytes)' "$DATA"`.
   The values are the intent and its payload. Empty data and intent 0 are
   deposit-only.
3. For intent 1, decode the payload as a single
   `(bytes32,bytes32,address,uint256,string)` tuple. Display content ID, case
   hash, respondent, maximum lock amount and evidence URI. The call reverts when
   the current target exceeds the signed maximum.
4. For intent 2, decode a single `(uint256,uint256,string)` tuple. Display
   challenge ID, maximum contribution and evidence URI. The manager can use less
   if less remains to fund.

For example, decode an open payload with
`cast decode-abi --input 'open((bytes32,bytes32,address,uint256,string))' "$PAYLOAD"`.
With MiniMe, clear any existing nonzero allowance before setting a different
nonzero allowance.

## Simulate and publish

`npm run test:anvil` uses a loopback node and synthetic addresses to rehearse
fresh deployment, canonical permissions and DAO acceptance. Keep actual deployment
addresses and receipts outside Git. After an approved broadcast, follow the
[general source publication procedure](deployment.md) with the script's completed
broadcast file and keep the resulting verification table.
