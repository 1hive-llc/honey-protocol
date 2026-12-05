# ABI releases

The SDK and subgraph can pin the same Git commit and release directory under `abi/`.
Each contract file contains the compiler ABI and the function signatures with their
four-byte selectors. `manifest.json` maps contracts to source files and the effective
compiler version and settings recorded by Forge. `SHA256SUMS` covers the manifest and
each contract file. Releases include the first-party ABIs with callable or observable
entries and the four upstream contracts used by the SDK.

To verify the current release after installing the dependencies, run:

```sh
npm run abi:check
(cd abi/v0.1.0 && sha256sum -c SHA256SUMS)
```

To prepare a new release, bump the version in `package.json` and its lockfile and run
`npm run abi:export`. Commit the new directory alongside the corresponding source.
Keep earlier release directories intact. Consumers should record both the full Git
revision and the ABI release version.

## SDK compatibility

The separate comparison package uses the SDK's declared Kleros ABI export at its pinned
tag. With access to that repository, install the comparison dependency and check the
current build against it:

```sh
npm ci --prefix scripts/sdk-abi-check --ignore-scripts
npm run abi:check
npm run abi:check-sdk
```

The SDK intentionally selects a subset of contract functions. The check compares
each SDK function's canonical input signature, mutability and return layout, including
named fields of returned tuples. Top-level argument labels are descriptive. Public CI
checks the ABI release against the compiler and the SDK comparison runs separately.
