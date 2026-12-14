# Honey-funded appeals

Honey pays staking collateral and dispute fees. The core and Classic dispute kit
support ERC20 appeals in the same token as a dispute's initial round. Native gas
is separate.

## Contract surface

- `getDisputeFeeToken(disputeId)` reads the fee currency from round zero.
- `appealCostInFeeToken(disputeId)` quotes the current cost in that currency.
  `appealCost` remains native-denominated.
- `fundAppealWithToken(disputeId,choice,maxAmount)` uses the participant's
  allowance and pulls up to the remaining required contribution.
- Classic calls `appealWithToken` when two choices are funded. The core accepts
  the current dispute kit and records the existing currency on the new round,
  including jumps between Disputes policies.
- `withdrawFeesAndRewards` and core Keeper payouts use each round's fee token.
  Failed ERC20 transfers in the funding and withdrawal paths revert.
- Native and ERC20 funding each apply to disputes opened in the matching currency.
  Use the [deployment checker](deployment.md#read-only-check) to confirm Honey
  fees and the authorized arbitrables.

## Limits and prerequisites

Currency conversion determines quotes from native-denominated policy parameters.
Quotes can change during partial funding while contributed balances stay
denominated in the fee token. The Honey token uses MiniMe approval and transfer
semantics. Its controller can participate in approvals and transfers and can
restrict them. Exercise controller failures, zero-first approvals and payouts
in the token rehearsal. The local fixtures do not replicate the deployed controller.

Core, sortition and the Classic kit have local changes against the pinned upstream
revision. Sortition adds state for the weighting strategy, raw stakes, identity
trees, position bindings and the first-stake flag. The fork also adds governance
and allowlist state. Use fresh proxies. Preserve historical disputes under their
original contracts and currencies.

Classic-to-Classic appeal jumps, partial funding and refunds, excess contribution
caps, Keeper payouts, missing allowance, token mismatch, expiration and paused
withdrawal are covered by [the Honey appeal tests](../test/HoneyAppeals.t.sol).
Use `npm run check` for the current root totals and the opt-in
[Agreement fixture guide](../test/fixtures/agreement/README.md) for that suite.
The earlier upstream run reported 42 tests across appeals, execution and disputes.
Use the repository compiler profile and verify the core implementation size
against the chain's runtime bytecode limit before deployment.
