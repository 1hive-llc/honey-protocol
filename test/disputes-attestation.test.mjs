import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import test from 'node:test';
import { resolve } from 'node:path';
import { attest } from '../script/cutover/attest-deployment.mjs';
import { actor, anvil, cast, deployStack, fixtureConfig, writeJson } from './helpers/disputes-anvil.mjs';

const acceptance = 'acceptOwnership()';
const owners = ['core', 'sortition', 'disputeKit', 'ratesConverter', 'stakeRegistry', 'executor', 'optimisticAdapter', 'contentManager'];
const oneHoney = '1000000000000000000';
const calldata = (...args) => cast(['calldata', ...args]);

test('attests and checks actual deployments through the staged handover', { timeout: 240_000 }, async (t) => {
  mkdirSync('cache/disputes-local', { recursive: true });
  const directory = mkdtempSync('cache/disputes-local/history.');
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const node = anvil(process.env.DISPUTES_LOCAL_ANVIL, directory);
  const operator = actor('Local DAO operator');
  const member = actor('Local Honey holder');
  await node.unlock(operator);
  await node.unlock(member);
  const keeper = node.create(operator, 'DeployDisputes.t.sol/DisputesDaoFixture');
  const config = fixtureConfig();
  config.dao = node.create(operator, 'DeployDisputes.t.sol/DisputesDaoFixture');
  config.guardian = config.dao;
  config.rng = node.create(operator, 'DeployDisputes.t.sol/DisputesRngFixture', 'constructor(address)', config.dao);
  config.agreement.app = node.create(operator, 'DeployDisputes.t.sol/DisputesAgreementFixture',
    'constructor(address,address)', config.dao, config.agreement.previousArbitrator);
  config.honey = node.create(operator, 'MockMiniMeHoney.sol/MockMiniMeHoney', 'constructor(string,string)', 'Synthetic Honey', 'HNY');
  config.wrappedNative = config.honey;
  node.send(operator, [config.honey, 'enableTransfers(bool)', 'true']);
  node.send(operator, [config.honey, 'mint(address,uint256)', keeper, oneHoney]);
  node.send(operator, [config.honey, 'mint(address,uint256)', member, '100000000000000000000']);
  const policy = { keepers: [keeper], minimumKeepers: 1, minimumStake: oneHoney };
  const { addresses: d, scan, check, configFile, addressesFile, policyFile, expected, rederived, preDeployBlock, broadcast } =
    await deployStack(node, directory, config, policy);
  const ownerCall = (target, data, sender = operator) => node.send(sender, [config.dao, 'execute(address,bytes)', target, data]);
  const snapshot = async (run) => {
    const id = await node.call('evm_snapshot');
    try { await run(); } finally { assert.equal(await node.call('evm_revert', id), true); }
  };
  const approveFromCore = () => calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0',
    calldata('approve(address,uint256)', member, '1'));

  await t.test('an honest deployment with no constructor upgrade events passes', async () => {
    assert.match(check('pre-handover'), /Deployer transaction count \| PASS/);
    const report = await scan();
    assert.equal(report.passed, true);
    assert.match(report.outputHash, /^0x[0-9a-f]{64}$/);
    const input = { rpc: node.transport, config, addresses: d, policy, rederived, preDeployBlock,
      broadcast, throughBlock: report.blockNumber };
    const changedInput = structuredClone(expected);
    changedInput.transactions[0].transaction.input = '0x00';
    await assert.rejects(attest({ ...input, expected: changedInput }), /Review manifest differs from the simulated deployment/);
    const changedAddress = structuredClone(expected);
    changedAddress.transactions[0].contractAddress = member;
    await assert.rejects(attest({ ...input, expected: changedAddress }), /different CREATE address/);
    await assert.rejects(scan(Number(BigInt(await node.call('eth_blockNumber'))) + 1), /pinned finalized block/);
  });

  await t.test('the builder verifies the digest of the passing history report', async () => {
    const report = await scan();
    const legacyFile = resolve(directory, 'legacy.json');
    const reportFile = resolve(directory, 'attestation.json');
    writeJson(legacyFile, { acl: config.dao, convictionVoting: config.dao, decisionVoting: config.dao, kernel: config.dao });
    const build = (block = report.blockNumber) => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
      ['--fork-block-number', String(block)], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_ATTESTATION: reportFile, CUTOVER_PHASE: 'handover',
      });
    writeJson(reportFile, { ...report, outputHash: cast(['keccak', 'Different report']) });
    assert.throws(build, /Missing or mismatched deployment attestation/);
    writeJson(reportFile, report);
    // This deployment uses the local DAO fixture. A correct checksum reaches the Gnosis-only check.
    assert.throws(build, /Gnosis DAO and guardian/);
    assert.throws(() => build(report.blockNumber + 1), /Attestation must cover the pinned build block/);
    const laterBlock = await node.call('eth_getBlockByNumber', '0x' + (report.blockNumber + 1).toString(16), false);
    const restamped = { ...report, blockHash: laterBlock.hash };
    restamped.outputHash = cast(['keccak', cast(['abi-encode', 'record(bytes32,uint256,bytes32,bool)',
      restamped.blockHash, String(restamped.blockNumber), restamped.context, 'true'])]);
    writeJson(reportFile, restamped);
    assert.throws(build, /Attestation block hash differs from the pinned block/);
  });

  await t.test('unrelated incoming Honey, delegation and callback deposits are permitted', async () => {
    node.send(member, [config.honey, 'transfer(address,uint256)', d.core, '1']);
    node.send(member, [d.delegationRegistry, 'setDelegate(address,bool)', actor('Local delegate'), 'true']);
    node.send(member, [config.honey, 'approveAndCall(address,uint256,bytes)', d.approveAndCallAdapter, '2', '0x']);
    assert.equal((await scan()).passed, true);
  });

  await t.test('member actions and content challenges are compatible with a paused deployment', async () => {
    const executorBond = String(config.executor.submitterBond);
    node.send(member, [config.honey, 'approve(address,uint256)', d.executor, executorBond]);
    node.send(member, [d.executor, 'scheduleAction(uint256,address[],uint256[],bytes[],string)', '1',
      '[' + config.honey + ']', '[0]', '[' + calldata('balanceOf(address)', member) + ']', 'Read Honey balance']);
    const context = cast(['keccak', 'honey-v2.stake-context.content-challenge']);
    const lock = String(config.content.sideFundingTarget);
    node.send(member, [d.stakeRegistry, 'approveManager(bytes32,address,uint256)', context, d.contentManager, lock]);
    const files = [cast(['keccak', 'Local discussion']), cast(['keccak', 'Moderation request'])];
    const payload = cast(['abi-encode', 'payload((bytes32,bytes32,address,uint256,string))',
      '(' + [...files, keeper, lock, 'Local context'].join(',') + ')']);
    const intent = cast(['abi-encode', 'intent(uint8,bytes)', '1', payload]);
    node.send(member, [config.honey, 'approveAndCall(address,uint256,bytes)', d.approveAndCallAdapter, lock, intent]);
    assert.match(check('pre-handover'), /Core staking paused before cutover \| PASS/);
    assert.equal((await scan()).passed, true);

    node.send(member, [d.executor, 'cancel(uint256)', '1']);
    node.send(operator, [config.honey, 'mint(address,uint256)', operator, lock]);
    node.send(operator, [config.honey, 'approve(address,uint256)', d.stakeRegistry, lock]);
    node.send(operator, [d.stakeRegistry, 'deposit(uint256)', lock]);
    node.send(operator, [d.stakeRegistry, 'approveManager(bytes32,address,uint256)', context, d.contentManager, lock]);
    node.send(operator, [d.contentManager, 'fundRestore(uint256,uint256,string)', '1', lock, 'Response']);
    node.send(operator, [d.contentManager, 'createDispute(uint256,string)', '1', 'Evidence']);
    assert.equal((await scan()).passed, true);
  });

  await t.test('additional deployer authority calls fail attestation and the checker', async () => snapshot(async () => {
    node.send(config.deployer, [d.core, 'changeArbitrableWhitelist(address,bool)', d.agreementAdapter, 'false']);
    await assert.rejects(scan(), /deployer code or nonce/);
    assert.throws(() => check('pre-handover'));
  }));

  const targets = [...owners.map((name) => d[name]), config.rng, d.identityRegistry];
  const calls = [...owners.map(() => calldata(acceptance)), calldata('changeConsumer(address)', d.sortition),
    calldata('verifyIdentity(address,address[])', keeper, '[' + keeper + ']')];
  await t.test('staking activation belongs to a later vote than ownership acceptance', async () => snapshot(async () => {
    const combinedTargets = [...targets, d.core];
    const combinedCalls = [...calls, calldata('unpause()')];
    node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
      '[' + combinedTargets.join(',') + ']', '[' + combinedCalls.join(',') + ']']);
    await assert.rejects(scan(), /Unexpected staking activation/);
    assert.throws(() => check('pre-cutover'));
  }));
  node.send(operator, [config.dao, 'executeBatch(address[],bytes[])', '[' + targets.join(',') + ']', '[' + calls.join(',') + ']']);

  await t.test('the completed handover and enrollment pass with staking still paused', async () => {
    assert.equal(node.read([d.core, 'paused()(bool)']), 'true');
    assert.match(check('pre-cutover'), /Core staking paused before cutover \| PASS/);
    assert.equal((await scan()).passed, true);
  });

  await t.test('stack allowances, later upgrades and unrelated enrollment fail the scan', async () => {
    await snapshot(async () => {
      ownerCall(d.core, approveFromCore());
      await assert.rejects(scan(), /Honey allowance from a stack address/);
    });
    await snapshot(async () => {
      ownerCall(d.sortition, calldata('upgradeToAndCall(address,bytes)', d.sortitionImplementation, '0x'));
      await assert.rejects(scan(), /Unexpected proxy implementation change/);
    });
    await snapshot(async () => {
      ownerCall(d.identityRegistry, calldata('verifyIdentity(address,address[])', member, '[' + member + ']'));
      await assert.rejects(scan(), /Unexpected identity enrollment/);
    });
    await snapshot(async () => {
      ownerCall(d.core, calldata('changeOwner(address)', config.agreement.app));
      await assert.rejects(scan(), /Unexpected ownership nomination/);
    });
  });

  await t.test('activating explicitly and matching actual stake transfers passes', async () => {
    ownerCall(d.core, calldata('unpause()'));
    const actions = [
      calldata('approve(address,uint256)', d.core, oneHoney),
      calldata('setStake(uint96,uint256)', '1', oneHoney),
      calldata('setStake(uint96,uint256)', '1', '500000000000000000'),
    ];
    node.send(operator, [keeper, 'executeBatch(address[],bytes[])',
      '[' + [config.honey, d.core, d.core].join(',') + ']', '[' + actions.join(',') + ']']);
    node.send(member, [config.honey, 'transfer(address,uint256)', d.core, '1']);
    assert.equal((await scan()).passed, true);
    assert.match(check('before-agreement-switch'), /Stake weighting frozen \| PASS/);
    await snapshot(async () => {
      const pay = calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0',
        calldata('transfer(address,uint256)', member, '1'));
      ownerCall(d.core, pay);
      await assert.rejects(scan(), /Unexpected Honey movement/);
    });
  });
});
