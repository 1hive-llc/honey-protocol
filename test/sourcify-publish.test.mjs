import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { main } from '../scripts/sourcify-publish.mjs';

const proxy = '0x1111111111111111111111111111111111111111';
const child = '0x2222222222222222222222222222222222222222';
const impl = '0x3333333333333333333333333333333333333333';
const other = '0x4444444444444444444444444444444444444444';
const slot = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const rpcUrl = 'https://rpc.invalid/synthetic';
const sourcify = 'https://sourcify.dev/server/';
const compiler = '0.8.30+commit.73712a01';
const contract = 'src/Synthetic.sol:Synthetic';
const proxyContract = 'src/Proxy.sol:Proxy';
const compiledCode = '0x610000600052a164736f6c634300081e000a';
const proxyCode = '0x6001600052a164736f6c634300081e000a';
const deployedCode = '0x61cafe600052a2646970667358221220' + 'ab'.repeat(32) + '64736f6c634300081e0033';

function fixture(t) {
  const directory = mkdtempSync('test/sourcify-fixture-');
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const artifactsDir = join(directory, 'out');
  function write(file, data) {
    const path = join(directory, file);
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, JSON.stringify(data));
    return path;
  }
  function addresses(address = proxy) {
    return write('addresses.json', [{ name: 'Synthetic', address }]);
  }
  function artifact(name = 'Synthetic', code = compiledCode, immutables = { 23: [{ start: 1, length: 2 }] }) {
    write(`out/${name}.sol/${name}.json`, {
      metadata: { compiler: { version: compiler }, settings: { compilationTarget: {
        [`src/${name}.sol`]: name,
      } } },
      deployedBytecode: {
        object: code,
        immutableReferences: immutables,
      },
    });
  }
  return { addresses, artifact, artifactsDir, write };
}

function mockDeployment({ implementations = {}, runtimes = {}, published = {}, statuses = {}, verify } = {}) {
  const requests = [];
  const forgeCalls = [];
  const tables = [];
  return {
    requests, forgeCalls, tables,
    options: {
      rpcUrl,
      output: table => tables.push(table),
      verify: async (args, url) => {
        forgeCalls.push({ args, url });
        await verify?.(args, published);
      },
      fetch: async (url, options) => {
        assert.equal(options.redirect, 'error');
        if (url === rpcUrl) {
          const { method, params } = JSON.parse(options.body);
          requests.push([method, ...params]);
          assert.equal(options.method, 'POST');
          if (method === 'eth_chainId') return Response.json({ result: '0x64' });
          if (method === 'eth_getStorageAt') {
            assert.deepEqual(params.slice(1), [slot, 'latest']);
            const address = implementations[params[0]]?.slice(2) ?? '';
            return Response.json({ result: '0x' + address.padStart(64, '0') });
          }
          assert.equal(method, 'eth_getCode');
          assert.equal(params[1], 'latest');
          return Response.json({ result: runtimes[params[0]] ?? '0x' });
        }
        const address = new URL(url).pathname.split('/').at(-1);
        assert.equal(
          url,
          `${sourcify}v2/contract/100/${address}?fields=compilation.fullyQualifiedName,compilation.compilerVersion`,
        );
        assert.equal(options.method, undefined);
        requests.push(['lookup', address]);
        if (statuses[address]) return new Response(null, { status: statuses[address] });
        if (published[address] === null) return Response.json({ match: null });
        if (!published[address]) return new Response(null, { status: 404 });
        const entry = typeof published[address] === 'string'
          ? { match: 'exact_match', compilation: { fullyQualifiedName: published[address], compilerVersion: compiler } }
          : published[address];
        return Response.json(entry);
      },
    },
  };
}

test('reads Forge creations and factory children alongside an address list', async t => {
  const { write, artifact, artifactsDir } = fixture(t);
  artifact();
  const broadcast = write('broadcast/Synthetic.s.sol/100/run-latest.json', {
    transactions: [
      { transactionType: 'CREATE', contractName: 'SyntheticProxy', contractAddress: proxy },
      { transactionType: 'CALL', contractAddress: other, additionalContracts: [
        { transactionType: 'CREATE', contractName: null, address: child },
        { transactionType: 'CREATE2', contractName: 'Salted', address: impl },
      ] },
      { transactionType: 'CREATE2', contractName: 'Reverted', contractAddress: other, hash: 'failed' },
    ],
    receipts: [{ transactionHash: 'failed', status: '0x0' }],
  });
  const list = write('addresses.json', [{ name: 'FactoryChild', address: child }]);
  const mocked = mockDeployment({
    runtimes: { [proxy]: deployedCode, [child]: deployedCode, [impl]: deployedCode },
    published: { [proxy]: contract, [child]: contract, [impl]: contract },
  });
  assert.equal(await main([broadcast, list, '--check'], { ...mocked.options, artifactsDir }), 0);
  assert.deepEqual(mocked.requests.filter(([method]) => method === 'lookup'), [
    ['lookup', proxy], ['lookup', child], ['lookup', impl],
  ]);
  assert.match(mocked.tables[0], /FactoryChild/);
});

test('discovers and checks the ERC-1967 implementation and deduplicates addresses', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  artifact('Proxy', proxyCode, {});
  const mocked = mockDeployment({
    implementations: { [proxy]: impl, [impl]: proxy },
    runtimes: { [proxy]: proxyCode, [impl]: deployedCode },
    published: { [proxy]: proxyContract, [impl]: contract },
  });
  assert.equal(await main([addresses(), '--check'], { ...mocked.options, artifactsDir }), 0);
  assert.deepEqual(mocked.requests, [
    ['eth_chainId'],
    ['eth_getStorageAt', proxy, slot, 'latest'], ['eth_getCode', proxy, 'latest'], ['lookup', proxy],
    ['eth_getStorageAt', impl, slot, 'latest'], ['eth_getCode', impl, 'latest'], ['lookup', impl],
  ]);
  assert.match(mocked.tables[0], /Synthetic implementation/);
});

test('matches actual runtime despite different metadata and an immutable value', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  const mocked = mockDeployment({
    runtimes: { [proxy]: deployedCode },
    verify: async ([, address, identifier], published) => { published[address] = identifier; },
  });
  assert.equal(await main([addresses()], { ...mocked.options, artifactsDir }), 0);
  assert.deepEqual(mocked.forgeCalls, [{
    args: [
      'verify-contract', proxy, contract, '--chain', '100', '--verifier', 'sourcify',
      '--watch', '--verifier-url', sourcify, '--compiler-version', compiler, '--compilation-profile', 'default',
    ],
    url: rpcUrl,
  }]);
  assert.deepEqual(mocked.requests.filter(([method]) => method === 'lookup'), [
    ['lookup', proxy], ['lookup', proxy],
  ]);
});

test('does not ignore runtime differences outside metadata and immutables', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  const mocked = mockDeployment({
    runtimes: { [proxy]: deployedCode.replace('600052', '600055') },
    published: { [proxy]: contract },
  });
  assert.equal(await main([addresses()], { ...mocked.options, artifactsDir }), 1);
  assert.deepEqual(mocked.forgeCalls, []);
  assert.match(mocked.tables[0], /No matching local artifact/);
});

test('rejects an existing Sourcify match that is not the exact reviewed build', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  for (const [label, entry, expected] of [
    ['partial match', { match: 'match', compilation: { fullyQualifiedName: contract, compilerVersion: compiler } }, /partial Sourcify match/],
    ['wrong contract', { match: 'exact_match', compilation: { fullyQualifiedName: proxyContract, compilerVersion: compiler } }, /published contract mismatch/],
    ['wrong compiler', { match: 'exact_match', compilation: { fullyQualifiedName: contract, compilerVersion: '0.8.29+commit.00000000' } }, /published compiler mismatch/],
  ]) {
    const mocked = mockDeployment({ runtimes: { [proxy]: deployedCode }, published: { [proxy]: entry } });
    assert.equal(await main([addresses(), '--check'], { ...mocked.options, artifactsDir }), 1, label);
    assert.match(mocked.tables[0], expected, label);
  }
});

test('leaves ambiguous normalized matches unpublished', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  artifact('Duplicate');
  const mocked = mockDeployment({ runtimes: { [proxy]: deployedCode } });
  assert.equal(await main([addresses()], { ...mocked.options, artifactsDir }), 1);
  assert.deepEqual(mocked.forgeCalls, []);
  assert.match(mocked.tables[0], /Multiple artifacts match runtime bytecode/);
});

test('check-only exits non-zero for missing source and prints the exact table', async t => {
  const { write, artifact, artifactsDir } = fixture(t);
  artifact();
  const list = write('addresses.json', [{ name: 'Synthetic', address: proxy }, { name: 'Child', address: child }]);
  const mocked = mockDeployment({
    runtimes: { [proxy]: deployedCode, [child]: deployedCode },
    published: { [proxy]: contract, [child]: null },
  });
  assert.equal(await main(['--check', list], { ...mocked.options, artifactsDir }), 1);
  assert.deepEqual(mocked.forgeCalls, []);
  assert.deepEqual(mocked.requests.map(([method]) => method), [
    'eth_chainId', 'eth_getStorageAt', 'eth_getCode', 'lookup', 'eth_getStorageAt', 'eth_getCode', 'lookup',
  ]);
  assert.deepEqual(mocked.tables, [
    'Name       Address                                     Contract                     Status\n' +
    '---------  ------------------------------------------  ---------------------------  -----------\n' +
    'Synthetic  0x1111111111111111111111111111111111111111  src/Synthetic.sol:Synthetic  published\n' +
    'Child      0x2222222222222222222222222222222222222222  src/Synthetic.sol:Synthetic  unpublished',
  ]);
});

test('does not count a successful Forge exit as publication', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  const mocked = mockDeployment({ runtimes: { [proxy]: deployedCode } });
  assert.equal(await main([addresses()], { ...mocked.options, artifactsDir }), 1);
  assert.equal(mocked.forgeCalls.length, 1);
  assert.match(mocked.tables[0], /unpublished after verification/);
});

test('does not submit when the Sourcify lookup fails', async t => {
  const { addresses, artifact, artifactsDir } = fixture(t);
  artifact();
  const mocked = mockDeployment({ runtimes: { [proxy]: deployedCode }, statuses: { [proxy]: 503 } });
  assert.equal(await main([addresses()], { ...mocked.options, artifactsDir }), 1);
  assert.deepEqual(mocked.forgeCalls, []);
  assert.match(mocked.tables[0], /Sourcify lookup failed/);
});

test('rejects a broadcast from a different chain before any address lookup', async t => {
  const { write } = fixture(t);
  const broadcast = write('run-latest.json', {
    chain: 10, transactions: [{ transactionType: 'CREATE', contractAddress: proxy }],
  });
  const mocked = mockDeployment();
  await assert.rejects(main([broadcast], mocked.options), /Broadcast chain ID does not match RPC_URL chain 100/);
  assert.deepEqual(mocked.requests, [['eth_chainId']]);
});

test('resolves real identical proxy runtimes only with verified role, implementation and initializer bindings', async t => {
  const { readFileSync } = await import('node:fs');
  const { write } = fixture(t);
  const loadReal = (rel) => JSON.parse(readFileSync(`out/${rel}`, 'utf8'));
  const specs = [
    {
      role: 'core',
      name: 'KlerosCoreProxy',
      proxyAddr: '0x1000000000000000000000000000000000000001',
      implAddr: '0x2000000000000000000000000000000000000001',
      proxyArtifact: loadReal('KlerosProxies.sol/KlerosCoreProxy.json'),
      implArtifact: loadReal('KlerosCore.sol/KlerosCore.json'),
      contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:KlerosCoreProxy',
      implContract: 'vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol:KlerosCore',
      initializer: '0x6b481a9b' + '00'.repeat(32),
      txHash: '0x' + 'a1'.repeat(32),
    },
    {
      role: 'sortition',
      name: 'SortitionModuleProxy',
      proxyAddr: '0x1000000000000000000000000000000000000002',
      implAddr: '0x2000000000000000000000000000000000000002',
      proxyArtifact: loadReal('KlerosProxies.sol/SortitionModuleProxy.json'),
      implArtifact: loadReal('SortitionModule.sol/SortitionModule.json'),
      contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:SortitionModuleProxy',
      implContract: 'vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol:SortitionModule',
      initializer: '0x7eab309e' + '00'.repeat(32),
      txHash: '0x' + 'a2'.repeat(32),
    },
    {
      role: 'disputeKit',
      name: 'DisputeKitClassicProxy',
      proxyAddr: '0x1000000000000000000000000000000000000003',
      implAddr: '0x2000000000000000000000000000000000000003',
      proxyArtifact: loadReal('KlerosProxies.sol/DisputeKitClassicProxy.json'),
      implArtifact: loadReal('DisputeKitClassic.sol/DisputeKitClassic.json'),
      contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:DisputeKitClassicProxy',
      implContract: 'vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol:DisputeKitClassic',
      initializer: '0xc0c53b8b' + '00'.repeat(32),
      txHash: '0x' + 'a3'.repeat(32),
    },
  ];
  // Confirm the three real proxy artifacts share identical runtime bytecode.
  assert.equal(new Set(specs.map((s) => s.proxyArtifact.deployedBytecode.object)).size, 1);

  const encodeArgs = (implAddr, initHex) => {
    const raw = initHex.slice(2);
    return implAddr.slice(2).padStart(64, '0')
      + '0'.repeat(62) + '40'
      + (raw.length / 2).toString(16).padStart(64, '0')
      + raw.padEnd(Math.ceil(raw.length / 64) * 64, '0');
  };

  const listFile = write('real-proxies.json', specs.map((s) => ({ name: s.name, address: s.proxyAddr })));
  const bindingsFile = write('proxy-bindings.json', specs.map((s) => ({
    role: s.role,
    address: s.proxyAddr,
    implementation: s.implAddr,
    contract: s.contract,
    initializer: s.initializer,
    txHash: s.txHash,
  })));

  const buildFetch = ({ overrideImpl, overrideTxInput, overridePublished } = {}) => {
    const implMap = new Map(specs.map((s) => [s.proxyAddr, overrideImpl?.[s.role] ?? s.implAddr]));
    const codeMap = new Map();
    const txMap = new Map();
    const pubMap = new Map();
    for (const s of specs) {
      codeMap.set(s.proxyAddr, s.proxyArtifact.deployedBytecode.object);
      codeMap.set(s.implAddr, s.implArtifact.deployedBytecode.object);
      txMap.set(s.txHash, {
        to: null,
        input: overrideTxInput?.[s.role] ?? (s.proxyArtifact.bytecode.object + encodeArgs(s.implAddr, s.initializer)),
      });
      pubMap.set(s.proxyAddr, overridePublished?.[s.role] ?? {
        match: 'exact_match',
        compilation: { fullyQualifiedName: s.contract, compilerVersion: s.proxyArtifact.metadata.compiler.version },
      });
      pubMap.set(s.implAddr, {
        match: 'exact_match',
        compilation: { fullyQualifiedName: s.implContract, compilerVersion: s.implArtifact.metadata.compiler.version },
      });
    }
    return async (url, options) => {
      if (url === rpcUrl) {
        const { method, params } = JSON.parse(options.body);
        if (method === 'eth_chainId') return Response.json({ result: '0x64' });
        if (method === 'eth_getStorageAt') {
          const implAddr = implMap.get(params[0])?.slice(2) ?? '';
          return Response.json({ result: '0x' + implAddr.padStart(64, '0') });
        }
        if (method === 'eth_getCode') return Response.json({ result: codeMap.get(params[0]) ?? '0x' });
        if (method === 'eth_getTransactionByHash') return Response.json({ result: txMap.get(params[0]) ?? null });
        throw new Error('Unexpected RPC method: ' + method);
      }
      const address = new URL(url).pathname.split('/').at(-1);
      return Response.json(pubMap.get(address) ?? { match: null });
    };
  };

  // 1. Without bindings, all three proxies fail closed.
  let table = '';
  assert.equal(await main(['--check', listFile], {
    rpcUrl, artifactsDir: 'out', output: (v) => { table = v; }, fetch: buildFetch(),
  }), 1);
  assert.equal(table.match(/Multiple artifacts match runtime bytecode/g)?.length, 3);

  // 2. With verified bindings, all three proxies and their implementations pass.
  assert.equal(await main(['--check', '--bindings', bindingsFile, listFile], {
    rpcUrl, artifactsDir: 'out', output: (v) => { table = v; }, fetch: buildFetch(),
  }), 0);
  assert.equal(table.match(/published/g)?.length, 6);

  // 3. Mismatched implementation slot fails closed.
  assert.equal(await main(['--check', '--bindings', bindingsFile, listFile], {
    rpcUrl, artifactsDir: 'out', output: (v) => { table = v; },
    fetch: buildFetch({ overrideImpl: { core: specs[1].implAddr } }),
  }), 1);
  assert.match(table, /Proxy implementation does not match verified binding/);

  // 4. Mismatched creation initializer input fails closed.
  assert.equal(await main(['--check', '--bindings', bindingsFile, listFile], {
    rpcUrl, artifactsDir: 'out', output: (v) => { table = v; },
    fetch: buildFetch({ overrideTxInput: { sortition: specs[1].proxyArtifact.bytecode.object + '00' } }),
  }), 1);
  assert.match(table, /Proxy creation input does not match verified initializer/);

  // 5. Wrong published FQN for a bound proxy fails closed.
  assert.equal(await main(['--check', '--bindings', bindingsFile, listFile], {
    rpcUrl, artifactsDir: 'out', output: (v) => { table = v; },
    fetch: buildFetch({
      overridePublished: {
        disputeKit: {
          match: 'exact_match',
          compilation: {
            fullyQualifiedName: specs[0].contract,
            compilerVersion: specs[2].proxyArtifact.metadata.compiler.version,
          },
        },
      },
    }),
  }), 1);
  assert.match(table, /published contract mismatch/);
});
