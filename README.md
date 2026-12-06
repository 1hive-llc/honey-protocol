# Honey protocol contracts

Honey Protocol is the canonical source for Honey's Solidity contracts and versioned
ABI exports. It contains staking and identity registries, dispute integration,
content challenges, optimistic execution and the Agreement bridge.

## Start here

- **See it running:** [preview.1hive.org](https://preview.1hive.org) is the Honey app on a test DAO. It uses DEMOHNY, a test token with no value. Wallets that held HNY on 28 November 2026 received some; if yours didn't, ask in the 1Hive Discord.
- **Using an agent?** Point it at this repository and have it read [`.honey`](.honey) first. It lists the commands, checks and rules for working here.
- **Found a problem or have an idea?** [Open an issue](https://github.com/1hive-llc/honey-protocol/issues/new/choose) in this repository. Bugs, confusing wording and ideas are all welcome.
- **Want to change something?** Read [CONTRIBUTING.md](CONTRIBUTING.md). A pull request merges once CI passes. Changes to contracts, deployment scripts and repository rules also need a maintainer review (see [CODEOWNERS](.github/CODEOWNERS)).

## Build and test

Use Node.js 22 and Foundry 1.7.1. Forge installs Solidity 0.8.30 on first build.

```sh
npm ci --ignore-scripts
npm ci --prefix vendor/kleros-v2 --ignore-scripts --no-audit
npm run check
npm run test:leaks
```

Default tests run locally with synthetic data. The historical Agreement integration
suite skips unless you build and opt in to its [local fixtures](test/fixtures/agreement/README.md).
See the [Agreement bridge notes](docs/agreement-kleros-bridge.md) for integration
boundaries and the [ABI release guide](docs/abi-releases.md) for SDK and subgraph pins.
The [content challenge deployment guide](docs/content-challenge-deployment.md) documents explicit script inputs and local Anvil simulations.

The [Honey v1 Gnosis manifest](docs/gnosis-honey-v1.md) records a legacy deployment.
Current release artefacts describe the source build. Verify deployment provenance and
review the [security policy](SECURITY.md) before using these contracts with funds.

## Deploy and publish

Publish contract source on Sourcify for every deployment. Follow the
[deployment guide](docs/deployment.md) and keep the publication table with the
deployment record.

## Licenses and provenance

Honey-authored code is licensed under [MIT](LICENSE), copyright 1Hive LLC.
Third-party and upstream code remains under the notices supplied with it:
Kleros v2 base 6365842177e8972f751aa0f6ba4ec6febf14a791 (MIT; preserved in
vendor/kleros-v2/LICENSE); Forge Std (MIT and Apache 2.0 notices in lib/forge-std);
and OpenZeppelin Contracts 5.5.0 (MIT; separately installed from the lockfile).
The top-level license does not replace the upstream notices.

Exclude local caches, out/, node_modules/, and generated fixtures from any export.
No claim is made about correspondence to deployed bytecode or a production migration.
