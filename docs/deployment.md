# Contract deployment and source publication

1. Deploy using the approved inputs. Keep the completed Forge broadcast file with
   the deployment record. Use the build artifacts in `out/` and the local compiler
   from the deployment build with the repository's default compilation profile.
2. From the repository root, export `RPC_URL` for the deployment chain and pass
   the broadcast file to the publisher. Replace `<Script>` and `<chainId>` with
   the deployed script name and chain ID.

   ```sh
   npm run verify:sourcify -- --bindings "$PROXY_BINDINGS" 'broadcast/<Script>.s.sol/<chainId>/run-latest.json'
   ```

   The publisher checks the script deployments, CREATE and CREATE2 children
   recorded by Forge, and current implementations in ERC-1967 slots. For every
   address it compares on-chain runtime bytecode against the local compiled
   artifacts in `out/` and only marks a row `published` when Sourcify reports an
   `exact_match` matching the local contract identifier and compiler version.
   Because `KlerosCoreProxy`, `SortitionModuleProxy` and `DisputeKitClassicProxy`
   compile to identical runtime bytecode, pass `--bindings <file>` (written by
   `verify-deployment.mjs --proxy-bindings <file>`) so the publisher resolves
   those three proxies by their verified role, expected implementation and
   creation initializer while failing closed on any other ambiguity.
   You can also pass a JSON file containing a list of
   `{"name":"…","address":"0x…"}` entries, on its own or alongside the broadcast
   file. Use the same chain for every input.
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
| `chainId`, `deployer` | Expected chain ID and signer address. Use the same address as the Foundry signer. Any funded account may deploy. |
| `dao`, `guardian` | Existing DAO execution contract. This route uses the DAO for both roles. |
| `honey`, `wrappedNative`, `rng` | Existing token contracts and DAO-owned randomness provider with `owner()`, `consumer()` and `changeConsumer(address)`. |
| `core` | Initial Keeper counts, Classic kit ID (1), fee rate and its decimal precision, staking and drawing times in seconds, stake caps in Honey base units and the sortition tree branching factor. Keeper counts must survive fee conversion exactly. |
| `human`, `automation` | Dispute parameters for IDs 1 and 2. Set minimum stake in Honey base units, penalty in basis points (`alpha`), native-denominated fee per Keeper in wei, hidden-vote mode, appeal jump threshold and four period lengths in seconds in evidence, commit, vote, appeal order. |
| `identity` | Application, challenge and response bonds in Honey base units, challenge/response/exit times in seconds, and which identity registry provides eligibility. The optional optimistic registry is deployed and wired only when selected. |
| `executor` | Submitter and challenger bonds in Honey base units, challenge, response, execution and ruling finality times in seconds, and the executor policy URI. |
| `content` | Per-side target in Honey base units and response duration in seconds. The treasury address is a reserved metadata field. |
| `agreement` | Existing Agreement app, new setting title and hex-encoded content, and optional previous setting ID and arbitrator. Use zero for `previousArbitrator` if there is no prior setting to compare. |

Run the script first as a simulation, then add `--broadcast` only on the approved
deployment. Give Foundry read-only permission for the private JSON path in the profile's
`fs_permissions` list. Use the signer's keystore account or hardware signer.

```sh
forge script script/DeployDisputes.s.sol:DeployDisputes --rpc-url "$RPC_URL" \
  --sender "$DEPLOYER" --account "$KEYSTORE_ACCOUNT"
# For a hardware signer, replace --account "$KEYSTORE_ACCOUNT" with --ledger.
```

Set `DISPUTES_CONFIG` to the approved JSON path. Any funded account may deploy;
there is no fresh nonce-zero deployer requirement. Avoid concurrent transactions
from the deployer during the three consecutive proxy creations so the predicted
core proxy address matches. The deployer installs the core, sortition and Classic
kit behind three UUPS proxies whose constructors initialize them directly under
DAO ownership, while the implementation constructors lock initializers. Every
other owned contract (`RatesConverter`, `StakeRegistry`, `IdentityRegistry`,
`OptimisticExecutor`, `KlerosOptimisticArbitratorAdapter`, `ContentChallengeManager`)
receives the DAO as its owner at construction. The deployer and every other EOA
hold no owner, admin, guardian, upgrade or initializer power at any point.

The core starts with staking paused, an empty enabled arbitrable allowlist, and
no staking token configured. `RatesConverter` initializes the Honey fee rate in
its constructor. The script deploys the readiness guard as its final transaction.
Save the completed broadcast file, starting nonce, deployment transaction hashes
and printed 19-address JSON object in the deployment record. The
[cutover procedure](../script/cutover/README.md#build-and-review) verifies code
and creation provenance with `script/cutover/verify-deployment.mjs` and on-chain
state with `CheckDisputes` on two public RPCs at the same finalized block before
each vote submission and execution.

1. Run `verify-deployment.mjs` and `CheckDisputes` in `pre-setup` mode on two
   public RPCs at the same finalized block, and verify deployed sources on
   Sourcify against the local build. Confirm consecutive deployment transactions
   from the starting nonce, exact creation inputs and runtime bytecode with
   immutables, DAO ownership with zero pending owner, expected proxy
   implementation and zero admin/beacon slots, disabled implementation
   initializers, `BlockHashRNG` runtime and idle state, zero enrolled Keepers,
   no unexpected token approvals, and matching configuration.
2. Execute vote 1 (`setup`) while staking stays paused and case intake stays
   closed. The DAO installs sortition weighting, sets Human Disputes eligibility,
   creates Automation Disputes, sets Honey as the staking and accepted fee token,
   sets the randomness consumer to sortition, and enrolls the approved initial
   Keepers. Run `verify-deployment.mjs` and `CheckDisputes` in `pre-cutover` mode
   on real state before vote 2.
3. The DAO calls `unpause()` on the core in a separate vote (`enable-staking`).
   Case intake remains closed while Keepers stake. Verify that enough eligible
   Keepers have staked before opening intake and redirecting Agreement traffic.
   Run `verify-deployment.mjs` and `CheckDisputes` in `before-agreement-switch`
   mode.
4. Put the readiness guard first in vote 3 (`switch-agreement`), followed in the
   same payload by allowlisting the optimistic and Agreement adapters, creating
   the executor agreement, wiring the intent adapter, StakeRegistry and
   optimistic dispute requesters, and calling
   `changeSetting(adapter, false, title, content)`. Optimistic actions, content
   challenges and new Agreement actions open at the switch. Members re-sign the
   Agreement after the setting changes. Existing actions keep their previous
   setting. Keep their prior arbitrator available for open cases, collateral
   returns and withdrawals. Run `verify-deployment.mjs` and `CheckDisputes` in
   `post-cutover` mode.

### Pay for disputes

The optimistic adapter charges the current Honey fee to the person opening the
dispute. The executor submitter and the challenged identity each open their
dispute as part of their defense. An application challenge posts its bond
immediately and only opens arbitration if the applicant defends. The payer
grants the adapter a Honey allowance and signs a maximum fee in the defense
call. A failed call rolls back all case and fee changes. The payer can retry
before the response deadline. The executor uses the smaller of the two
snapshotted bonds as its fee cap. The identity registry uses the smallest
application, challenge and response bond. When the quote exceeds this cap,
scheduled actions wait to execute within their usual expiry, and identity
applications wait to finalize. Members can still open challenges
during the ordinary challenge window. The fee at challenge time determines
the default outcome. An over-cap opening quote returns both bonds on default.
An affordable opening quote keeps the ordinary default terms even if the
quote later changes. A defense pays the live fee up to the lower of the
bond cap and the payer's own maximum. Keep fees within the cap throughout
open response windows.

The Disputes core consumes the fee for Keeper compensation. A winning payer can
recover the cost from the opponent's forfeited bond up to the amount of that
award. A no-decision ruling returns the bonds while the fee remains spent.
The adapter tracks each charge through `ArbitrationFeePaid` and
`arbitrationFeePaid(disputeId)`. Each content dispute funds its own fee from its
two escrow sides. Agreement funds each dispute through its own bridge.

### Read-only check

Save the 19-address JSON object printed by the deployer in the private deployment
record. Set `DISPUTES_ADDRESSES` to that JSON file, `CUTOVER_READINESS_CONFIG`
to the approved Keeper policy JSON, and allow Foundry read access to those files
and the config. Run without a signer alongside `script/cutover/verify-deployment.mjs`.

```sh
DISPUTES_CHECK_MODE=pre-setup forge script script/CheckDisputes.s.sol:CheckDisputes --rpc-url "$RPC_URL"
DISPUTES_CHECK_MODE=pre-cutover forge script script/CheckDisputes.s.sol:CheckDisputes --rpc-url "$RPC_URL"
DISPUTES_CHECK_MODE=before-agreement-switch forge script script/CheckDisputes.s.sol:CheckDisputes --rpc-url "$RPC_URL"
DISPUTES_CHECK_MODE=post-cutover forge script script/CheckDisputes.s.sol:CheckDisputes --rpc-url "$RPC_URL"
```

Save the verifier JSON outputs and checker tables with the deployment record.
The `pre-setup` check expects DAO ownership with zero pending owner on every
owned contract, paused staking, zero allowlists, no enrolled listed Keepers and
deferred setup wiring before vote 1. The `pre-cutover` check expects configured
policies, staking/fee token and randomness consumer, approved Keepers verified
and self-linked, paused staking, deferred case intake (zero allowlists, zero
executor agreements, zero adapter requesters, zero StakeRegistry managers or
depositors), zero cases and draws, backed ledger deposits, an empty delayed stake
queue, no stake and the incumbent Agreement setting. The `before-agreement-switch`
check expects DAO ownership, active staking with frozen weighting, deferred case
intake, zero cases and draws, and the incumbent setting. The `post-cutover` check
expects enabled staking, a frozen weighting strategy, wired case intake and the
new Agreement setting. It allows stake and application activity. All modes verify
DAO ownership with zero pending owner, proxy implementation, admin and beacon
slots, disabled implementation initializers, guardian, `BlockHashRNG` direct code,
owner, consumer, positive lookahead and pre-cutover idle state, sortition phase
and zero outstanding draws or cases before cutover, fees, readiness guard
bytecode, listed Keeper enrollment and self-links, and that no deployer or other
EOA holds a checked protocol role. Eventless owner-only setters (such as
`changeGuardian`, `changePinakion`, `changeSortitionModule`, `changeRatesConverter`,
`changeArbitrableWhitelistEnabled`, `SortitionModule` parameter setters, and
`BlockHashRNG` owner/consumer setters) are covered by these current-state checks.
Code and creation provenance, canonical config/legacy binding, finality
enforcement, non-enumerable `IdentityRegistry` exclusivity, ABI-derived
upgrade/role history (checking evidence of a DAO transaction) and
arbitrary-spender `Approval` reconciliation are checked by
`script/cutover/verify-deployment.mjs` from each contract's creation block to the
pinned finalized block. The round-zero optimistic fee has to fit within each
relevant configured bond and the content side target. Recheck fees against bonds
before changing the rate, Keeper count or policy.

Compare the deployed source on Sourcify against the exact local build and
cross-check both `verify-deployment.mjs` and `CheckDisputes` against a second
independent public RPC at the same finalized block.

`npm run test:anvil` rehearses the deploy, deployer-revert checks and state
checks on a loopback Anvil node. Separately rehearse the real token/controller,
staking, appeals and the ruling and funding outcomes in the approved environment.
Include the dispute policies and [ruling order](dispute-rulings.md) in the vote.

### Known limitations and trust assumptions

- Ineligible stake can be evicted during the staking phase. Until that phase
  resumes, draws skip the ineligible weight while existing locks remain in
  force. Operators should evict stale weight when staking resumes.
- Some vendored core checks revert without a reason string to fit the deployed
  bytecode size limit. Diagnose failures using the called operation and current
  contract state.
- The fork rehearsal exercises refusal and bond resolution with ruling zero.
  It leaves decisive Agreement rulings and legacy payouts to their separate
  operating procedures.
- An unresolved dispute can leave collateral and fees locked indefinitely
  when Keepers or randomness are unavailable, or arbitration is paused.
  The actual Keeper set must be staked and ready before changing the Agreement
  setting. Rehearse each phase and execute at least one ruling.
- Executor and identity cases take one challenge at a time. A first challenger
  occupies that slot, and the opening requester submits evidence through the
  optimistic adapter. The contracts expose no third-party evidence channel.
  Content dispute metadata comes from its opener.
- The DAO must keep round-zero fees at or below the relevant bonds while
  challenges are open. A later increase can put defense above the cap while an
  affordable opening quote still permits the ordinary default, including bond
  forfeiture or loss of membership.
- An above-cap fee also blocks execution after a winning ruling. The action may
  expire and its bond can be recovered, while the fee remains spent. Pending
  identity applications and favorable rulings wait for an affordable quote,
  with their bonds locked during the wait.
- A challenge opened above the cap closes neutrally on default and returns
  the challenger's bond. Repeated challenges can stop an action or delay a
  member's exit. A zero-bond executor agreement cannot execute with a positive
  quote.
- Provenance and state verification rely on RPC responses at the pinned
  finalized block, the local compiled artifacts in `out/` and exact-build source
  publication on Sourcify. Reviewers cross-check `verify-deployment.mjs` and
  `CheckDisputes` against a second independent public RPC at the same height.
  Non-enumerable storage keys that emit no events or external governance
  contracts outside the Disputes stack are not reconstructed by the verifier.
- The DAO controls Core, sortition and the kit upgrades, pause powers,
  arbitrary Core and kit owner calls, fee rates, Disputes parameters and
  allowlists. It can rotate StakeRegistry managers and adapter permissions
  within their contract rules. Existing locks stay with the manager that
  made them. Keep the deployed adapters authorized while they serve open
  cases. Schedule allowlist, accepted-token and fee-rate changes after open
  response windows close. An unavailable adapter or a paused, misconfigured or
  restricted token path can prevent timely arbitration and leave the ordinary
  default rules in effect.
- Honey uses a MiniMe controller and transfer controls. Approvals and
  transfers for stake, collateral, fees, appeals and payouts depend on its
  deployed policy. Check the controller and its governance before cutover.
- Square-root weight applies per eligible identity. The DAO-managed registry
  relies on DAO verification. The optional optimistic registry uses the
  verified wallet as its identity, so a person with multiple verified
  accounts can gain additional weight. Enabling it requires an explicit
  identity and challenge policy.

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
