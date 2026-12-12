# Contract deployment and source publication

1. Deploy using the approved inputs. Keep the completed Forge broadcast file with
   the deployment record. Use the build artifacts in `out/` and the local compiler
   from the deployment build with the repository's default compilation profile.
2. From the repository root, export `RPC_URL` for the deployment chain and pass
   the broadcast file to the publisher. Replace `<Script>` and `<chainId>` with
   the deployed script name and chain ID.

   ```sh
   npm run verify:sourcify -- 'broadcast/<Script>.s.sol/<chainId>/run-latest.json'
   ```

   The publisher checks the script deployments, CREATE and CREATE2 children
   recorded by Forge, and current implementations in ERC-1967 slots. You can also
   pass a JSON file containing a list of `{"name":"…","address":"0x…"}` entries,
   on its own or alongside the broadcast file. Use the same chain for every input.
3. Confirm that every row is published and keep the final table with the deployment
   record. If you verified in-line with `forge script … --broadcast --verify --verifier sourcify`,
   still run the publisher to cover the full deployment. Add `--check` before the
   input paths for a read-only report. An incomplete report exits non-zero.

## Deploy Disputes

Start with [the synthetic config](../script/config/disputes.example.json). Keep the
approved config, resulting addresses and broadcast receipts in the deployment record
outside the repository. The example addresses and amounts are for local fixtures.

| Field | Input |
| --- | --- |
| `chainId`, `deployer` | Expected chain ID and signer address. Use the same address as the Foundry signer. |
| `dao`, `guardian` | Existing DAO execution contract. This route uses the DAO for both roles. |
| `honey`, `wrappedNative`, `rng` | Existing token contracts and DAO-owned randomness provider with `owner()`, `consumer()` and `changeConsumer(address)`. |
| `core` | Initial Keeper counts, Classic kit ID (1), fee rate and its decimal precision, staking and drawing times in seconds, stake caps in Honey base units and the sortition tree branching factor. Keeper counts must survive fee conversion exactly. |
| `human`, `automation` | Dispute parameters for IDs 1 and 2. Set minimum stake in Honey base units, penalty in basis points (`alpha`), native-denominated fee per Keeper in wei, hidden-vote mode, appeal jump threshold and four period lengths in seconds in evidence, commit, vote, appeal order. |
| `identity` | Application, challenge and response bonds in Honey base units, challenge/response/exit times in seconds, and which of the two identity registries provides eligibility. |
| `executor` | Submitter and challenger bonds in Honey base units, challenge, response, execution and ruling finality times in seconds, and the executor policy URI. |
| `content` | Per-side target in Honey base units and response duration in seconds. The treasury address is a reserved metadata field. |
| `agreement` | Existing Agreement app, new setting title and hex-encoded content, and optional previous setting ID and arbitrator. Use zero for `previousArbitrator` if there is no prior setting to compare. |

Run the script first as a simulation, then add `--broadcast` only on the approved
deployment. Give Foundry read-only permission for the private JSON path via
`FOUNDRY_FS_PERMISSIONS` (an array of objects with `access` and `path`). Use the
signer's keystore account or hardware signer.

```sh
forge script script/DeployDisputes.s.sol:DeployDisputes --rpc-url "$RPC_URL" \
  --sender "$DEPLOYER" --account "$KEYSTORE_ACCOUNT"
# For a hardware signer, replace --account "$KEYSTORE_ACCOUNT" with --ledger.
```

Set `DISPUTES_CONFIG` to the approved JSON path. The deployer installs the core,
sortition and Classic kit behind three proxies. Their constructors initialize them,
and the implementation constructors lock initializers. The script predicts the
core proxy address from three consecutive deployer nonces to wire the circular
dependencies. Use a dedicated signer with no concurrent transactions. If the
broadcast stops partway, inspect the receipts and nonces before resuming.

The core starts with staking paused and an empty, enabled arbitrable allowlist.
The script installs the identity weighting strategy, then wires the token, fee
converter, eligibility, adapters and allowlists. It nominates the DAO as the new
owner of every owned component it deployed. The deployer retains ownership until
the DAO accepts it.

Submit the following calls through the DAO's execution path. Keep staking paused
until the ownership, randomness and Agreement calls are ready.

1. Call `acceptOwnership()` on the core, sortition, Classic kit, rates converter,
   StakeRegistry, identity registry, optimistic executor, optimistic adapter and
   content manager.
2. Set the randomness provider's consumer to the sortition proxy.
3. Use the Agreement's authorized setting change to call
   `changeSetting(adapter, false, title, content)`. Existing actions keep their
   previous setting. Keep the prior arbitrator available for its open cases.
4. Call `unpause()` on the core. Run the checker before allowing Keepers to stake.

### Pay for disputes

The optimistic adapter charges the current Honey fee to the person opening the
dispute. The executor submitter and the challenged identity each open their
dispute as part of their defense. An application challenge posts its bond
immediately and only opens arbitration if the applicant defends. The payer
grants the adapter a Honey allowance and signs a maximum fee in the defense
call. A failed call rolls back all case and fee changes. The payer can retry
before the response deadline. A defense that never opens a dispute leaves the
original default rules in place.

The Disputes core consumes the fee for Keeper compensation. A winning payer can
recover the cost from the opponent's forfeited bond up to the amount of that
award. A no-decision ruling returns the bonds while the fee remains spent.
The adapter tracks each charge through `ArbitrationFeePaid` and
`arbitrationFeePaid(disputeId)`. Each content dispute funds its own fee from its
two escrow sides. Agreement funds each dispute through its own bridge.

### Read-only check

Save the 18-address JSON object printed by the deployer in the private deployment
record. Set `DISPUTES_ADDRESSES` to its path. Compare the addresses with the
receipts and allow Foundry read access to this file as well as the config. Run without a signer or broadcast flag.

```sh
forge script script/CheckDisputes.s.sol:CheckDisputes --rpc-url "$RPC_URL"
```

Save the checker table with the deployment record. It verifies the current proxy
implementation slots and initializer versions, DAO ownership and guardian, RNG
consumer, weighting with zero stake, actual Disputes parameters, fees, exact
allowlists and application wiring. It checks that the referenced arbitrators and
dispute kit are the configured Disputes components. Verify initialization occurred
in each proxy's creation transaction from the receipts, and compare the deployed
source on Sourcify. The checker reads the current state, so it cannot attest to
historic settings beyond the optional prior Agreement setting or to deployments
unrelated to this stack.

`npm run test:anvil` exercises the same deploy and check functions with synthetic
fixtures on a loopback Anvil node. Rehearse the actual governance calls, the
token/controller, staking, appeals, and the ruling and funding outcomes against
the separately approved environment. Include the dispute policy text and [ruling order](dispute-rulings.md) in the vote.

## Instances from external factories

For an instance compiled in another codebase, reuse the factory's published
compilation input. Fetch the factory's
`GET /server/v2/contract/{chainId}/{factoryAddress}?fields=stdJsonInput,compilation.compilerVersion`
record from `https://sourcify.dev`. Submit to the **instance** address using
`POST /server/v2/verify/{chainId}/{instanceAddress}` and
`Content-Type: application/json`. The JSON body uses this shape. Supply the full
input object and compiler version from the factory record, and use the instance
contract's source path and name from that compilation.

```json
{
  "stdJsonInput": {},
  "compilerVersion": "0.8.30+commit.73712a01",
  "contractIdentifier": "contracts/Instance.sol:Instance"
}
```

Poll `GET /server/v2/verify/{verificationId}` with the ID returned by the submission.
Then rerun the publisher with `--check` and keep the updated table.
See the [Sourcify v2 API documentation](https://docs.sourcify.dev/docs/api/).
