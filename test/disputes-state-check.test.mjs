import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import test from 'node:test';
import { resolve } from 'node:path';
import { actor, anvil, cast, deployStack, fixtureConfig, writeJson } from './helpers/disputes-anvil.mjs';
import { rpcReader, verifyDeployment } from '../script/cutover/verify-deployment.mjs';

const oneHoney = '1000000000000000000';
const zero = '0x' + '0'.repeat(40);
const calldata = (...args) => cast(['calldata', ...args]);

function privilegedCalls(config, d) {
  const periods = '[' + config.human.periods.map(String).join(',') + ']';
  const coreParams = '[' + [config.human.minStake, config.human.alpha, config.human.feePerKeeper, config.human.keepersForAppealJump].map(String).join(',') + ']';
  const branching = cast(['abi-encode', 'f(uint256)', String(config.core.treeBranching)]);
  const contentContext = cast(['keccak', 'honey-v2.stake-context.content-challenge']);
  const coreInit = calldata(
    'initialize(address,address,address,address,address,bool,uint256[4],uint256[4],bytes,address,address,address,address)',
    config.deployer, config.deployer, config.honey, zero, d.disputeKit, 'false',
    coreParams, periods, branching, d.sortition, config.wrappedNative, zero, d.ratesConverter,
  );
  const sortitionInit = calldata(
    'initialize(address,address,uint256,uint256,address,uint256,uint256)',
    config.deployer, d.core, '1', '1', config.rng, oneHoney, oneHoney,
  );
  const kitInit = calldata('initialize(address,address,address)', config.deployer, d.core, config.wrappedNative);

  return [
    // KlerosCore proxy and implementation
    ['core.initialize', d.core, coreInit],
    ['coreImpl.initialize', d.coreImplementation, coreInit],
    ['core.upgradeToAndCall', d.core, calldata('upgradeToAndCall(address,bytes)', d.coreImplementation, '0x')],
    ['coreImpl.upgradeToAndCall', d.coreImplementation, calldata('upgradeToAndCall(address,bytes)', d.coreImplementation, '0x')],
    ['core.changeOwner', d.core, calldata('changeOwner(address)', config.dao)],
    ['core.acceptOwnership', d.core, calldata('acceptOwnership()')],
    ['core.changeGuardian', d.core, calldata('changeGuardian(address)', config.deployer)],
    ['core.pause', d.core, calldata('pause()')],
    ['core.unpause', d.core, calldata('unpause()')],
    ['core.pauseArbitration', d.core, calldata('pauseArbitration()')],
    ['core.unpauseArbitration', d.core, calldata('unpauseArbitration(uint256)', '60')],
    ['core.executeOwnerProposal', d.core, calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0', '0x')],
    ['core.changePinakion', d.core, calldata('changePinakion(address)', config.honey)],
    ['core.changeJurorProsecutionModule', d.core, calldata('changeJurorProsecutionModule(address)', config.deployer)],
    ['core.changeRatesConverter', d.core, calldata('changeRatesConverter(address)', d.ratesConverter)],
    ['core.changeSortitionModule', d.core, calldata('changeSortitionModule(address)', d.sortition)],
    ['core.addNewDisputeKit', d.core, calldata('addNewDisputeKit(address)', d.disputeKit)],
    ['core.createCourt', d.core, calldata(
      'createCourt(uint96,bool,uint256,uint256,uint256,uint256,uint256[4],bytes,uint256[],address)',
      '1', 'false', String(config.automation.minStake), String(config.automation.alpha),
      String(config.automation.feePerKeeper), String(config.automation.keepersForAppealJump),
      periods, branching, '[1]', d.eligibility,
    )],
    ['core.changeCourtParameters', d.core, calldata(
      'changeCourtParameters(uint96,bool,uint256,uint256,uint256,uint256,uint256[4],address)',
      '1', 'false', String(config.human.minStake), String(config.human.alpha),
      String(config.human.feePerKeeper), String(config.human.keepersForAppealJump),
      periods, d.eligibility,
    )],
    ['core.enableDisputeKits', d.core, calldata('enableDisputeKits(uint96,uint256[],bool)', '1', '[1]', 'true')],
    ['core.changeAcceptedFeeTokens', d.core, calldata('changeAcceptedFeeTokens(address,bool)', config.honey, 'true')],
    ['core.changeJurorNft', d.core, calldata('changeJurorNft(address)', config.deployer)],
    ['core.changeArbitrableWhitelist', d.core, calldata('changeArbitrableWhitelist(address,bool)', config.deployer, 'true')],
    ['core.changeArbitrableWhitelistEnabled', d.core, calldata('changeArbitrableWhitelistEnabled(bool)', 'false')],

    // SortitionModule proxy and implementation
    ['sortition.initialize', d.sortition, sortitionInit],
    ['sortitionImpl.initialize', d.sortitionImplementation, sortitionInit],
    ['sortition.upgradeToAndCall', d.sortition, calldata('upgradeToAndCall(address,bytes)', d.sortitionImplementation, '0x')],
    ['sortitionImpl.upgradeToAndCall', d.sortitionImplementation, calldata('upgradeToAndCall(address,bytes)', d.sortitionImplementation, '0x')],
    ['sortition.changeOwner', d.sortition, calldata('changeOwner(address)', config.dao)],
    ['sortition.acceptOwnership', d.sortition, calldata('acceptOwnership()')],
    ['sortition.changeCore', d.sortition, calldata('changeCore(address)', d.core)],
    ['sortition.changeMinStakingTime', d.sortition, calldata('changeMinStakingTime(uint256)', '60')],
    ['sortition.changeMaxDrawingTime', d.sortition, calldata('changeMaxDrawingTime(uint256)', '60')],
    ['sortition.changeRandomNumberGenerator', d.sortition, calldata('changeRandomNumberGenerator(address)', config.rng)],
    ['sortition.changeMaxStakePerJuror', d.sortition, calldata('changeMaxStakePerJuror(uint256)', oneHoney)],
    ['sortition.changeMaxTotalStaked', d.sortition, calldata('changeMaxTotalStaked(uint256)', oneHoney)],
    ['sortition.changeStakeWeightStrategy', d.sortition, calldata('changeStakeWeightStrategy(address)', d.weighting)],

    // DisputeKitClassic proxy and implementation
    ['disputeKit.initialize', d.disputeKit, kitInit],
    ['disputeKitImpl.initialize', d.disputeKitImplementation, kitInit],
    ['disputeKit.upgradeToAndCall', d.disputeKit, calldata('upgradeToAndCall(address,bytes)', d.disputeKitImplementation, '0x')],
    ['disputeKitImpl.upgradeToAndCall', d.disputeKitImplementation, calldata('upgradeToAndCall(address,bytes)', d.disputeKitImplementation, '0x')],
    ['disputeKit.changeOwner', d.disputeKit, calldata('changeOwner(address)', config.dao)],
    ['disputeKit.acceptOwnership', d.disputeKit, calldata('acceptOwnership()')],
    ['disputeKit.changeCore', d.disputeKit, calldata('changeCore(address)', d.core)],
    ['disputeKit.changeNextRoundSettings', d.disputeKit, calldata('changeNextRoundSettings(uint96,(bool,uint96,uint256,uint256,uint256))', '1', '(true,0,0,0,0)')],
    ['disputeKit.executeOwnerProposal', d.disputeKit, calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0', '0x')],

    // RatesConverter
    ['ratesConverter.changeOwner', d.ratesConverter, calldata('changeOwner(address)', config.dao)],
    ['ratesConverter.acceptOwnership', d.ratesConverter, calldata('acceptOwnership()')],
    ['ratesConverter.changeCurrencyRates', d.ratesConverter, calldata('changeCurrencyRates(address,uint64,uint8)', config.honey, '1', '18')],

    // StakeRegistry
    ['stakeRegistry.transferOwnership', d.stakeRegistry, calldata('transferOwnership(address)', config.dao)],
    ['stakeRegistry.acceptOwnership', d.stakeRegistry, calldata('acceptOwnership()')],
    ['stakeRegistry.setManager', d.stakeRegistry, calldata('setManager(bytes32,address)', contentContext, d.contentManager)],
    ['stakeRegistry.setDepositor', d.stakeRegistry, calldata('setDepositor(address,bool)', d.approveAndCallAdapter, 'true')],

    // IdentityRegistry
    ['identityRegistry.transferOwnership', d.identityRegistry, calldata('transferOwnership(address)', config.dao)],
    ['identityRegistry.acceptOwnership', d.identityRegistry, calldata('acceptOwnership()')],
    ['identityRegistry.verifyIdentity', d.identityRegistry, calldata('verifyIdentity(address,address[])', config.deployer, '[' + config.deployer + ']')],
    ['identityRegistry.linkAccount', d.identityRegistry, calldata('linkAccount(address,address)', config.deployer, config.deployer)],
    ['identityRegistry.revokeIdentity', d.identityRegistry, calldata('revokeIdentity(address)', config.deployer)],

    // OptimisticExecutor
    ['executor.transferOwnership', d.executor, calldata('transferOwnership(address)', config.dao)],
    ['executor.acceptOwnership', d.executor, calldata('acceptOwnership()')],
    ['executor.createAgreement', d.executor, calldata(
      'createAgreement(address,address,uint256,uint256,uint64,uint64,uint64,string)',
      config.honey, d.optimisticAdapter, String(config.executor.submitterBond), String(config.executor.challengerBond),
      String(config.executor.challengeDuration), String(config.executor.responseDuration),
      String(config.executor.executionWindow), config.executor.metadataURI,
    )],
    ['executor.setAgreement', d.executor, calldata(
      'setAgreement(uint256,address,address,uint256,uint256,uint64,uint64,uint64,string,bool)',
      '1', config.honey, d.optimisticAdapter, String(config.executor.submitterBond), String(config.executor.challengerBond),
      String(config.executor.challengeDuration), String(config.executor.responseDuration),
      String(config.executor.executionWindow), config.executor.metadataURI, 'false',
    )],

    // KlerosOptimisticArbitratorAdapter
    ['optimisticAdapter.transferOwnership', d.optimisticAdapter, calldata('transferOwnership(address)', config.dao)],
    ['optimisticAdapter.acceptOwnership', d.optimisticAdapter, calldata('acceptOwnership()')],
    ['optimisticAdapter.setDisputeRequester', d.optimisticAdapter, calldata('setDisputeRequester(address,bool)', d.executor, 'true')],

    // ContentChallengeManager
    ['contentManager.transferOwnership', d.contentManager, calldata('transferOwnership(address)', config.dao)],
    ['contentManager.acceptOwnership', d.contentManager, calldata('acceptOwnership()')],
    ['contentManager.setConfig', d.contentManager, calldata(
      'setConfig(address,address,uint256,uint64)',
      d.optimisticAdapter, config.content.treasury, String(config.content.sideFundingTarget), String(config.content.responseDuration),
    )],
    ['contentManager.setIntentExecutor', d.contentManager, calldata('setIntentExecutor(address,bool)', d.approveAndCallAdapter, 'true')],

    // RNG
    ['rng.changeConsumer', config.rng, calldata('changeConsumer(address)', d.sortition)],
  ];
}

async function assertAllDeployerCallsRevert(node, config, d) {
  for (const [label, target, data] of privilegedCalls(config, d)) {
    await assert.rejects(
      node.call('eth_call', { from: config.deployer, to: target, data }, 'latest'),
      `Expected deployer call ${label} to revert`,
    );
  }
}

test('verifies DAO-owned deployment state and rejects every deployer privileged call at each stage', { timeout: 240_000 }, async (t) => {
  mkdirSync('cache/disputes-local', { recursive: true });
  const directory = mkdtempSync('cache/disputes-local/state.');
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const anvilTimeouts = { forgeTimeoutMs: 30_000, rpcTimeoutMs: 15_000 };
  const node = anvil(process.env.DISPUTES_LOCAL_ANVIL, directory, anvilTimeouts);
  const operator = actor('Local DAO operator');
  const member = actor('Local Honey holder');
  await node.unlock(operator);
  await node.unlock(member);
  const keeper = node.create(operator, 'DeployDisputes.t.sol/DisputesDaoFixture');
  const config = fixtureConfig();
  config.dao = node.create(operator, 'DeployDisputes.t.sol/DisputesDaoFixture');
  config.guardian = config.dao;
  config.rng = node.create(operator, 'BlockhashRNG.sol/BlockHashRNG', 'constructor(address,address,uint256)', config.dao, zero, '30');
  config.agreement.app = node.create(operator, 'DeployDisputes.t.sol/DisputesAgreementFixture',
    'constructor(address,address)', config.dao, config.agreement.previousArbitrator);
  config.honey = node.create(operator, 'MockMiniMeHoney.sol/MockMiniMeHoney', 'constructor(string,string)', 'Synthetic Honey', 'HNY');
  config.wrappedNative = config.honey;
  node.send(operator, [config.honey, 'enableTransfers(bool)', 'true']);
  node.send(operator, [config.honey, 'mint(address,uint256)', keeper, oneHoney]);
  node.send(operator, [config.honey, 'mint(address,uint256)', member, '100000000000000000000']);

  // Advance deployer nonce before deployment to prove any funded account may deploy.
  await node.unlock(config.deployer);
  node.send(config.deployer, [member, '--value', '1']);
  node.send(config.deployer, [member, '--value', '1']);
  assert.equal(BigInt(await node.call('eth_getTransactionCount', config.deployer, 'latest')), 2n);

  const policy = { keepers: [keeper], minimumKeepers: 1, minimumStake: oneHoney };
  const {
    addresses: d, startNonce, txHashes, legacy, check, verify, configFile, legacyFile, addressesFile, policyFile,
  } = await deployStack(node, directory, config, policy);
  assert.equal(startNonce, 2n);
  const ownerCall = (target, data, sender = operator) => node.send(sender, [config.dao, 'execute(address,bytes)', target, data]);
  const snapshot = async (run) => {
    const id = await node.call('evm_snapshot');
    try { await run(); } finally { assert.equal(await node.call('evm_revert', id), true); }
  };

  await t.test('pre-setup verification and state check pass at nonzero nonce, and every deployer call reverts', async () => {
    const report = await verify('pre-setup');
    assert.equal(report.passed, true);
    assert.equal(report.finalized, true);
    assert.equal(report.startNonce, '2');
    const output = check('pre-setup');
    assert.match(output, /No deployer or EOA holds any protocol role \| PASS/);
    assert.match(output, /Core staking paused before cutover \| PASS/);
    assert.match(output, /Randomness owner, consumer, lookahead and state \| PASS/);
    assert.match(output, /Sortition phase and draws \| PASS/);
    assert.match(output, /No listed Keepers enrolled before setup \| PASS/);
    await assertAllDeployerCallsRevert(node, config, d);
  });

  await t.test('verifier binds full config and legacy inputs and rejects null, malformed or insufficient finality', async () => {
    await node.call('anvil_mine', '0x2');
    const fin = await node.call('eth_getBlockByNumber', 'finalized', false);
    const height = BigInt(fin.number);
    const baseRpc = rpcReader(node.endpoint);
    const examine = (mutate, cfg = config, leg = legacy, requireFinalized = true) => verifyDeployment({
      rpc: async (calls) => {
        const rows = await baseRpc(calls);
        return calls.map(([method, params], i) => mutate(method, params, rows[i]));
      },
      config: cfg,
      legacy: leg,
      addresses: d,
      policy,
      deployer: config.deployer,
      startNonce,
      txHashes,
      endBlock: height,
      mode: 'pre-setup',
      requireFinalized,
    });
    const baseReport = await examine((_m, _p, v) => v);
    assert.equal(baseReport.finalized, true);
    assert.equal(baseReport.finalizedBlockHash, fin.hash.toLowerCase());

    // Changing Automation policy, executor metadata or legacy inputs must change context and outputHash.
    const changedConfig = structuredClone(config);
    changedConfig.automation.alpha = BigInt(config.automation.alpha) + 1n;
    changedConfig.executor.metadataURI = 'ipfs://synthetic-policy-v2';
    const diffConfigReport = await examine((_m, _p, v) => v, changedConfig, legacy);
    assert.notEqual(diffConfigReport.context, baseReport.context);
    assert.notEqual(diffConfigReport.outputHash, baseReport.outputHash);

    const changedLegacy = { ...legacy, acl: actor('Different ACL') };
    const diffLegacyReport = await examine((_m, _p, v) => v, config, changedLegacy);
    assert.notEqual(diffLegacyReport.context, baseReport.context);
    assert.notEqual(diffLegacyReport.outputHash, baseReport.outputHash);

    // Finality enforcement: reject null, malformed and insufficient finalized blocks.
    await assert.rejects(
      examine((m, p, v) => (m === 'eth_getBlockByNumber' && p[0] === 'finalized' ? null : v)),
      /Missing or malformed finalized block/,
    );
    await assert.rejects(
      examine((m, p, v) => (m === 'eth_getBlockByNumber' && p[0] === 'finalized' ? { number: 'not-hex', hash: fin.hash } : v)),
      /Missing or malformed finalized block/,
    );
    await assert.rejects(
      examine((m, p, v) => (m === 'eth_getBlockByNumber' && p[0] === 'finalized' ? { ...v, number: '0x0' } : v)),
      /Choose a pinned finalized block/,
    );
    // Reject conflicting finalized and pinned hashes at the same height, and finalized height above latest.
    await assert.rejects(
      examine((m, p, v) => (m === 'eth_getBlockByNumber' && p[0] === 'finalized' ? { ...v, hash: '0x' + 'aa'.repeat(32) } : v)),
      /Pinned block hash differs from finalized block hash|Finalized block hash differs from latest block hash/,
    );
    await assert.rejects(
      examine((m, p, v) => (m === 'eth_getBlockByNumber' && p[0] === 'finalized'
        ? { ...v, number: '0x' + (height + 5n).toString(16) } : v)),
      /Inconsistent finalized block height exceeds latest/,
    );

    // Test-mode report records finalized: false.
    const unfinalizedReport = await examine((_m, _p, v) => v, config, legacy, false);
    assert.equal(unfinalizedReport.finalized, false);
    assert.equal(unfinalizedReport.finalizedBlockHash, '0x' + '00'.repeat(32));
  });

  await t.test('verifier rejects padded implementation and proxy runtime bytecode', async () => {
    for (const [label, target] of [['coreImplementation', d.coreImplementation], ['sortition proxy', d.sortition]]) {
      await snapshot(async () => {
        const current = await node.call('eth_getCode', target, 'latest');
        await node.call('anvil_setCode', target, current + '00');
        await assert.rejects(verify('pre-setup'), /Deployed runtime bytecode mismatch/, label);
      });
    }
  });

  await t.test('verifier rejects a changed initializer argument', async () => {
    const altered = structuredClone(config);
    altered.core.minStakingTime = BigInt(config.core.minStakingTime) + 1n;
    const height = Number(BigInt(await node.call('eth_blockNumber')));
    await assert.rejects(
      verifyDeployment({
        rpc: rpcReader(node.endpoint),
        config: altered,
        legacy,
        addresses: d,
        policy,
        deployer: config.deployer,
        startNonce,
        txHashes,
        endBlock: height,
        mode: 'pre-setup',
        requireFinalized: false,
      }),
      /Creation input mismatch/,
    );
  });

  await t.test('verifier rejects an extra verified Keeper before setup', async () => snapshot(async () => {
    const extra = actor('Extra unapproved Keeper');
    ownerCall(d.identityRegistry, calldata('verifyIdentity(address,address[])', extra, '[' + extra + ']'));
    await assert.rejects(verify('pre-setup'), /Unexpected verified identities before setup/);
  }));

  await t.test('verifier rejects an unlisted spender allowance', async () => snapshot(async () => {
    const unlisted = '0x0000000000000000000000000000000000123456';
    ownerCall(d.core, calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0',
      calldata('approve(address,uint256)', unlisted, '1')));
    await assert.rejects(verify('pre-setup'), /Unexpected token approval/);
  }));

  await t.test('verifier rejects a non-DAO ownership change', async () => snapshot(async () => {
    // Impersonate the DAO address directly so tx.to is the stack contract rather than DAO vote execution.
    await node.unlock(config.dao);
    node.send(config.dao, [d.identityRegistry, 'transferOwnership(address)', config.agreement.app]);
    await assert.rejects(verify('pre-setup'), /Ownership transfer started/);
  }));

  await t.test('builder requires finalized verification, expected script hash, and refuses unknown and combined phases', async () => {
    const verificationFile = resolve(directory, 'verification.json');
    const report = await verify('pre-setup');
    writeJson(verificationFile, report);
    const dummyHash = '0x' + '22'.repeat(32);
    // Missing, empty or zero expected script hash must be rejected on run().
    for (const badHash of [undefined, '', '0x' + '00'.repeat(32)]) {
      const env = {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: verificationFile, CUTOVER_PHASE: 'setup',
        ...(badHash !== undefined ? { CUTOVER_EXPECTED_SCRIPT_HASH: badHash } : {}),
      };
      assert.throws(
        () => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover', [], env),
        /Expected script hash is required/,
      );
    }
    for (const phase of ['handover', 'setup+enable-staking', 'enable-staking+switch-agreement', 'all']) {
      assert.throws(() => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover', [], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: verificationFile, CUTOVER_PHASE: phase,
        CUTOVER_EXPECTED_SCRIPT_HASH: dummyHash,
      }), /Choose a cutover phase/);
    }
    // Altered verification outputHash must be rejected.
    const badFile = resolve(directory, 'bad-verification.json');
    writeJson(badFile, { ...report, outputHash: '0x' + '11'.repeat(32) });
    assert.throws(() => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
      ['--fork-block-number', String(report.blockNumber)], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: badFile, CUTOVER_PHASE: 'setup',
        CUTOVER_EXPECTED_SCRIPT_HASH: dummyHash,
      }), /Missing or mismatched deployment verification/);
    // Test-mode unfinalized verification report must be rejected by the live builder path.
    const unfinReport = await verify('pre-setup', BigInt(report.blockNumber), { requireFinalized: false });
    const unfinFile = resolve(directory, 'unfinalized-verification.json');
    writeJson(unfinFile, unfinReport);
    assert.throws(() => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
      ['--fork-block-number', String(unfinReport.blockNumber)], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: unfinFile, CUTOVER_PHASE: 'setup',
        CUTOVER_EXPECTED_SCRIPT_HASH: dummyHash,
      }), /Verification must use a finalized block/);
  });

  await t.test('preserves exact large starting nonces beyond 2^53 through verifier and JSON', { timeout: 60_000 }, async () => snapshot(async () => {
    const bigStart = 9007199254740993n;
    const bigConfig = structuredClone(config);
    bigConfig.deployer = actor('Large nonce deployer');
    await node.unlock(bigConfig.deployer);
    await node.call('anvil_setNonce', bigConfig.deployer, '0x' + bigStart.toString(16));
    const subDir = mkdtempSync('cache/disputes-local/bignonce.');
    try {
      const subNode = anvil(process.env.DISPUTES_LOCAL_ANVIL, subDir, anvilTimeouts);
      const deployed = await deployStack(subNode, subDir, bigConfig, policy, legacy);
      assert.equal(deployed.startNonce, bigStart);
      const report = await deployed.verify('pre-setup');
      assert.equal(report.passed, true);
      assert.equal(report.startNonce, '9007199254740993');
      const roundTripped = JSON.parse(JSON.stringify(report));
      assert.equal(roundTripped.startNonce, '9007199254740993');
      assert.equal(BigInt(roundTripped.startNonce), bigStart);
    } finally {
      rmSync(subDir, { recursive: true, force: true });
    }
  }));

  const periodsHuman = '[' + config.human.periods.map(String).join(',') + ']';
  const periodsAuto = '[' + config.automation.periods.map(String).join(',') + ']';
  const branching = cast(['abi-encode', 'f(uint256)', String(config.core.treeBranching)]);
  const contentContext = cast(['keccak', 'honey-v2.stake-context.content-challenge']);
  // Vote 1: setup without opening case intake.
  const setupTargets = [
    d.sortition,
    d.core,
    d.core,
    d.core,
    d.core,
    config.rng,
    d.identityRegistry,
  ];
  const setupCalls = [
    calldata('changeStakeWeightStrategy(address)', d.weighting),
    calldata(
      'changeCourtParameters(uint96,bool,uint256,uint256,uint256,uint256,uint256[4],address)',
      '1', String(config.human.hiddenVotes), String(config.human.minStake), String(config.human.alpha),
      String(config.human.feePerKeeper), String(config.human.keepersForAppealJump), periodsHuman, d.eligibility,
    ),
    calldata(
      'createCourt(uint96,bool,uint256,uint256,uint256,uint256,uint256[4],bytes,uint256[],address)',
      '1', String(config.automation.hiddenVotes), String(config.automation.minStake), String(config.automation.alpha),
      String(config.automation.feePerKeeper), String(config.automation.keepersForAppealJump), periodsAuto, branching,
      '[' + String(config.core.classicKit) + ']', d.eligibility,
    ),
    calldata('changePinakion(address)', config.honey),
    calldata('changeAcceptedFeeTokens(address,bool)', config.honey, 'true'),
    calldata('changeConsumer(address)', d.sortition),
    calldata('verifyIdentity(address,address[])', keeper, '[' + keeper + ']'),
  ];
  // Vote 3: deferred case intake wiring + Agreement switch.
  const switchTargets = [
    d.core,
    d.core,
    d.executor,
    d.contentManager,
    d.stakeRegistry,
    d.stakeRegistry,
    d.optimisticAdapter,
    d.optimisticAdapter,
    config.agreement.app,
  ];
  const switchCalls = [
    calldata('changeArbitrableWhitelist(address,bool)', d.optimisticAdapter, 'true'),
    calldata('changeArbitrableWhitelist(address,bool)', d.agreementAdapter, 'true'),
    calldata(
      'createAgreement(address,address,uint256,uint256,uint64,uint64,uint64,string)',
      config.honey, d.optimisticAdapter, String(config.executor.submitterBond), String(config.executor.challengerBond),
      String(config.executor.challengeDuration), String(config.executor.responseDuration),
      String(config.executor.executionWindow), config.executor.metadataURI,
    ),
    calldata('setIntentExecutor(address,bool)', d.approveAndCallAdapter, 'true'),
    calldata('setDepositor(address,bool)', d.approveAndCallAdapter, 'true'),
    calldata('setManager(bytes32,address)', contentContext, d.contentManager),
    calldata('setDisputeRequester(address,bool)', d.contentManager, 'true'),
    calldata('setDisputeRequester(address,bool)', d.executor, 'true'),
    calldata(
      'changeSetting(address,bool,string,bytes)',
      d.agreementAdapter, 'false', config.agreement.title, config.agreement.content,
    ),
  ];

  async function assertMemberCaseRefusedBeforeSwitch() {
    const scheduleData = calldata(
      'scheduleAction(uint256,address[],uint256[],bytes[],string)',
      '1', '[' + config.honey + ']', '[0]', '[' + calldata('balanceOf(address)', member) + ']', 'Before cutover',
    );
    await assert.rejects(
      node.call('eth_call', { from: member, to: d.executor, data: scheduleData }, 'latest'),
      'Expected OptimisticExecutor.scheduleAction to revert before vote 3',
    );
    const openChallengeData = calldata(
      'openChallenge(bytes32,bytes32,address,string)',
      cast(['keccak', 'Local discussion']), cast(['keccak', 'Moderation request']), keeper, 'Before cutover',
    );
    await assert.rejects(
      node.call('eth_call', { from: member, to: d.contentManager, data: openChallengeData }, 'latest'),
      'Expected ContentChallengeManager.openChallenge to revert before vote 3',
    );
    await assert.rejects(
      node.call('eth_call', { from: member, to: d.optimisticAdapter, data: calldata('createDispute(uint8,bytes,address,uint256)', '2', '0x', member, '0') }, 'latest'),
      'Expected KlerosOptimisticArbitratorAdapter.createDispute to revert before vote 3',
    );
    await assert.rejects(
      node.call('eth_call', { from: member, to: d.sortition, data: calldata('passPhase()') }, 'latest'),
      'Expected SortitionModule.passPhase to revert before vote 3',
    );
    await assert.rejects(
      node.call('eth_call', { from: member, to: config.rng, data: calldata('requestRandomness()') }, 'latest'),
      'Expected BlockHashRNG.requestRandomness to revert before vote 3',
    );
    assert.equal(node.read([config.rng, 'requestTimestamp()(uint256)']).split(' ')[0], '0');
    assert.equal(node.read([d.sortition, 'randomNumber()(uint256)']).split(' ')[0], '0');
    assert.equal(node.read([d.sortition, 'disputesWithoutJurors()(uint256)']).split(' ')[0], '0');
  }

  await t.test('activating staking in the setup vote fails pre-cutover check', async () => snapshot(async () => {
    node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
      '[' + [...setupTargets, d.core].join(',') + ']', '[' + [...setupCalls, calldata('unpause()')].join(',') + ']']);
    assert.throws(() => check('pre-cutover'));
  }));

  node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
    '[' + setupTargets.join(',') + ']', '[' + setupCalls.join(',') + ']']);

  await t.test('pre-cutover verification and state check pass, intake is refused, and every deployer call reverts', async () => {
    assert.equal(node.read([d.core, 'paused()(bool)']), 'true');
    assert.equal((await verify('pre-cutover')).passed, true);
    const output = check('pre-cutover');
    assert.match(output, /Core staking paused before cutover \| PASS/);
    assert.match(output, /Approved Keepers verified and self-linked \| PASS/);
    assert.match(output, /No deployer or EOA holds any protocol role \| PASS/);
    await assertMemberCaseRefusedBeforeSwitch();
    await assertAllDeployerCallsRevert(node, config, d);
  });

  await t.test('state tampering fails verifier and CheckDisputes', async () => {
    await snapshot(async () => {
      ownerCall(d.core, calldata('executeOwnerProposal(address,uint256,bytes)', config.honey, '0',
        calldata('approve(address,uint256)', config.deployer, '1')));
      await assert.rejects(verify('pre-cutover'), /Unexpected token approval/);
    });
    await snapshot(async () => {
      const extra = actor('Extra Keeper after setup');
      ownerCall(d.identityRegistry, calldata('verifyIdentity(address,address[])', extra, '[' + extra + ']'));
      await assert.rejects(verify('pre-cutover'), /Verified identities mismatch/);
    });
    await snapshot(async () => {
      ownerCall(d.core, calldata('changeOwner(address)', config.agreement.app));
      assert.throws(() => check('pre-cutover'));
      await assert.rejects(verify('pre-cutover'), /Ownership transfer started/);
    });
    await snapshot(async () => {
      ownerCall(d.core, calldata('changeArbitrableWhitelist(address,bool)', config.deployer, 'true'));
      assert.throws(() => check('pre-cutover'));
      await assert.rejects(verify('pre-cutover'), /Core arbitrable allowlist must remain empty before cutover/);
    });
  });

  await t.test('after enable-staking and Keeper stake, before-agreement-switch passes, intake stays refused, and deployer calls revert', async () => {
    ownerCall(d.core, calldata('unpause()'));
    const actions = [
      calldata('approve(address,uint256)', d.core, oneHoney),
      calldata('setStake(uint96,uint256)', '1', oneHoney),
    ];
    node.send(operator, [keeper, 'executeBatch(address[],bytes[])',
      '[' + [config.honey, d.core].join(',') + ']', '[' + actions.join(',') + ']']);
    assert.equal((await verify('before-agreement-switch')).passed, true);
    const output = check('before-agreement-switch');
    assert.match(output, /Stake weighting frozen \| PASS/);
    assert.match(output, /No deployer or EOA holds any protocol role \| PASS/);
    await assertMemberCaseRefusedBeforeSwitch();
    await assertAllDeployerCallsRevert(node, config, d);
  });

  await t.test('after vote 3 opens intake, a full member case completes end to end through challenge, defense, draw and ruling', async () => {
    // Also stake Keeper in Automation court (policy 2) so Automation disputes can draw.
    const autoStake = String(config.automation.minStake);
    node.send(operator, [config.honey, 'mint(address,uint256)', keeper, autoStake]);
    node.send(operator, [keeper, 'executeBatch(address[],bytes[])',
      '[' + [config.honey, d.core].join(',') + ']',
      '[' + [calldata('approve(address,uint256)', d.core, autoStake), calldata('setStake(uint96,uint256)', '2', autoStake)].join(',') + ']']);

    node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
      '[' + switchTargets.join(',') + ']', '[' + switchCalls.join(',') + ']']);
    assert.equal((await verify('post-cutover')).passed, true);
    assert.match(check('post-cutover'), /Exact Core arbitrable allowlist \| PASS/);

    const challenger = actor('Synthetic challenger');
    await node.unlock(challenger);
    const submitterBond = String(config.executor.submitterBond);
    const challengerBond = String(config.executor.challengerBond);
    node.send(operator, [config.honey, 'mint(address,uint256)', challenger, challengerBond]);
    node.send(member, [config.honey, 'approve(address,uint256)', d.executor, submitterBond]);
    node.send(member, [d.executor, 'scheduleAction(uint256,address[],uint256[],bytes[],string)',
      '1', '[' + config.honey + ']', '[0]', '[' + calldata('balanceOf(address)', member) + ']', 'Read balance']);
    node.send(challenger, [config.honey, 'approve(address,uint256)', d.executor, challengerBond]);
    node.send(challenger, [d.executor, 'challengeAction(uint256,uint256,string)', '1', '0', 'Review']);
    const fee = node.read([d.optimisticAdapter, 'arbitrationCost()(uint256)']).split(' ')[0];
    node.send(member, [config.honey, 'approve(address,uint256)', d.optimisticAdapter, fee]);
    node.send(member, [d.executor, 'disputeAction(uint256,string,uint256)', '1', 'Response', fee]);

    assert.equal(node.read([d.sortition, 'disputesWithoutJurors()(uint256)']).split(' ')[0], '1');
    await node.call('evm_increaseTime', Number(config.core.minStakingTime) + 1);
    await node.call('anvil_mine', '0x1');
    node.send(operator, [d.sortition, 'passPhase()']);
    await node.call('evm_increaseTime', 31);
    await node.call('anvil_mine', '0x2');
    node.send(operator, [d.sortition, 'passPhase()']);
    node.send(operator, [d.core, 'draw(uint256,uint256)', '0', String(config.core.automationKeepers)]);
    assert.equal(node.read([d.sortition, 'disputesWithoutJurors()(uint256)']).split(' ')[0], '0');

    // Advance evidence -> vote, cast ruling vote from drawn Keeper, advance vote -> appeal -> execution.
    await node.call('evm_increaseTime', Number(config.automation.periods[0]) + 1);
    await node.call('anvil_mine', '0x1');
    node.send(operator, [d.core, 'passPeriod(uint256)', '0']);
    const voteIds = '[' + Array.from({ length: Number(config.core.automationKeepers) }, (_, i) => i).join(',') + ']';
    node.send(operator, [keeper, 'execute(address,bytes)', d.disputeKit,
      calldata('castVote(uint256,uint256[],uint256,uint256,string)', '0', voteIds, '1', '0', 'Allow action')]);
    await node.call('evm_increaseTime', Number(config.automation.periods[2]) + 1);
    await node.call('anvil_mine', '0x1');
    node.send(operator, [d.core, 'passPeriod(uint256)', '0']);
    await node.call('evm_increaseTime', Number(config.automation.periods[3]) + 1);
    await node.call('anvil_mine', '0x1');
    node.send(operator, [d.core, 'passPeriod(uint256)', '0']);
    node.send(operator, [d.core, 'executeRuling(uint256)', '0']);
    const [ruling] = node.read([d.core, 'currentRuling(uint256)(uint256,bool,bool)', '0']).split('\n');
    assert.equal(ruling.trim(), '1');
    // Wait for finalityDelay and execute the allowed action.
    await node.call('evm_increaseTime', Number(config.executor.finalityDelay) + Number(config.executor.challengeDuration) + 1);
    await node.call('anvil_mine', '0x1');
    node.send(operator, [d.executor, 'resolve(uint256)', '1']);
    node.send(operator, [d.executor, 'execute(uint256)', '1']);
  });
});
