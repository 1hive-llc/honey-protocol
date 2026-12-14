import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { rpcReader, verifyDeployment } from '../../script/cutover/verify-deployment.mjs';

export const readJson = (path) => JSON.parse(readFileSync(path, 'utf8'));
export const writeJson = (path, value) => writeFileSync(path,
  JSON.stringify(value, (_, item) => typeof item === 'bigint' ? JSON.rawJSON(String(item)) : item, 2));
export const fixtureConfig = () => JSON.parse(readFileSync('script/config/disputes.example.json', 'utf8'),
  (_, value, { source } = {}) => typeof value === 'number' && !Number.isSafeInteger(value)
    && /^\d+$/.test(source) ? BigInt(source) : value);
export const actor = (label) => '0x' + cast(['keccak', label]).slice(-40);
export const cast = (args, timeoutMs = 90_000) => {
  try {
    return execFileSync('cast', args, { encoding: 'utf8', timeout: timeoutMs }).trim();
  } catch (error) {
    if (error?.code === 'ETIMEDOUT') {
      throw new Error(`cast ${args[0] ?? ''} timed out after ${timeoutMs}ms`, { cause: error });
    }
    throw error;
  }
};
const deployScript = 'script/DeployDisputes.s.sol:DeployDisputes';

export function expectedCreations(useOptimisticIdentityRegistry) {
  return [
    'coreImplementation',
    'sortitionImplementation',
    'disputeKitImplementation',
    'ratesConverter',
    'sortition',
    'disputeKit',
    'core',
    'stakeRegistry',
    'optimisticAdapter',
    ...(useOptimisticIdentityRegistry ? ['optimisticIdentityRegistry'] : []),
    'identityRegistry',
    'delegationRegistry',
    'eligibility',
    'weighting',
    'executor',
    'contentManager',
    'approveAndCallAdapter',
    'agreementAdapter',
    'readinessGuard',
  ];
}

export function anvil(endpoint, directory, { forgeTimeoutMs = 240_000, rpcTimeoutMs = 45_000 } = {}) {
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(endpoint)) throw new Error('Loopback Anvil required');
  let nextId = 1;
  const call = async (method, ...params) => {
    let response;
    try {
      response = await fetch(endpoint, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: nextId++, method, params }),
        signal: AbortSignal.timeout(rpcTimeoutMs),
      });
    } catch (error) {
      if (error?.name === 'TimeoutError') {
        throw new Error(`RPC ${method} timed out after ${rpcTimeoutMs}ms`, { cause: error });
      }
      throw error;
    }
    if (!response.ok) throw new Error(`RPC ${method} failed with HTTP ${response.status}`);
    const body = await response.json();
    if (body.error) throw new Error(`RPC ${method} error: ${body.error.message}`);
    return body.result;
  };
  const send = (sender, args) => JSON.parse(cast(['send', '--rpc-url', endpoint, '--from', sender, '--unlocked', '--json', ...args]));
  const read = (args) => cast(['call', '--rpc-url', endpoint, ...args]);
  const forge = (script, args, vars) => {
    try {
      return execFileSync('forge', ['script', script, '--rpc-url', endpoint, ...args], {
        encoding: 'utf8', timeout: forgeTimeoutMs, maxBuffer: 8 * 1024 * 1024,
        env: {
          ...process.env,
          FOUNDRY_OFFLINE: 'true',
          FOUNDRY_BROADCAST: resolve(directory, 'broadcast'),
          ...vars,
        },
      });
    } catch (error) {
      if (error?.code === 'ETIMEDOUT') {
        throw new Error(`forge script ${script} timed out after ${forgeTimeoutMs}ms (args: ${args.join(' ')})`, { cause: error });
      }
      throw error;
    }
  };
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
  return { endpoint, call, send, read, forge, unlock, create };
}

const compareBigInt = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

export async function deployStack(node, directory, config, policy, legacyOverride) {
  const configFile = resolve(directory, 'config.json');
  const legacyFile = resolve(directory, 'legacy.json');
  const addressesFile = resolve(directory, 'addresses.json');
  const policyFile = resolve(directory, 'policy.json');
  const txHashesFile = resolve(directory, 'tx-hashes.json');
  const legacy = legacyOverride ?? {
    acl: config.dao,
    convictionVoting: config.dao,
    decisionVoting: config.dao,
    kernel: config.dao,
  };
  writeJson(configFile, config);
  writeJson(legacyFile, legacy);
  writeJson(policyFile, policy);
  const vars = {
    DISPUTES_CONFIG: configFile,
    DISPUTES_ADDRESSES: addressesFile,
    CUTOVER_LEGACY_CONFIG: legacyFile,
    CUTOVER_READINESS_CONFIG: policyFile,
  };
  await node.unlock(config.deployer);
  const startNonce = BigInt(await node.call('eth_getTransactionCount', config.deployer, 'latest'));
  const prefix = resolve(directory, 'broadcast', 'DeployDisputes.s.sol', String(config.chainId));
  // Broadcast sequentially (--slow) so Anvil automines each CREATE in nonce order
  // instead of stranding out-of-order concurrent transactions in its queued txpool.
  node.forge(deployScript, ['--sender', config.deployer, '--unlocked', '--broadcast', '--slow'], vars);
  const broadcastFile = prefix + '/run-latest.json';
  const broadcast = readJson(broadcastFile);
  const created = broadcast.transactions.filter((entry) => !entry.transaction.to)
    .sort((a, b) => compareBigInt(BigInt(a.transaction.nonce), BigInt(b.transaction.nonce)));
  const names = expectedCreations(config.identity.useOptimisticIdentityRegistry);
  if (created.length !== names.length) throw new Error('Deploy script emitted an unexpected CREATE count');
  const addresses = { optimisticIdentityRegistry: '0x' + '0'.repeat(40) };
  for (let i = 0; i < names.length; i++) addresses[names[i]] = created[i].contractAddress;
  const txHashes = created.map((entry) => entry.hash);
  writeJson(addressesFile, addresses);
  writeJson(txHashesFile, txHashes);
  await node.call('anvil_mine', '0x2');
  const blockNumber = BigInt((await node.call('eth_getBlockByNumber', 'finalized', false)).number);
  const check = (mode) => node.forge('script/CheckDisputes.s.sol:CheckDisputes', [], { ...vars, DISPUTES_CHECK_MODE: mode });
  const verify = async (mode = 'pre-setup', endBlock, opts = {}) => {
    const requireFinalized = opts.requireFinalized ?? true;
    let height = endBlock !== undefined ? BigInt(endBlock) : undefined;
    if (height === undefined) {
      if (requireFinalized) {
        await node.call('anvil_mine', '0x2');
        height = BigInt((await node.call('eth_getBlockByNumber', 'finalized', false)).number);
      } else {
        height = BigInt(await node.call('eth_blockNumber'));
      }
    }
    return verifyDeployment({
      rpc: rpcReader(node.endpoint),
      config: opts.config ?? config,
      legacy: opts.legacy ?? legacy,
      addresses,
      policy,
      deployer: config.deployer,
      startNonce,
      txHashes,
      endBlock: height,
      mode,
      requireFinalized,
      proxyBindingsPath: opts.proxyBindingsPath,
    });
  };
  return {
    addresses, broadcast, blockNumber, startNonce, txHashes, legacy,
    configFile, legacyFile, addressesFile, policyFile, broadcastFile, txHashesFile, check, verify,
  };
}
