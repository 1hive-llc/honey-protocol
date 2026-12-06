# Content challenge deployment scripts

Review the target chain, contract implementations and role holders before approving a
deployment. Local verification uses an ephemeral Anvil chain with ID 31337 and
synthetic addresses. The scripts require an explicit environment value for each input.

| Variable | Use |
| --- | --- |
| `DEPLOYER_PRIVATE_KEY` | Operator key as a 0x-prefixed hexadecimal value. For the canonical registry script, its derived address must own that registry. |
| `STAKE_TOKEN` | Existing Honey-compatible token. It also funds fees for the new arbitrator in the layer script. |
| `STAKE_REGISTRY_OWNER` | Final owner of a new registry, or expected and unchanged owner of the canonical registry. |
| `CONTENT_CHALLENGE_OWNER` | Final owner of the new manager. |
| `CONTENT_CHALLENGE_TREASURY` | Recipient of forfeited funds assigned to the treasury. |
| `CONTENT_CHALLENGE_SIDE_FUNDING_TARGET` | Positive amount in the token's smallest unit. |
| `CONTENT_CHALLENGE_RESPONSE_DURATION` | Positive response period in seconds, fitting a `uint64`. |

## New content challenge layer

[`DeployContentChallengeLayer`](../script/DeployContentChallengeLayer.s.sol) creates
a new arbitrator, stake registry, manager and approve-and-call adapter. It grants the
manager and adapter permission to manage stake and gives the adapter permission to
execute manager intents. The operator temporarily owns the registry and manager during
setup and transfers both to their configured owners.

| Additional variable | Use |
| --- | --- |
| `KLEROS_CORE` | Existing Core contract. |
| `CONTENT_CHALLENGE_ARBITRATOR_OWNER` | Owner of the new arbitrator adapter. |
| `AUTOMATION_COURT_ID` | Court ID for the initial dispute. |
| `CONTENT_CHALLENGE_JURORS` | Minimum initial votes requested in Core extra data. |
| `DISPUTE_KIT_CLASSIC_ID` | Classic dispute kit ID. |
| `CONTENT_CHALLENGE_FINALITY_DELAY` | Delay in seconds for an initial court ruling, fitting a `uint64`. |

Review the chosen court and kit IDs against Core. The adapter needs a fee-token
balance before it can open disputes.

## Canonical stake registry

[`DeployContentChallengeManagerOnCanonicalStake`](../script/DeployContentChallengeManagerOnCanonicalStake.s.sol)
creates the manager and approve-and-call adapter. It grants permissions on the
existing registry and sets the adapter as an intent executor before transferring
manager ownership.

| Additional variable | Use |
| --- | --- |
| `STAKE_REGISTRY` | Existing registry whose token and owner must match the explicit inputs. |
| `CONTENT_CHALLENGE_ARBITRATOR` | Existing contract that implements the optimistic arbitrator interface. |

## Simulate locally

After installing the dependencies, run `npm run test:anvil`. It starts a loopback
Anvil node and uses its state as the base for local Forge simulations of both scripts.
The tests open challenges with synthetic stake, check permissions and ownership, and
exercise rejected inputs. The node receives read-only RPC calls.

An actual deployment consists of multiple transactions. If an approved run is
interrupted, inspect the resulting addresses, permissions and ownership before deciding
how to complete it. Keep keys and deployment artefacts outside Git.

## Publish the deployed source

After broadcasting either script, export `RPC_URL` for the target chain and run the
publisher from the repository root with the completed broadcast file. Replace
`<chainId>` with the target chain ID and use the path for the script you ran.

```sh
npm run verify:sourcify -- 'broadcast/DeployContentChallengeLayer.s.sol/<chainId>/run-latest.json'
npm run verify:sourcify -- 'broadcast/DeployContentChallengeManagerOnCanonicalStake.s.sol/<chainId>/run-latest.json'
```

Confirm every row is published and save the table with the deployment record.
The [general deployment guide](deployment.md) covers in-line verification, address
lists and external factory contracts.
