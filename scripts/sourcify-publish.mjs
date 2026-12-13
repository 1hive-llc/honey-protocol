import { execFileSync } from 'node:child_process';
import { readFileSync, readdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const sourcify = 'https://sourcify.dev/server/';
const implementationSlot = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const addressPattern = /^0x[0-9a-f]{40}$/i;
const hashPattern = /^0x[0-9a-f]{64}$/i;
const hexData = /^0x(?:[0-9a-f]{2})*$/i;
const zeroAddress = '0x' + '0'.repeat(40);
const metadataKeys = new Set(['ipfs', 'solc', 'bzzr0', 'bzzr1', 'experimental']);

const DISPUTES_PROXY_ROLES = {
  core: {
    contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:KlerosCoreProxy',
    implementationContract: 'vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol:KlerosCore',
    initializerSelector: '0x6b481a9b',
  },
  sortition: {
    contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:SortitionModuleProxy',
    implementationContract: 'vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol:SortitionModule',
    initializerSelector: '0x7eab309e',
  },
  disputeKit: {
    contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:DisputeKitClassicProxy',
    implementationContract: 'vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol:DisputeKitClassic',
    initializerSelector: '0xc0c53b8b',
  },
};

function encodeProxyConstructorArgs(implementation, initializer) {
  const implWord = implementation.slice(2).toLowerCase().padStart(64, '0');
  const offsetWord = '0000000000000000000000000000000000000000000000000000000000000040';
  const initHex = initializer.slice(2).toLowerCase();
  const byteLength = initHex.length / 2;
  const lengthWord = byteLength.toString(16).padStart(64, '0');
  const paddedInit = initHex.padEnd(Math.ceil(initHex.length / 64) * 64, '0');
  return implWord + offsetWord + lengthWord + paddedInit;
}

function loadProxyBindings(path) {
  if (!path) return new Map();
  const entries = readJson(path);
  if (!Array.isArray(entries)) throw new Error('Proxy bindings file must be a JSON array');
  const byAddress = new Map();
  for (const entry of entries) {
    if (!entry || typeof entry !== 'object') throw new Error('Invalid proxy binding entry');
    const { role, address, implementation, contract, initializer, txHash } = entry;
    if (!Object.hasOwn(DISPUTES_PROXY_ROLES, role)) throw new Error(`Unknown proxy binding role: ${role}`);
    if (typeof address !== 'string' || !addressPattern.test(address) || address.toLowerCase() === zeroAddress) {
      throw new Error(`Invalid proxy address in binding for ${role}`);
    }
    if (typeof implementation !== 'string' || !addressPattern.test(implementation) || implementation.toLowerCase() === zeroAddress) {
      throw new Error(`Invalid implementation address in binding for ${role}`);
    }
    if (contract !== DISPUTES_PROXY_ROLES[role].contract) {
      throw new Error(`Proxy binding contract mismatch for ${role}`);
    }
    if (typeof initializer !== 'string' || !hexData.test(initializer)
      || !initializer.toLowerCase().startsWith(DISPUTES_PROXY_ROLES[role].initializerSelector)) {
      throw new Error(`Proxy binding initializer mismatch for ${role}`);
    }
    if (txHash !== undefined && (typeof txHash !== 'string' || !hashPattern.test(txHash))) {
      throw new Error(`Invalid proxy creation txHash in binding for ${role}`);
    }
    const key = address.toLowerCase();
    if (byAddress.has(key)) throw new Error(`Duplicate proxy binding for ${key}`);
    byAddress.set(key, {
      role,
      address: key,
      implementation: implementation.toLowerCase(),
      contract,
      initializer: initializer.toLowerCase(),
      txHash: txHash?.toLowerCase(),
    });
  }
  return byAddress;
}

function readJson(path) {
  return JSON.parse(readFileSync(path, 'utf8'));
}

function collectDeployments(files) {
  const deployments = new Map();
  const chains = new Set();

  function add(name, address, fallback, creationInput) {
    if (typeof address !== 'string' || !addressPattern.test(address)) {
      throw new Error('Invalid deployed address');
    }
    address = address.toLowerCase();
    if (address === zeroAddress) throw new Error('Zero address in deployment input');
    const existing = deployments.get(address);
    if (!existing || (name && !existing.named)) {
      deployments.set(address, {
        name: name || fallback,
        address,
        named: Boolean(name),
        creationInput: creationInput?.toLowerCase() ?? existing?.creationInput,
      });
    } else if (creationInput && !existing.creationInput) {
      existing.creationInput = creationInput.toLowerCase();
    }
  }

  for (const file of files) {
    const input = readJson(file);
    if (Array.isArray(input)) {
      for (const { name, address } of input) {
        if (typeof name !== 'string' || !name.trim()) throw new Error('Each list entry needs a name');
        add(name, address);
      }
      continue;
    }
    if (!Array.isArray(input?.transactions)) throw new Error('Expected a Forge run or an address list');
    const receipts = new Map((input.receipts ?? []).map(receipt => [
      receipt.transactionHash, receipt.status,
    ]));
    const chain = input.chain ?? file.match(/(?:^|\/)broadcast\/[^/]+\/(\d+)\//)?.[1];
    if (chain !== undefined) {
      if (!/^\d+$/.test(String(chain)) || (typeof chain === 'number' && !Number.isSafeInteger(chain))) {
        throw new Error('Invalid broadcast chain ID');
      }
      chains.add(String(BigInt(chain)));
    }
    for (const tx of input.transactions) {
      if (receipts.get(tx.hash) === '0x0') continue;
      if (tx.transactionType === 'CREATE' || tx.transactionType === 'CREATE2') {
        add(tx.contractName, tx.contractAddress, tx.transactionType, tx.transaction?.input ?? tx.transaction?.data);
      }
      for (const child of tx.additionalContracts ?? []) {
        add(child.contractName, child.address, child.transactionType ?? 'Child contract');
      }
    }
  }

  if (!deployments.size) throw new Error('No deployed addresses in the supplied files');
  return { deployments, chains };
}

// Solidity appends a CBOR map followed by its two-byte length. Recognize the
// compiler's keys so a bare runtime ending in a small integer stays intact.
function stripMetadata(code) {
  if (code.length < 6) return code;
  const start = code.length - 4 - 2 * Number.parseInt(code.slice(-4), 16);
  if (start < 0) return code;
  const metadata = Buffer.from(code.slice(start, -4), 'hex');
  // A small map starts with 0xa1–0xa4. Its first key is a short text string.
  const [map, key] = metadata;
  if (map < 0xa1 || map > 0xa4 || key < 0x60 || key >= 0x78) return code;
  const firstKey = metadata.subarray(2, 2 + key - 0x60).toString('ascii');
  return metadataKeys.has(firstKey) ? code.slice(0, start) : code;
}

function loadArtifacts(directory) {
  let entries;
  try {
    entries = readdirSync(directory, { recursive: true, withFileTypes: true });
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
  const artifacts = [];
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith('.json') || !entry.parentPath.endsWith('.sol')) continue;
    const artifact = readJson(resolve(entry.parentPath, entry.name));
    const { object, immutableReferences } = artifact.deployedBytecode ?? {};
    const creationObject = artifact.bytecode?.object;
    if (typeof object !== 'string' || object === '0x' || !hexData.test(object)) continue;
    const metadata = typeof artifact.metadata === 'string' ? JSON.parse(artifact.metadata) : artifact.metadata;
    const [[path, name] = []] = Object.entries(metadata?.settings?.compilationTarget ?? {});
    if (path && name) {
      artifacts.push({
        contract: `${path}:${name}`,
        compiler: metadata.compiler?.version,
        code: object.slice(2).toLowerCase(),
        creationCode: typeof creationObject === 'string' && hexData.test(creationObject) ? creationObject.toLowerCase() : null,
        immutables: Object.values(immutableReferences ?? {}).flat(),
      });
    }
  }
  return artifacts;
}

function matchingArtifacts(runtime, artifacts) {
  const code = runtime.slice(2).toLowerCase();
  const executable = stripMetadata(code);
  const matches = artifacts.filter(artifact => {
    const compiled = stripMetadata(artifact.code);
    if (executable.length !== compiled.length) return false;
    const masked = [...executable];
    for (const { start, length } of artifact.immutables) {
      if (!Number.isInteger(start) || !Number.isInteger(length) || start < 0 ||
          length < 1 || 2 * (start + length) > compiled.length) return false;
      for (let index = 2 * start; index < 2 * (start + length); index++) {
        masked[index] = compiled[index];
      }
    }
    return masked.join('') === compiled;
  });
  const exact = matches.filter(artifact => artifact.code === code);
  return new Map((exact.length ? exact : matches).map(artifact => [
    JSON.stringify([artifact.contract, artifact.compiler]), artifact,
  ]));
}

function matchArtifact(runtime, artifacts) {
  const candidates = matchingArtifacts(runtime, artifacts);
  if (candidates.size > 1) throw new Error('Multiple artifacts match runtime bytecode');
  return candidates.values().next().value;
}

async function resolveBoundProxy(address, candidates, {
  binding,
  implementation,
  creationInput,
  artifacts,
  rpc,
}) {
  if (!binding) throw new Error('Multiple artifacts match runtime bytecode');
  const spec = DISPUTES_PROXY_ROLES[binding.role];
  const matched = [...candidates.values()].filter(artifact => artifact.contract === spec.contract);
  if (matched.length !== 1) throw new Error('Multiple artifacts match runtime bytecode');
  const artifact = matched[0];
  if (!implementation || implementation !== binding.implementation) {
    throw new Error('Proxy implementation does not match verified binding');
  }
  const implRuntime = await rpc('eth_getCode', [implementation, 'latest']);
  if (!hexData.test(implRuntime) || implRuntime === '0x') {
    throw new Error('Proxy implementation has no runtime bytecode');
  }
  const implArtifact = matchArtifact(implRuntime, artifacts);
  if (!implArtifact || implArtifact.contract !== spec.implementationContract) {
    throw new Error('Proxy implementation bytecode does not match verified role');
  }
  if (!artifact.creationCode) throw new Error('Missing proxy creation bytecode');
  const expectedCreationInput = artifact.creationCode + encodeProxyConstructorArgs(binding.implementation, binding.initializer);
  let actualInput = creationInput;
  if (binding.txHash) {
    const tx = await rpc('eth_getTransactionByHash', [binding.txHash]);
    if (!tx || typeof tx !== 'object' || tx.to !== null || typeof tx.input !== 'string') {
      throw new Error('Invalid proxy creation transaction for verified binding');
    }
    actualInput = tx.input.toLowerCase();
  }
  if (!actualInput) throw new Error('Missing proxy creation input for verified binding');
  if (actualInput !== expectedCreationInput) {
    throw new Error('Proxy creation input does not match verified initializer');
  }
  return artifact;
}

async function rpcRequest(fetch, rpcUrl, method, params) {
  const response = await fetch(rpcUrl, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
    redirect: 'error',
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw new Error('RPC HTTP error');
  const { result, error } = await response.json();
  if (error || result === undefined || result === null) throw new Error('Invalid RPC result');
  return result;
}

async function lookup(fetch, chain, address) {
  const response = await fetch(
    `${sourcify}v2/contract/${chain}/${address}?fields=compilation.fullyQualifiedName,compilation.compilerVersion`,
    { redirect: 'error', signal: AbortSignal.timeout(30_000) },
  );
  if (response.status === 404) return null;
  if (!response.ok) throw new Error(`Sourcify lookup returned HTTP ${response.status}`);
  const result = await response.json();
  if (result.match === null) return null;
  if (result.match !== 'match' && result.match !== 'exact_match') {
    throw new Error('Unexpected Sourcify match status');
  }
  return result;
}

function checkPublishedBuild(published, artifact) {
  if (published.match !== 'exact_match') return 'partial Sourcify match';
  if (published.compilation?.fullyQualifiedName !== artifact.contract) return 'published contract mismatch';
  if (artifact.compiler && published.compilation?.compilerVersion !== artifact.compiler) {
    return 'published compiler mismatch';
  }
  return null;
}

function runForge(args, rpcUrl) {
  execFileSync('forge', args, {
    env: {
      ...process.env,
      ETH_RPC_URL: rpcUrl,
      FOUNDRY_ETH_RPC_URL: rpcUrl,
      FOUNDRY_OFFLINE: 'true',
    },
    stdio: 'ignore',
  });
}

function formatTable(rows) {
  const table = [['Name', 'Address', 'Contract', 'Status'], ...rows.map(row => [
    row.name, row.address, row.contract, row.status,
  ])].map(row => row.map(cell => cell.replace(/[\x00-\x1f\x7f]/g, ' ')));
  const widths = table[0].map((_, index) => Math.max(...table.map(row => row[index].length)));
  const lines = table.map(row => row.map((cell, index) => (
    index === row.length - 1 ? cell : cell.padEnd(widths[index])
  )).join('  '));
  lines.splice(1, 0, widths.map(width => '-'.repeat(width)).join('  '));
  return lines.join('\n');
}

export async function main(args, {
  rpcUrl = process.env.RPC_URL,
  fetch = globalThis.fetch,
  verify = runForge,
  artifactsDir = 'out',
  output = console.log,
} = {}) {
  const { positionals, values } = parseArgs({
    args,
    allowPositionals: true,
    options: {
      check: { type: 'boolean' },
      bindings: { type: 'string' },
    },
  });
  if (!positionals.length) {
    throw new Error('Usage: npm run verify:sourcify -- [--check] [--bindings <proxy-bindings.json>] <broadcast.json or addresses.json> [...]');
  }
  const { deployments, chains } = collectDeployments(positionals);
  const proxyBindings = loadProxyBindings(values.bindings);
  if (!rpcUrl) throw new Error('Set RPC_URL for the deployment chain');
  const rpc = (method, params = []) => rpcRequest(fetch, rpcUrl, method, params);
  const chainResult = await rpc('eth_chainId').catch(() => '');
  if (!/^0x[0-9a-f]+$/i.test(chainResult)) throw new Error('Could not read chain ID from RPC_URL');
  const chain = String(BigInt(chainResult));
  if (chains.size > 1 || (chains.size === 1 && !chains.has(chain))) {
    throw new Error(`Broadcast chain ID does not match RPC_URL chain ${chain}`);
  }

  const rows = [];
  let artifacts;
  for (const { name, address, creationInput } of deployments.values()) {
    let discoveryError = '';
    let implementation = null;
    try {
      const slot = await rpc('eth_getStorageAt', [address, implementationSlot, 'latest']);
      if (typeof slot !== 'string' || !/^0x0{24}[0-9a-f]{40}$/i.test(slot)) throw new Error('Invalid implementation slot');
      const implAddr = '0x' + slot.slice(-40).toLowerCase();
      if (implAddr !== zeroAddress) {
        implementation = implAddr;
        if (!deployments.has(implAddr)) {
          deployments.set(implAddr, { name: `${name} implementation`, address: implAddr });
        }
      }
    } catch {
      discoveryError = '; implementation lookup failed';
    }

    const row = { name, address, contract: '-', status: 'unpublished' };
    rows.push(row);
    let artifact;
    try {
      const runtime = await rpc('eth_getCode', [address, 'latest']);
      if (typeof runtime !== 'string' || !hexData.test(runtime) || runtime === '0x') throw new Error('No runtime bytecode');
      const loaded = (artifacts ??= loadArtifacts(artifactsDir));
      const candidates = matchingArtifacts(runtime, loaded);
      if (candidates.size > 1) {
        artifact = await resolveBoundProxy(address, candidates, {
          binding: proxyBindings.get(address),
          implementation,
          creationInput,
          artifacts: loaded,
          rpc,
        });
      } else {
        artifact = candidates.values().next().value;
      }
      if (!artifact) throw new Error('No matching local artifact');
      row.contract = artifact.contract;
    } catch (error) {
      row.status = error.message + discoveryError;
      continue;
    }

    let published;
    try {
      published = await lookup(fetch, chain, address);
    } catch {
      row.status = 'Sourcify lookup failed' + discoveryError;
      continue;
    }
    if (published) {
      const mismatch = checkPublishedBuild(published, artifact);
      row.contract = published.compilation?.fullyQualifiedName ?? row.contract;
      row.status = (mismatch ?? 'published') + discoveryError;
      continue;
    }
    if (values.check) {
      row.status += discoveryError;
      continue;
    }

    try {
      const forgeArgs = [
        'verify-contract', address, artifact.contract, '--chain', chain,
        '--verifier', 'sourcify', '--watch', '--verifier-url', sourcify,
      ];
      if (artifact.compiler) {
        // Keep the compiler commit from the artifact when Forge resolves build settings.
        forgeArgs.push('--compiler-version', artifact.compiler, '--compilation-profile', 'default');
      }
      let forgeFailed = false;
      try {
        await verify(forgeArgs, rpcUrl);
      } catch {
        forgeFailed = true;
      }
      // Verification may have completed concurrently or before Forge returned an error.
      published = await lookup(fetch, chain, address);
      if (published) {
        const mismatch = checkPublishedBuild(published, artifact);
        row.contract = published.compilation?.fullyQualifiedName ?? row.contract;
        row.status = mismatch ?? 'published';
      } else {
        row.status = forgeFailed ? 'Forge verification failed' : 'unpublished after verification';
      }
    } catch (error) {
      row.status = error.message;
    }
    row.status += discoveryError;
  }

  output(formatTable(rows));
  return rows.some(row => row.status !== 'published') ? 1 : 0;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    process.exitCode = await main(process.argv.slice(2));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
