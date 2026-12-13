import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { actor, anvil, cast, expectedCreations, readJson, writeJson } from '../../test/helpers/disputes-anvil.mjs';
import { rpcReader, verifyDeployment } from '../cutover/verify-deployment.mjs';
import { prepareDisputes } from './prepare-disputes.mjs';

const [endpoint, directory, output, voter, keeper] = process.argv.slice(2);
const node = anvil(endpoint, directory);
const operator = voter;
const deployer = voter;
const keepers = [voter, keeper];
const actors = [...new Set([operator, deployer, ...keepers].map((who) => who.toLowerCase()))];
assert(actors.every((who) => /^0x[0-9a-f]{40}$/.test(who) && BigInt(who) !== 0n));
assert.equal(actors.length, 2, 'Use two distinct Keeper addresses');
const zero = '0x' + '0'.repeat(40);
const hex = (number) => '0x' + BigInt(number).toString(16);
const bytes = (string) => '0x' + Buffer.from(string).toString('hex');
const ether = (amount) => String(BigInt(amount) * 10n ** 18n);
const decode = (types, data) => JSON.parse(cast(['abi-decode', '--json', 'f()(' + types + ')', data]));
const voteTypes = 'uint256,uint256,uint256,uint64,uint64,uint8,uint256,uint256,uint64,uint64,uint64,uint8,bytes32';
const actionTypes = 'address,uint256,uint256,uint256,address,bool,bytes,uint256,bool';
const challengeTypes = 'uint256,address,uint64,bytes,uint256,uint8,bool,bool,uint256,uint256';

const ledger = {};
let stage = 'org';
const log = (name, contents) => writeFileSync(resolve(output, name + '.log'), contents);
const record = (name, contents) => writeJson(resolve(output, name + '.json'), contents);
const height = async () => Number(BigInt(await node.call('eth_blockNumber')));
const raw = (to, signature, args = []) =>
  node.call('eth_call', { to, data: cast(['calldata', signature, ...args]) }, 'latest');
const read = async (to, signature, args = [], types = 'uint256') => decode(types, await raw(to, signature, args));
const first = async (...args) => (await read(...args))[0];
const warp = async (seconds) => {
  await node.call('evm_increaseTime', Number(seconds));
  await node.call('anvil_mine', '0x1');
};

async function submit(request) {
  const hash = await node.call('eth_sendTransaction', request);
  await node.call('anvil_mine', '0x1');
  for (let attempt = 0; attempt < 6; attempt++) {
    const receipt = await node.call('eth_getTransactionReceipt', hash);
    if (receipt) {
      if (receipt.status !== '0x1') {
        const { nonce, ...call } = request;
        const message = await node.call('eth_call', call, receipt.blockNumber).catch((error) => error.message);
        throw Error(stage + ' transaction ' + hash + ' reverted: ' + message);
      }
      (ledger[stage] ??= []).push(receipt);
      record('loopback-receipts', ledger);
      return receipt;
    }
    await sleep(650 * (attempt + 1));
  }
  throw Error('Loopback receipt unavailable: ' + hash);
}

function submitEnvelope(tx, gas) {
  const request = { from: tx.from, nonce: hex(tx.nonce), gas: hex(gas), data: tx.input ?? tx.data, value: hex(tx.value ?? 0) };
  if (tx.to) request.to = tx.to;
  return submit(request);
}

async function send(from, to, signature, ...args) {
  return submit({
    from, to, nonce: hex(await node.call('eth_getTransactionCount', from, 'pending')), gas: hex(3_500_000),
    value: '0x0', data: cast(['calldata', signature, ...args]),
  });
}

function forge(script, name, block, vars, args = []) {
  const text = node.forge(script,
    ['--fork-block-number', String(block), '--timeout', '150', '--no-storage-caching', '-vv', ...args], vars);
  log(name, text);
  return text;
}

const forkBlock = await height();
const upstream = await node.call('eth_getBlockByNumber', hex(forkBlock), false);
const gasPrice = BigInt(await node.call('eth_gasPrice'));
for (const who of actors) await node.unlock(who);
await node.call('anvil_setAutomine', false);
const orgManifestBlock = await height();
forge('script/test-org/DeployTestOrg.s.sol:DeployTestOrg', 'org-dry-run', orgManifestBlock, {
  TEST_ORG_CONFIG: 'script/config/test-org.gnosis.json', TEST_ORG_OPERATOR: operator, TEST_ORG_VOTER: voter,
}, ['--sender', operator]);
const manifest = (name) => readJson(resolve(directory, 'broadcast', name + '.s.sol', '100', 'dry-run/run-latest.json'));
const [orgTx, ...extras] = manifest('DeployTestOrg').transactions;
assert.equal(extras.length, 0);
const orgReceipt = await submitEnvelope(orgTx.transaction, 16_000_000);
assert.equal(orgReceipt.contractAddress.toLowerCase(), orgTx.contractAddress.toLowerCase());
const orgNames = ['acl', 'agreement', 'convictionVoting', 'decisionVoting', 'incumbent', 'kernel', 'staking', 'token', 'tokenManager', 'vault'];
const orgValues = await read(orgReceipt.contractAddress, 'deployed()', [], orgNames.map(() => 'address').join(','));
const org = Object.fromEntries(orgNames.map((name, index) => [name, orgValues[index].toLowerCase()]));
const { decisionVoting: decision, agreement, token, staking } = org;
const changeRole = cast(['keccak', 'CHANGE_AGREEMENT_ROLE']);
assert.equal(await first(org.acl, 'getPermissionManager(address,bytes32)', [agreement, changeRole], 'address').then((x) => x.toLowerCase()), decision);
assert.equal(await first(org.kernel, 'hasPermission(address,address,bytes32,bytes)', [decision, agreement, changeRole, '0x'], 'bool'), true);
assert.equal(String(await first(token, 'balanceOf(address)', [voter])), ether(100));
assert.equal(String(await first(token, 'totalSupply()')), ether(100));
assert.equal(String(await first(agreement, 'getCurrentSettingId()')), '1');
record('org', org);
console.log('PASS fresh org, with Decision Voting holding and managing the Agreement permission from creation');

stage = 'randomness';
const rngCode = readJson('out/BlockhashRNG.sol/BlockHashRNG.json').bytecode.object;
const rngArgs = cast(['abi-encode', 'constructor(address,address,uint256)', decision, zero, '30']);
const rngReceipt = await submit({
  from: operator, nonce: hex(await node.call('eth_getTransactionCount', operator, 'pending')),
  gas: hex(2_000_000), value: '0x0', data: rngCode + rngArgs.slice(2),
});
const rng = rngReceipt.contractAddress;
assert.equal(await first(rng, 'owner()', [], 'address').then((x) => x.toLowerCase()), decision);
assert.equal(await first(rng, 'consumer()', [], 'address'), zero);

stage = 'disputes';
const { config, legacy, policy } = prepareDisputes(org, rng, deployer, voter, keeper, directory);
const configFile = resolve(directory, 'config.json');
const addressesFile = resolve(directory, 'addresses.json');
const vars = {
  DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile,
  CUTOVER_LEGACY_CONFIG: resolve(directory, 'legacy.json'), CUTOVER_READINESS_CONFIG: resolve(directory, 'policy.json'),
};
const preDeployBlock = await height();
forge('script/DeployDisputes.s.sol:DeployDisputes', 'disputes-dry-run', preDeployBlock, vars, ['--sender', deployer]);
const expected = manifest('DeployDisputes');
const ordered = [...expected.transactions].sort((a, b) => Number(BigInt(a.transaction.nonce) - BigInt(b.transaction.nonce)));
const names = expectedCreations(config.identity.useOptimisticIdentityRegistry);
const stack = { optimisticIdentityRegistry: zero };
for (const entry of ordered) if (!entry.transaction.to) stack[names.shift()] = entry.contractAddress;
assert.equal(names.length, 0);
assert.equal(Object.keys(stack).length, 19);
writeJson(addressesFile, stack);
const startNonce = BigInt(ordered[0].transaction.nonce);
const broadcast = { transactions: [], receipts: [] };
for (const { transaction } of ordered) {
  const receipt = await submitEnvelope(transaction, 12_000_000);
  broadcast.transactions.push({ hash: receipt.transactionHash });
  broadcast.receipts.push(receipt);
}
const deployTxHashes = broadcast.transactions.map((entry) => entry.hash);
record('stack-broadcast', broadcast);
record('stack-addresses', stack);

const finalizedHeight = async () => {
  await node.call('anvil_mine', '0x2');
  return BigInt((await node.call('eth_getBlockByNumber', 'finalized', false)).number);
};
const verifyAt = async (label, block, mode) => {
  const report = await verifyDeployment({
    rpc: rpcReader(endpoint),
    config,
    legacy,
    addresses: stack,
    policy,
    deployer,
    startNonce,
    txHashes: deployTxHashes,
    endBlock: block,
    mode,
    requireFinalized: true,
  });
  const path = resolve(directory, label + '-verification.json');
  writeJson(path, report);
  return path;
};
const checker = (label, block, mode) => forge('script/CheckDisputes.s.sol:CheckDisputes',
  label + '-checker', block, { ...vars, DISPUTES_CHECK_MODE: mode });
const initialized = await finalizedHeight();
await verifyAt('deployment', initialized, 'pre-setup');
checker('deployment', initialized, 'pre-setup');
console.log('PASS actual DAO-owned Disputes deploy, provenance verification, and pre-setup state check');

stage = 'voter-collateral';
await send(voter, token, 'approve(address,uint256)', staking, ether(4));
await send(voter, staking, 'stake(uint256,bytes)', ether(4), '0x');
await send(voter, staking, 'allowManager(address,uint256,bytes)', agreement, ether(4), '0x');
await send(voter, agreement, 'sign(uint256)', '1');

const votes = [];
async function runVote(phase, mode) {
  stage = phase;
  const block = await finalizedHeight();
  const verification = await verifyAt(phase, block, mode);
  checker(phase, block, mode);
  const reviewText = forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
    phase + '-review-builder', block, { ...vars, CUTOVER_PHASE: phase, CUTOVER_VERIFICATION: verification },
    ['--sig', 'review()']);
  const match = reviewText.match(/^\s*EVMScript\s*\r?\n\s*(0x[0-9a-f]+)\s*\r?\n\s*EVMScript hash\s*\r?\n\s*(0x[0-9a-f]{64})/mi);
  assert(match, 'Builder did not emit a CallsScript for ' + phase);
  const [, script, hash] = match;
  assert.equal(cast(['keccak', script]).toLowerCase(), hash.toLowerCase());
  forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
    phase + '-builder', block, {
      ...vars,
      CUTOVER_PHASE: phase,
      CUTOVER_VERIFICATION: verification,
      CUTOVER_EXPECTED_SCRIPT_HASH: hash.toLowerCase(),
    });
  const id = String(await first(decision, 'votesLength()'));
  await send(voter, decision, 'newVote(bytes,bytes)', script, bytes('Test org rehearsal ' + phase));
  const details = await read(decision, 'getVote(uint256)', [id], voteTypes);
  const settings = await read(decision, 'getSetting(uint256)', [String(details[6])], 'uint64,uint64,uint64,uint64,uint64,uint64,uint64');
  assert.deepEqual([settings[0], settings[3], settings[4], settings[5], settings[6]].map(Number), [600, 0, 60, 60, 60]);
  await send(voter, decision, 'vote(uint256,bool)', id, 'true');
  await warp(Number(settings[0]) + Number(settings[5]) + Number(settings[6]) + 1);
  assert.equal(await first(decision, 'canExecute(uint256)', [id], 'bool'), true);
  // Recheck the real fork state and provenance immediately before execution, just as the reviewer will.
  const executionBlock = await finalizedHeight();
  const execVerification = await verifyAt(phase + '-execution', executionBlock, mode);
  checker(phase + '-execution', executionBlock, mode);
  forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
    phase + '-execution-builder', executionBlock, {
      ...vars,
      CUTOVER_PHASE: phase,
      CUTOVER_VERIFICATION: execVerification,
      CUTOVER_EXPECTED_SCRIPT_HASH: hash.toLowerCase(),
    });
  await send(voter, decision, 'executeVote(uint256,bytes)', id, script);
  writeFileSync(resolve(output, phase + '.hex'), script + '\n');
  votes.push({ phase, id, hash, actionId: details[7], block, executionBlock, settings });
  record('votes', votes);
  console.log('PASS ' + phase + ' through Decision Voting #' + id + ' ' + hash);
}

await runVote('setup', 'pre-setup');
assert.equal(await first(stack.core, 'paused()', [], 'bool'), true);
for (const who of keepers) assert.equal(await first(stack.identityRegistry, 'isVerified(address)', [who], 'bool'), true);
await runVote('enable-staking', 'pre-cutover');
assert.equal(await first(stack.core, 'paused()', [], 'bool'), false);
stage = 'keeper-stake';
await send(voter, token, 'transfer(address,uint256)', keeper, ether(3));
for (const who of keepers) {
  await send(who, token, 'approve(address,uint256)', stack.core, '200000000000000000');
  await send(who, stack.core, 'setStake(uint96,uint256)', '1', '100000000000000000');
  await send(who, stack.core, 'setStake(uint96,uint256)', '2', '100000000000000000');
}
assert.equal(String(await first(stack.sortition, 'totalStaked()')), '400000000000000000');
await runVote('switch-agreement', 'before-agreement-switch');
const postBlock = await height();
await verifyAt('post-cutover', postBlock, 'post-cutover');
checker('post-cutover', postBlock, 'post-cutover');
assert.equal(String(await first(agreement, 'getCurrentSettingId()')), '2');
const setting = await read(agreement, 'getSetting(uint256)', ['2'], 'address,address,string,bytes');
assert.equal(setting[0].toLowerCase(), stack.agreementAdapter.toLowerCase());
assert.deepEqual(setting.slice(1), [zero, config.agreement.title, config.agreement.content]);
assert.equal(await first(agreement, 'getSetting(uint256)', ['1'], 'address,address,string,bytes').then((x) => x.toLowerCase()), org.incumbent);
console.log('PASS post-cutover checker and Agreement setting with the new adapter');

stage = 'agreement-dispute';
await send(voter, agreement, 'sign(uint256)', '2');
await send(voter, token, 'approve(address,uint256)', agreement, ether(2));
await send(keeper, token, 'approve(address,uint256)', agreement, ether(2));
const voteId = String(await first(decision, 'votesLength()'));
await send(voter, decision, 'newVote(bytes,bytes)', '0x00000001', bytes('Test org dispute rehearsal'));
const actionId = String((await read(decision, 'getVote(uint256)', [voteId], voteTypes))[7]);
await send(keeper, agreement, 'challengeAction(uint256,uint256,bool,bytes)', actionId, '0', 'true', bytes('Rehearsal challenge'));
await send(voter, agreement, 'disputeAction(uint256,bool)', actionId, 'true');
const action = await read(agreement, 'getAction(uint256)', [actionId], actionTypes);
assert.equal(String(action[3]), '2');
assert.equal(action[8], true);
const challengeId = String(action[7]);
const challenge = await read(agreement, 'getChallenge(uint256)', [challengeId], challengeTypes);
assert.equal(String(challenge[5]), '2');
const localId = String(await first(stack.agreementAdapter, 'agreementDisputeByCore(uint256)', ['0']));
assert.equal(String(challenge[8]), localId);
stage = 'ruling';
await warp(config.core.minStakingTime);
await send(operator, stack.sortition, 'passPhase()');
await warp(31);
await node.call('anvil_mine', '0x1');
await send(operator, stack.sortition, 'passPhase()');
const draw = await send(operator, stack.core, 'draw(uint256,uint256)', '0', '1');
const topic = cast(['keccak', 'Draw(address,uint256,uint256,uint256)']);
const selected = '0x' + draw.logs.find((entry) => entry.topics[0] === topic).topics[1].slice(-40);
assert(keepers.some((who) => who.toLowerCase() === selected));
await warp(config.human.periods[0]);
await send(operator, stack.core, 'passPeriod(uint256)', '0');
await send(selected, stack.disputeKit, 'castVote(uint256,uint256[],uint256,uint256,string)', '0', '[0]', '1', '0', 'Rehearsal ruling');
for (const period of config.human.periods.slice(2)) {
  await warp(period);
  await send(operator, stack.core, 'passPeriod(uint256)', '0');
}
const ruling = await read(stack.core, 'currentRuling(uint256)', ['0'], 'uint256,bool,bool');
assert.equal(String(ruling[0]), '1');
await send(operator, stack.core, 'executeRuling(uint256)', '0');
await send(operator, agreement, 'resolve(uint256)', localId);
const settled = await read(agreement, 'getChallenge(uint256)', [challengeId], challengeTypes);
assert.equal(String(settled[9]), '3');
assert.equal((await read(agreement, 'getAction(uint256)', [actionId], actionTypes))[8], false);
record('ruling', { voteId, actionId, challengeId, coreDisputeId: 0, localId, selected, ruling, agreementRuling: settled[9] });
console.log('PASS real Agreement challenge, drawn Keeper vote, core ruling 1, and Agreement resolution');

const totals = Object.fromEntries(Object.entries(ledger).map(([label, receipts]) => [label, {
  count: receipts.length,
  gas: String(receipts.reduce((sum, receipt) => sum + BigInt(receipt.gasUsed), 0n)),
  forkCost: String(receipts.reduce((sum, receipt) => sum + BigInt(receipt.gasUsed) * BigInt(receipt.effectiveGasPrice), 0n)),
}]));
const metadata = { forkBlock, forkHash: upstream.hash, preDeployBlock, gasPrice: String(gasPrice), totals };
record('summary', metadata);
record('preview', { chainId: 100, forkOnly: true, org, stack, config, legacy, policy, agreementSetting: 2, rng });
