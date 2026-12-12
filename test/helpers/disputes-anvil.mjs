import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { attest, expectedCreations, rederiveDeployment, rpcReader } from '../../script/cutover/attest-deployment.mjs';

export const readJson = (path) => JSON.parse(readFileSync(path, 'utf8'));
export const writeJson = (path, value) => writeFileSync(path,
  JSON.stringify(value, (_, item) => typeof item === 'bigint' ? JSON.rawJSON(String(item)) : item, 2));
export const fixtureConfig = () => JSON.parse(readFileSync('script/config/disputes.example.json', 'utf8'),
  (_, value, { source } = {}) => typeof value === 'number' && !Number.isSafeInteger(value)
    && /^\d+$/.test(source) ? BigInt(source) : value);
export const actor = (label) => '0x' + cast(['keccak', label]).slice(-40);
export const cast = (args) => execFileSync('cast', args, { encoding: 'utf8', timeout: 90_000 }).trim();
const deployScript = 'script/DeployDisputes.s.sol:DeployDisputes';

export function anvil(endpoint, directory) {
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(endpoint)) throw new Error('Loopback Anvil required');
  const transport = rpcReader(endpoint, 0);
  const call = async (method, ...params) => (await transport([[method, params]]))[0];
  const send = (sender, args) => JSON.parse(cast(['send', '--rpc-url', endpoint, '--from', sender, '--unlocked', '--json', ...args]));
  const read = (args) => cast(['call', '--rpc-url', endpoint, ...args]);
  const forge = (script, args, vars) => execFileSync('forge', ['script', script, '--rpc-url', endpoint, ...args], {
    encoding: 'utf8', timeout: 240_000, maxBuffer: 8 * 1024 * 1024,
    env: {
      ...process.env,
      FOUNDRY_OFFLINE: 'true',
      FOUNDRY_BROADCAST: resolve(directory, 'broadcast'),
      ...vars,
    },
  });
  const unlock = async (address) => {
    await call('anvil_setBalance', address, '0x56bc75e2d63100000');
    await call('anvil_impersonateAccount', address);
  };
  const create = (sender, filename, constructor, ...args) => {
    const code = readJson('out/' + filename + '.json').bytecode.object;
    const input = constructor ? cast(['abi-encode', constructor, ...args]).slice(2) : '';
    const receipt = send(sender, ['--create', code + input]);
    if (receipt.status !== '0x1' || !receipt.contractAddress) throw new Error('Fixture deployment failed');
    return receipt.contractAddress;
  };
  return { endpoint, call, send, read, forge, unlock, create, transport };
}

export async function deployStack(node, directory, config, policy) {
  const configFile = resolve(directory, 'config.json');
  const addressesFile = resolve(directory, 'addresses.json');
  const policyFile = resolve(directory, 'policy.json');
  writeJson(configFile, config);
  writeJson(policyFile, policy);
  const vars = { DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile };
  await node.unlock(config.deployer);
  const prefix = resolve(directory, 'broadcast', 'DeployDisputes.s.sol', String(config.chainId));
  const preDeployBlock = Number(BigInt(await node.call('eth_blockNumber')));
  node.forge(deployScript, ['--sender', config.deployer, '--fork-block-number', String(preDeployBlock), '--no-storage-caching'], vars);
  const expectedFile = prefix + '/dry-run/run-latest.json';
  const expected = readJson(expectedFile);
  const created = expected.transactions.filter((entry) => !entry.transaction.to)
    .sort((a, b) => Number(BigInt(a.transaction.nonce) - BigInt(b.transaction.nonce)));
  const names = expectedCreations(config.identity.useOptimisticIdentityRegistry);
  if (created.length !== names.length) throw new Error('Deploy script emitted an unexpected CREATE count');
  const addresses = { optimisticIdentityRegistry: '0x' + '0'.repeat(40) };
  for (let i = 0; i < names.length; i++) addresses[names[i]] = created[i].contractAddress;
  writeJson(addressesFile, addresses);
  // Complete both independent simulations before writing synthetic CREATEs
  // to Anvil. Its upstream fork can expose newer local code on historical reads.
  const rederived = rederiveDeployment({url: node.endpoint, configFile, config, preDeployBlock});
  node.forge(deployScript, ['--sender', config.deployer, '--unlocked', '--broadcast'], vars);
  const broadcastFile = prefix + '/run-latest.json';
  const broadcast = readJson(broadcastFile);
  const scan = async (height) => {
    let throughBlock = height;
    if (throughBlock === undefined) {
      // Advance only the loopback chain so the last local transaction is finalized.
      throughBlock = Number(BigInt(await node.call('eth_blockNumber')));
      await node.call('anvil_mine', '0x3');
    }
    return attest({ rpc: node.transport, config, addresses, policy, expected, rederived, preDeployBlock, broadcast, throughBlock });
  };
  const check = (mode) => node.forge('script/CheckDisputes.s.sol:CheckDisputes', [], { ...vars, DISPUTES_CHECK_MODE: mode });
  return { addresses, expected, rederived, preDeployBlock, broadcast, configFile, addressesFile, policyFile, expectedFile, broadcastFile, scan, check };
}
