import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { attest, rpcReader } from '../cutover/attest-deployment.mjs';

// Anvil can show newly created code in queries against an earlier fork block.
// Run the independent Forge replay before deployment and use it to attest the
// actual receipts and logs afterwards. Live reviews use attest-deployment.mjs.
const endpoint = process.env.DISPUTES_ATTEST_RPC;
assert(/^http:\/\/127\.0\.0\.1:\d+$/.test(endpoint), 'Loopback Anvil required');
const [configFile, addressesFile, policyFile, reviewedFile, broadcastFile,
  preDeployBlock, throughBlock, rederivedFile] = process.argv.slice(2);
const read = (path) => JSON.parse(readFileSync(path, 'utf8'));
const config = JSON.parse(readFileSync(configFile, 'utf8'), (_, value, { source } = {}) =>
  typeof value === 'number' && !Number.isSafeInteger(value) && /^\d+$/.test(source) ? BigInt(source) : value);
const report = await attest({
  rpc: rpcReader(endpoint, 0), config, addresses: read(addressesFile), policy: read(policyFile),
  expected: read(reviewedFile), rederived: read(rederivedFile), broadcast: read(broadcastFile),
  preDeployBlock, throughBlock,
});
console.log(JSON.stringify(report, null, 2));
