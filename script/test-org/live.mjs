import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, readSync, renameSync, writeFileSync } from 'node:fs';
import { relative, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';
import { expectedCreations, rpcReader } from '../cutover/attest-deployment.mjs';
import { prepareDisputes } from './prepare-disputes.mjs';

const { values: options } = parseArgs({ options: {
  operator: { type: 'string' }, deployer: { type: 'string' }, keeper: { type: 'string' },
  voter: { type: 'string' }, 'run-dir': { type: 'string' }, 'rpc-url': { type: 'string' },
  'second-rpc': { type: 'string' }, fork: { type: 'boolean' }, help: { type: 'boolean' },
} });
if (options.help) {
  console.log('Usage: script/test-org/live.sh --operator ALIAS --deployer ALIAS --keeper ALIAS [--voter ALIAS]');
  console.log('  [--run-dir cache/disputes-local/NAME] [--rpc-url URL] [--second-rpc URL]');
  console.log('  For local Anvil only, add --fork and pass impersonated addresses in place of aliases.');
  process.exit(0);
}

const fork = options.fork ?? false;
assert(fork || process.stdin.isTTY, 'Run the live driver in a terminal to confirm each broadcast');
const endpoint = options['rpc-url'] ?? 'https://rpc.gnosischain.com';
const second = options['second-rpc'] ?? (fork ? endpoint : 'https://gnosis.gateway.tenderly.co');
const loopback = /^http:\/\/127\.0\.0\.1:\d+$/;
assert(fork ? loopback.test(endpoint) && loopback.test(second) : endpoint !== second,
  'Fork transactions require loopback RPCs. A live review requires two different RPCs.');
const dir = resolve(options['run-dir'] ?? 'cache/disputes-local/test-org-live');
assert(relative(resolve('cache/disputes-local'), dir).match(/^[\w.-]+$/)
  && !['.', '..'].includes(relative(resolve('cache/disputes-local'), dir)), 'Use a named directory under cache/disputes-local');
for (const role of ['operator', 'deployer', 'keeper']) assert(options[role], 'Missing --' + role);
options.voter ??= options.operator;

const zero = '0x' + '0'.repeat(40);
const hex = (n) => '0x' + BigInt(n).toString(16);
const ether = (n) => String(BigInt(n) * 10n ** 18n);
const bytes = (s) => '0x' + Buffer.from(s).toString('hex');
const readJson = (file) => JSON.parse(readFileSync(file, 'utf8'));
const file = (name) => resolve(dir, name);
const get = (name) => readJson(file(name));
function put(name, value) {
  const path = file(name);
  writeFileSync(path + '.tmp', JSON.stringify(value, (_, v) => typeof v === 'bigint' ? JSON.rawJSON(String(v)) : v, 2) + '\n', { mode: 0o600 });
  renameSync(path + '.tmp', path);
}
const sh = (s) => "'" + String(s).replaceAll("'", "'\\''") + "'";
const command = (...argv) => argv.map(sh).join(' ');
const run = (program, args, env = {}) => execFileSync(program, args, {
  encoding: 'utf8', stdio: ['inherit', 'pipe', 'inherit'], maxBuffer: 16 * 1024 * 1024,
  env: { ...process.env, ...env },
}).trim();
const cast = (...args) => run('cast', args);
const address = (s) => {
  assert(/^0x[0-9a-f]{40}$/i.test(s) && BigInt(s), 'Expected a nonzero public address');
  return s.toLowerCase();
};
const identities = Object.fromEntries([...new Set(['operator', 'deployer', 'keeper', 'voter'].map((role) => options[role]))]
  .map((alias) => [alias, address(fork ? alias : cast('wallet', 'address', '--account', alias))]));
const signers = Object.fromEntries(['operator', 'deployer', 'keeper', 'voter']
  .map((role) => [role, { alias: options[role], address: identities[options[role]] }]));
const { operator, deployer, keeper, voter } = signers;
assert(new Set([operator.address, deployer.address, keeper.address]).size === 3
  && ![deployer.address, keeper.address].includes(voter.address), 'Use a dedicated deployer and a distinct second Keeper');

const rpc = rpcReader(endpoint, fork ? 0 : 500);
const call = async (method, ...params) => (await rpc([[method, params]]))[0];
const block = (number = 'latest', full = false) => call('eth_getBlockByNumber', number, full);
const number = (b) => Number(BigInt(b.number));
const latest = async () => number(await block());
const timestamp = async () => Number(BigInt((await block()).timestamp));
const nonce = async (who, tag = 'latest') => Number(BigInt(await call('eth_getTransactionCount', who, tag)));
const calldata = (sig, ...args) => cast('calldata', sig, ...args.map(String));
const read = async (to, sig, args, types) =>
  JSON.parse(cast('abi-decode', '--json', 'f()(' + types + ')',
    await call('eth_call', { to, data: calldata(sig, ...args) }, 'latest')));
const first = async (to, sig, args = [], types = 'uint256') => (await read(to, sig, args, types))[0];
assert.equal(BigInt(await call('eth_chainId')), 100n, 'Expected chain 100');
mkdirSync(dir, { recursive: true, mode: 0o700 });
const lock = file('driver.lock');
try {
  mkdirSync(lock);
} catch (error) {
  if (error.code !== 'EEXIST') throw error;
  let pid;
  try { pid = Number(readFileSync(resolve(lock, 'pid'), 'utf8')); } catch { /* A writer may be starting. */ }
  assert(pid > 0, 'The run directory is locked. Check for another driver before removing the lock.');
  let alive = true;
  try { process.kill(pid, 0); } catch (probe) { if (probe.code === 'ESRCH') alive = false; }
  assert(!alive, 'Another driver is running in this directory');
  run('rm', ['-r', lock]);
  mkdirSync(lock);
}
writeFileSync(resolve(lock, 'pid'), String(process.pid));
process.on('exit', () => { spawnSync('rm', ['-r', lock]); });
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => process.exit(signal === 'SIGINT' ? 130 : 143));

const scope = {
  endpoint, second, fork, signers,
  revision: run('git', ['rev-parse', 'HEAD']),
  chainAnchor: (await block('0x0')).hash,
};
const journal = existsSync(file('progress.json')) ? get('progress.json') : { scope, transactions: {}, review: {} };
assert.deepEqual(journal.scope, scope, 'Run directory belongs to another chain, checkout, or set of signers');
const save = () => put('progress.json', journal);
save();

class Halt extends Error {}
function confirm(question) {
  console.log(question + ' [y]');
  const char = Buffer.alloc(1);
  let answer = '';
  for (;;) {
    if (!readSync(0, char, 0, 1, null)) throw new Halt('Stopped at confirmation. Resume with the same command.');
    if (char[0] === 10) break;
    answer += char.toString();
  }
  if (answer.trim() !== 'y') throw new Halt('Stopped before sending. Resume with the same command.');
}

function sameEnvelope(expected, actual) {
  return expected.from === actual.from?.toLowerCase() && BigInt(expected.nonce) === BigInt(actual.nonce)
    && expected.to === (actual.to?.toLowerCase() ?? null) && expected.data === actual.input?.toLowerCase()
    && BigInt(expected.value) === BigInt(actual.value);
}

async function settle(entry) {
  for (;;) {
    if (entry.hash) {
      const receipt = await call('eth_getTransactionReceipt', entry.hash);
      if (receipt) {
        assert(sameEnvelope(entry.envelope, await call('eth_getTransactionByHash', entry.hash)), 'Receipt envelope differs from approval');
        assert.equal(receipt.status, '0x1', 'Transaction reverted: ' + entry.hash);
        assert.equal(receipt.blockHash, (await block(receipt.blockNumber)).hash, 'Transaction lost its canonical block');
        entry.receipt = receipt;
        save();
        return receipt;
      }
      const known = await call('eth_getTransactionByHash', entry.hash);
      const mined = await nonce(entry.envelope.from);
      if (!known && mined > entry.envelope.nonce) {
        delete entry.hash;
        save();
        continue;
      }
      if (!known && await nonce(entry.envelope.from, 'pending') === entry.envelope.nonce) {
        delete entry.hash;
        save();
        return null;
      }
    } else if (await nonce(entry.envelope.from) > entry.envelope.nonce) {
      // Recover a send that reached the node before its response was journaled.
      const tip = await latest();
      for (let i = entry.start; i <= tip; ++i) {
        const found = (await block(hex(i), true)).transactions.find((tx) =>
          tx.from.toLowerCase() === entry.envelope.from && BigInt(tx.nonce) === BigInt(entry.envelope.nonce));
        if (found) {
          assert(sameEnvelope(entry.envelope, found), 'A different transaction used the planned nonce');
          entry.hash = found.hash;
          save();
          break;
        }
      }
      assert(entry.hash, 'Could not locate the transaction at the planned nonce');
      continue;
    } else if (await nonce(entry.envelope.from, 'pending') === entry.envelope.nonce) {
      return null;
    }
    console.log('Awaiting receipt at nonce ' + entry.envelope.nonce + ' from ' + entry.envelope.from);
    await sleep(fork ? 250 : 7000);
  }
}

async function send(id, summary, signer, target, data, plan = {}) {
  let entry = journal.transactions[id];
  if (entry) {
    assert.deepEqual(entry.envelope, { from: signer.address, to: target?.toLowerCase() ?? null,
      data: data.toLowerCase(), value: hex(plan.value ?? 0), nonce: plan.nonce ?? entry.envelope.nonce });
    if (entry.receipt) {
      const current = await call('eth_getTransactionReceipt', entry.hash);
      assert(current?.blockHash === entry.receipt.blockHash && current.status === '0x1', 'A completed transaction left the chain');
      console.log('Completed ' + summary + ' ' + entry.hash);
      return entry.receipt;
    }
    const recovered = await settle(entry);
    if (recovered) {
      console.log('Recovered ' + summary + ' ' + entry.hash);
      return recovered;
    }
  } else {
    const next = await nonce(signer.address, 'pending');
    assert.equal(next, await nonce(signer.address), 'Wait for the signer’s pending transactions first');
    if (plan.nonce !== undefined) assert.equal(plan.nonce, next, 'Signer nonce differs from the deployment plan');
    entry = { start: await latest(), envelope: {
      from: signer.address, to: target?.toLowerCase() ?? null, data: data.toLowerCase(), value: hex(plan.value ?? 0), nonce: next,
    } };
    journal.transactions[id] = entry;
    save();
  }
  const { nonce: txNonce, to, value, from } = entry.envelope;
  const request = { from, value, data: entry.envelope.data, ...(to ? { to } : {}) };
  const estimated = BigInt(await call('eth_estimateGas', request, 'latest'));
  const limit = BigInt((await block()).gasLimit);
  assert(estimated <= limit, 'Estimated gas exceeds the chain block limit');
  const padded = estimated * 12n / 10n;
  const gas = padded < limit ? padded : limit;
  const pot = to ?? ('contract creation at ' + cast('compute-address', from, '--nonce', String(txNonce)).split(/\s+/).at(-1));
  console.log(summary);
  console.log('  Signer ' + signer.alias + ' (' + from + ')');
  console.log('  Destination ' + pot + ' | Value ' + BigInt(value) + ' wei xDAI'
    + ' | Estimated gas ' + estimated + ' | Gas limit ' + gas);
  confirm('Broadcast this transaction?');
  assert.equal(await nonce(from, 'pending'), txNonce, 'Signer nonce changed while waiting for confirmation');
  if (fork) {
    entry.hash = await call('eth_sendTransaction', { ...request, gas: hex(gas), nonce: hex(txNonce) });
  } else {
    const args = ['send', '--async', '--rpc-url', endpoint, '--account', signer.alias, '--from', from,
      '--nonce', String(txNonce), '--value', value, '--gas-limit', String(gas)];
    entry.hash = cast(...args, ...(to ? ['--data', entry.envelope.data, to] : ['--create', entry.envelope.data]));
  }
  assert(/^0x[0-9a-f]{64}$/i.test(entry.hash), 'Expected RPC transaction hash');
  save();
  if (fork) await call('anvil_mine', '0x1');
  return settle(entry);
}

const transact = (id, label, signer, to, sig, ...args) => send(id, label, signer, to, calldata(sig, ...args));
async function waitFor(label, ready) {
  if (await ready()) return;
  console.log('Waiting for ' + label);
  do { await sleep(fork ? 250 : 12000); } while (!await ready());
}
const waitTime = (label, time) => waitFor(label, async () => (await timestamp()) >= time);
const timeAt = async (receipt) => Number(BigInt((await block(receipt.blockNumber)).timestamp));
const pinned = async () => number(await block('finalized'));

function forge(script, at, env, args = []) {
  return run('forge', ['script', script, '--rpc-url', endpoint, '--fork-block-number', String(at),
    '--rpc-timeout', '120', '--no-storage-caching', '--compute-units-per-second', '100', '-vv', ...args], env);
}
const manifest = (folder, script) => file(folder + '/' + script + '.s.sol/100/dry-run/run-latest.json');
const sorted = (plan) => [...plan.transactions].sort((a, b) => Number(BigInt(a.transaction.nonce) - BigInt(b.transaction.nonce)));
function summary(entry, name, methods) {
  if (!entry.transaction.to) return 'Deploy ' + name;
  const selector = (entry.transaction.input ?? entry.transaction.data).slice(2, 10);
  const signature = entry.function ?? methods?.get(selector);
  if (!signature) return 'Configure ' + name + ' (selector 0x' + selector + ')';
  const method = signature.split('(')[0].replace(/[A-Z]/g, (letter) => ' ' + letter.toLowerCase())
    .replaceAll('court', 'policy').replaceAll('juror', 'Keeper');
  const label = {
    'change pinakion': 'Set the staking token to TESTHNY',
    'change owner': 'Nominate Decision Voting as owner',
    'transfer ownership': 'Nominate Decision Voting as owner',
  }[method];
  return (label ?? method[0].toUpperCase() + method.slice(1)) + ' on ' + name;
}
async function deploy(id, item, signer, name = item.contractName, methods) {
  const tx = item.transaction;
  assert.equal(tx.from.toLowerCase(), signer.address);
  const receipt = await send(id, summary(item, name, methods), signer, tx.to, tx.input ?? tx.data, {
    nonce: Number(BigInt(tx.nonce)), value: tx.value,
  });
  if (!tx.to) assert.equal(receipt.contractAddress.toLowerCase(), item.contractAddress.toLowerCase(), 'Unexpected deployment address');
  return receipt;
}

function reviewer(label, lines) {
  console.log('Reviewer commands for ' + label);
  console.log('BEGIN REVIEW COMMANDS');
  for (const line of lines) console.log(line);
  console.log('END REVIEW COMMANDS');
  confirm('Reviewer finished ' + label + '?');
}

const paths = {
  DISPUTES_CONFIG: file('config.json'), DISPUTES_ADDRESSES: file('addresses.json'),
  CUTOVER_LEGACY_CONFIG: file('legacy.json'), CUTOVER_READINESS_CONFIG: file('policy.json'),
};
const exportsFor = (vars) => Object.entries({ ...vars, ETH_RPC_TIMEOUT: '120' }).map(([key, value]) => 'export ' + key + '=' + sh(value));
const checkerScript = 'script/CheckDisputes.s.sol:CheckDisputes';
const deployScript = 'script/DeployDisputes.s.sol:DeployDisputes';
const checkCommand = (mode, at, log) => command('env', 'DISPUTES_CHECK_MODE=' + mode, 'forge', 'script',
  checkerScript, '--rpc-url', endpoint, '--fork-block-number', at, '--no-storage-caching', '-vv') + ' > ' + sh(log);
function checked(log) {
  const output = readFileSync(log, 'utf8');
  assert(output.includes('Script ran successfully.') && output.includes('| Check | Result |') && !output.includes('| FAIL |'),
    'Reviewer checker did not pass: ' + log);
}

async function reviewVote(label, mode, phase) {
  const at = await pinned();
  const base = label + '-' + at;
  const report = file(base + '-attestation.json');
  const comparison = file(base + '-second-rpc.json');
  const checks = file(base + '-checker.log');
  const scanner = ['node', fork ? 'script/test-org/attest-fork.mjs' : 'script/cutover/attest-deployment.mjs', paths.DISPUTES_CONFIG, paths.DISPUTES_ADDRESSES,
    paths.CUTOVER_READINESS_CONFIG, manifest('reviewer', 'DeployDisputes'), file('deployment-broadcast.json'),
    journal.preDeployBlock, at];
  if (fork) scanner.push(manifest('fork-archive', 'DeployDisputes'));
  reviewer(label, ['set -e', ...exportsFor(paths),
    command('env', 'DISPUTES_ATTEST_RPC=' + endpoint, ...scanner) + ' > ' + sh(report),
    command('env', 'DISPUTES_ATTEST_RPC=' + second, ...scanner) + ' > ' + sh(comparison),
    command('cmp', report, comparison), checkCommand(mode, at, checks)]);
  const a = readJson(report);
  assert.deepEqual(a, readJson(comparison), 'Independent RPC reports differ');
  assert(a.passed && a.blockNumber === at && a.blockHash === (await block(hex(at))).hash, 'Expected attestation for this review block');
  checked(checks);
  const result = forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover', at, {
    ...paths, CUTOVER_ATTESTATION: report, CUTOVER_PHASE: phase,
  });
  writeFileSync(file(base + '-builder.log'), result + '\n');
  const match = result.match(/^\s*EVMScript\s*\n\s*(0x[0-9a-f]+)\s*\n\s*EVMScript hash\s*\n\s*(0x[0-9a-f]{64})/mi);
  assert(match && cast('keccak', match[1]).toLowerCase() === match[2].toLowerCase(), 'Invalid EVMScript builder output');
  console.log('Reviewed calls for ' + label + '\n' + result.split('== Logs ==').at(-1).trim());
  return match[1];
}

const withLog = (receipt, target, event) => {
  const topic = cast('keccak', event).toLowerCase();
  const match = receipt.logs.find((log) => log.address.toLowerCase() === target.toLowerCase() && log.topics[0] === topic);
  assert(match, 'Missing ' + event + ' in ' + receipt.transactionHash);
  return match;
};

async function main() {
  const orgPlan = manifest('operator', 'DeployTestOrg');
  if (!existsSync(orgPlan)) {
    const env = {
      TEST_ORG_CONFIG: 'script/config/test-org.gnosis.json', TEST_ORG_OPERATOR: operator.address,
      TEST_ORG_VOTER: voter.address, FOUNDRY_BROADCAST: file('operator'),
    };
    forge('script/test-org/DeployTestOrg.s.sol:DeployTestOrg', await latest(), env, ['--sender', operator.address]);
  }
  const [orgTx, ...extra] = sorted(readJson(orgPlan));
  assert.equal(extra.length, 0, 'Expected one org transaction');
  const orgReceipt = await deploy('org', orgTx, operator);
  const names = ['acl', 'agreement', 'convictionVoting', 'decisionVoting', 'incumbent', 'kernel', 'staking', 'token', 'tokenManager', 'vault'];
  const values = await read(orgReceipt.contractAddress, 'deployed()', [], names.map(() => 'address').join(','));
  const org = Object.fromEntries(names.map((name, i) => [name, address(values[i])]));
  put('org.json', org);
  const { decisionVoting: decision, agreement, staking, token } = org;
  const role = cast('keccak', 'CHANGE_AGREEMENT_ROLE');
  assert.equal(address(await first(org.acl, 'getPermissionManager(address,bytes32)', [agreement, role], 'address')), decision);
  assert.equal(await first(org.kernel, 'hasPermission(address,address,bytes32,bytes)', [decision, agreement, role, '0x'], 'bool'), true);

  run('forge', ['build', 'vendor/kleros-v2/contracts/src/rng/BlockhashRNG.sol']);
  const rngCode = readJson('out/BlockhashRNG.sol/BlockHashRNG.json').bytecode.object;
  const rngArgs = cast('abi-encode', 'constructor(address,address,uint256)', decision, zero, '30');
  const rngReceipt = await send('randomness', 'Deploy the DAO-owned randomness provider', operator, null, rngCode + rngArgs.slice(2));
  const rng = address(rngReceipt.contractAddress);
  const { config, legacy, policy } = prepareDisputes(org, rng, deployer.address, voter.address, keeper.address, dir);
  if (journal.preDeployBlock === undefined) {
    await waitFor('randomness deployment finality', async () => (await pinned()) >= Number(BigInt(rngReceipt.blockNumber)));
    // Latest avoids Anvil's historical-state fallback for addresses still empty in the fork.
    // The live pre-deploy block is independently finalized before the reviewer pins it.
    journal.preDeployBlock = fork ? await latest() : await pinned();
    assert.equal(await nonce(deployer.address, hex(journal.preDeployBlock)), 0, 'Disputes deployer must start with nonce zero');
    save();
  }
  const ownPlan = manifest('deployer', 'DeployDisputes');
  const trustedPlan = manifest('reviewer', 'DeployDisputes');
  if (!existsSync(ownPlan)) forge(deployScript, journal.preDeployBlock, { ...paths, FOUNDRY_BROADCAST: file('deployer') },
    ['--sender', deployer.address]);
  if (!journal.review.dryRun) {
    const independent = ['forge', 'script', deployScript, '--rpc-url', endpoint, '--fork-block-number',
      journal.preDeployBlock, '--sender', deployer.address, '--no-storage-caching', '-vv'];
    const commands = ['set -e', ...exportsFor(paths), command('env', 'FOUNDRY_BROADCAST=' + file('reviewer'), ...independent)];
    if (fork) commands.push(command('env', 'FOUNDRY_BROADCAST=' + file('fork-archive'), ...independent));
    reviewer('independent deployment dry-run', commands);
    const shape = (plan) => sorted(plan).map(({ transaction: tx, contractAddress }) => [
      tx.from.toLowerCase(), Number(BigInt(tx.nonce)), tx.to?.toLowerCase() ?? null, tx.input ?? tx.data,
      hex(tx.value ?? 0), contractAddress?.toLowerCase(),
    ]);
    assert.deepEqual(shape(readJson(trustedPlan)), shape(readJson(ownPlan)), 'Reviewer deployment plan differs');
    journal.review.dryRun = true;
    save();
  }
  const receipts = [];
  const stack = { optimisticIdentityRegistry: zero };
  const keys = expectedCreations(config.identity.useOptimisticIdentityRegistry);
  const entries = sorted(readJson(ownPlan));
  const proxyNames = { core: 'Disputes core proxy', sortition: 'sortition proxy', disputeKit: 'Classic dispute kit proxy' };
  const methods = new Map(['KlerosCore', 'SortitionModule', 'DisputeKitClassic'].flatMap((name) =>
    Object.entries(readJson('out/' + name + '.sol/' + name + '.json').methodIdentifiers)
      .map(([signature, selector]) => [selector, signature])));
  const targets = new Map();
  for (const [i, item] of entries.entries()) {
    const key = item.transaction.to ? undefined : keys.shift();
    const name = proxyNames[key] ?? targets.get(item.transaction.to?.toLowerCase()) ?? item.contractName;
    const receipt = await deploy('stack-' + i, item, deployer, name, methods);
    if (key) {
      stack[key] = address(receipt.contractAddress);
      targets.set(stack[key], name);
    }
    receipts.push(receipt);
  }
  assert.equal(keys.length, 0);
  put('addresses.json', stack);
  put('deployment-broadcast.json', { transactions: receipts.map((r) => ({ hash: r.transactionHash })), receipts });
  await waitFor('Disputes deployment finality', async () => (await pinned()) >= Number(BigInt(receipts.at(-1).blockNumber)));

  await transact('collateral-approve', 'Approve the org’s collateral staking deposit', voter, token, 'approve(address,uint256)', staking, ether(4));
  await transact('collateral-stake', 'Deposit 4 TESTHNY for Agreement action collateral', voter, staking, 'stake(uint256,bytes)', ether(4), '0x');
  await transact('collateral-manager', 'Authorize Agreement to lock action collateral', voter, staking, 'allowManager(address,uint256,bytes)', agreement, ether(4), '0x');
  await transact('sign-old', 'Sign Agreement setting 1', voter, agreement, 'sign(uint256)', 1);

  const voteEvent = 'StartVote(uint256,address,bytes,bytes)';
  const voteId = (receipt) => String(BigInt(withLog(receipt, decision, voteEvent).topics[1]));
  async function vote(n, phase, mode, description) {
    const label = 'vote-' + n;
    const current = journal.transactions[label + '-submit'];
    if (!current?.receipt && !(current && await settle(current))) {
      const script = await reviewVote(label + '-submission', mode, phase);
      if (current) assert.equal(script, journal[label], 'Reviewed payload differs from the planned transaction');
      journal[label] = script;
    }
    const script = journal[label];
    const submission = await transact(label + '-submit', 'Submit vote ' + n + ' — ' + description,
      voter, decision, 'newVote(bytes,bytes)', script, bytes(description));
    const id = voteId(submission);
    await transact(label + '-support', 'Vote yes on Decision Voting proposal ' + id, voter, decision, 'vote(uint256,bool)', id, true);
    const pending = journal.transactions[label + '-execute'];
    if (!pending?.receipt && !(pending && await settle(pending))) {
      await waitFor('Decision Voting proposal ' + id + ' to become executable',
        () => first(decision, 'canExecute(uint256)', [id], 'bool'));
      assert.equal(await reviewVote(label + '-execution', mode, phase), script, 'Reviewed payload differs from the voted bytes');
    }
    const execution = await transact(label + '-execute', 'Execute vote ' + n + ' — ' + description,
      voter, decision, 'executeVote(uint256,bytes)', id, script);
    await waitFor('vote ' + n + ' finality', async () => (await pinned()) >= Number(BigInt(execution.blockNumber)));
  }
  await vote(1, 'handover', 'pre-handover', 'Accept ownership, authorize randomness, and enroll both Keepers while staking stays paused');
  await vote(2, 'enable-staking', 'pre-cutover', 'Enable Disputes staking');
  await transact('keeper-funds', 'Send 3 TESTHNY to the second Keeper', voter, token, 'transfer(address,uint256)', keeper.address, ether(3));
  const stake = '100000000000000000';
  for (const who of [voter, keeper]) {
    await transact('approve-core-' + who.address, 'Approve 0.1 TESTHNY for Keeper stake', who, token, 'approve(address,uint256)', stack.core, stake);
    await transact('stake-' + who.address, 'Stake 0.1 TESTHNY under policy 1', who, stack.core, 'setStake(uint96,uint256)', 1, stake);
  }
  const latestStake = journal.transactions['stake-' + keeper.address].receipt;
  await waitFor('Keeper stake finality', async () => (await pinned()) >= Number(BigInt(latestStake.blockNumber)));
  await vote(3, 'switch-agreement', 'before-agreement-switch', 'Check Keeper readiness and switch new Agreement actions to Disputes');
  if (!journal.review.postCutover) {
    const at = await pinned();
    const log = file('post-cutover-checker.log');
    reviewer('post-cutover check', ['set -e', ...exportsFor(paths), checkCommand('post-cutover', at, log)]);
    checked(log);
    journal.review.postCutover = true;
    save();
  }
  assert.equal(String(await first(agreement, 'getCurrentSettingId()')), '2');

  await transact('sign-new', 'Re-sign Agreement setting 2', voter, agreement, 'sign(uint256)', 2);
  for (const who of [voter, keeper]) {
    await transact('approve-agreement-' + who.address, 'Approve TESTHNY for Agreement collateral and fees', who, token, 'approve(address,uint256)', agreement, ether(2));
  }
  const testVote = await transact('demo-vote', 'Submit a no-op decision for the challenge rehearsal', voter,
    decision, 'newVote(bytes,bytes)', '0x00000001', bytes('Agreement challenge rehearsal'));
  const details = await read(decision, 'getVote(uint256)', [voteId(testVote)], 'uint256,uint256,uint256,uint64,uint64,uint8,uint256,uint256,uint64,uint64,uint64,uint8,bytes32');
  const action = String(details[7]);
  await transact('challenge', 'Challenge the no-op decision through Agreement', keeper,
    agreement, 'challengeAction(uint256,uint256,bool,bytes)', action, 0, true, bytes('Rehearsal challenge'));
  const dispute = await transact('open-dispute', 'Open the Agreement Dispute', voter, agreement, 'disputeAction(uint256,bool)', action, true);
  const created = withLog(dispute, stack.agreementAdapter, 'DisputeCreated(uint256,uint256,bytes)');
  const [adapterId, coreId] = created.topics.slice(1).map((topic) => String(BigInt(topic)));

  if (!journal.transactions['request-randomness']?.receipt)
    await waitTime('the minimum staking phase', await timeAt(dispute) + config.core.minStakingTime);
  const request = await transact('request-randomness', 'Request randomness for Keeper drawing', operator, stack.sortition, 'passPhase()');
  if (!journal.transactions['drawing-phase']?.receipt)
    await waitTime('randomness availability', await timeAt(request) + 30);
  await transact('drawing-phase', 'Start the drawing phase', operator, stack.sortition, 'passPhase()');
  const draw = await transact('draw', 'Draw one Keeper for the Agreement Dispute', operator, stack.core, 'draw(uint256,uint256)', coreId, 1);
  const drawLog = withLog(draw, stack.core, 'Draw(address,uint256,uint256,uint256)');
  const drawn = address('0x' + drawLog.topics[1].slice(-40));
  const drawnKeeper = [voter, keeper].find((who) => who.address === drawn);
  assert(drawnKeeper, 'The drawn Keeper is outside the rehearsal');
  if (!journal.transactions['voting-period']?.receipt)
    await waitTime('the evidence period', await timeAt(dispute) + config.human.periods[0]);
  const voting = await transact('voting-period', 'Open the Dispute voting period', operator, stack.core, 'passPeriod(uint256)', coreId);
  await transact('keeper-ruling', 'Cast the drawn Keeper’s ruling in favor of the action', drawnKeeper, stack.disputeKit,
    'castVote(uint256,uint256[],uint256,uint256,string)', coreId, '[0]', 1, 0, 'Rehearsal ruling');
  if (!journal.transactions['appeal-period']?.receipt)
    await waitTime('the Dispute voting period to end', await timeAt(voting) + config.human.periods[2]);
  const appeal = await transact('appeal-period', 'Open the Dispute appeal period', operator, stack.core, 'passPeriod(uint256)', coreId);
  if (!journal.transactions['final-period']?.receipt)
    await waitTime('the Dispute appeal period to end', await timeAt(appeal) + config.human.periods[3]);
  await transact('final-period', 'End the Dispute appeal period', operator, stack.core, 'passPeriod(uint256)', coreId);
  assert.equal(String(await first(stack.core, 'currentRuling(uint256)', [coreId], 'uint256,bool,bool')), '1');
  await transact('execute-ruling', 'Deliver the Disputes ruling to the Agreement adapter', operator, stack.core, 'executeRuling(uint256)', coreId);
  await transact('resolve', 'Resolve the Agreement challenge', operator, agreement, 'resolve(uint256)', adapterId);
  const outcome = await read(agreement, 'getAction(uint256)', [action], 'address,uint256,uint256,uint256,address,bool,bytes,uint256,bool');
  assert.equal(outcome[8], false, 'Agreement action still challenged');
  const result = await read(agreement, 'getChallenge(uint256)', [String(outcome[7])], 'uint256,address,uint64,bytes,uint256,uint8,bool,bool,uint256,uint256');
  assert.equal(String(result[9]), '3', 'Expected the Agreement allow ruling');
  put('preview.json', { chainId: 100, forkOnly: fork, org, stack, config, legacy, policy, rng,
    agreementSetting: 2, rehearsal: { action, coreId, adapterId, drawn, agreementRuling: result[9] } });
  console.log('Rehearsal passed. Preview handoff ' + file('preview.json'));
}

try {
  await main();
} catch (error) {
  if (!(error instanceof Halt)) throw error;
  console.error(error.message);
  process.exitCode = 2;
}
