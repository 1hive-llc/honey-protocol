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
  const node = anvil(process.env.DISPUTES_LOCAL_ANVIL, directory);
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
    addresses: d, startNonce, txHashes, check, verify, configFile, addressesFile, policyFile,
  } = await deployStack(node, directory, config, policy);
  assert.equal(startNonce, 2);
  const ownerCall = (target, data, sender = operator) => node.send(sender, [config.dao, 'execute(address,bytes)', target, data]);
  const snapshot = async (run) => {
    const id = await node.call('evm_snapshot');
    try { await run(); } finally { assert.equal(await node.call('evm_revert', id), true); }
  };

  await t.test('pre-setup verification and state check pass at nonzero nonce, and every deployer call reverts', async () => {
    const report = await verify('pre-setup');
    assert.equal(report.passed, true);
    assert.equal(report.startNonce, 2);
    const output = check('pre-setup');
    assert.match(output, /No deployer or EOA holds any protocol role \| PASS/);
    assert.match(output, /Core staking paused before cutover \| PASS/);
    assert.match(output, /Randomness owner, consumer, lookahead and state \| PASS/);
    assert.match(output, /Sortition phase and draws \| PASS/);
    assert.match(output, /No listed Keepers enrolled before setup \| PASS/);
    await assertAllDeployerCallsRevert(node, config, d);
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

  await t.test('builder requires matching verification and refuses unknown and combined phases', async () => {
    const legacyFile = resolve(directory, 'legacy.json');
    const verificationFile = resolve(directory, 'verification.json');
    writeJson(legacyFile, { acl: config.dao, convictionVoting: config.dao, decisionVoting: config.dao, kernel: config.dao });
    const report = await verify('pre-setup');
    writeJson(verificationFile, report);
    for (const phase of ['handover', 'setup+enable-staking', 'enable-staking+switch-agreement', 'all']) {
      assert.throws(() => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover', [], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: verificationFile, CUTOVER_PHASE: phase,
      }), /Choose a cutover phase/);
    }
    // Altered verification outputHash must be rejected.
    const badFile = resolve(directory, 'bad-verification.json');
    writeJson(badFile, { ...report, outputHash: '0x' + '11'.repeat(32) });
    assert.throws(() => node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
      ['--fork-block-number', String(report.blockNumber)], {
        DISPUTES_CONFIG: configFile, DISPUTES_ADDRESSES: addressesFile, CUTOVER_READINESS_CONFIG: policyFile,
        CUTOVER_LEGACY_CONFIG: legacyFile, CUTOVER_VERIFICATION: badFile, CUTOVER_PHASE: 'setup',
      }), /Missing or mismatched deployment verification/);
  });

  const periodsHuman = '[' + config.human.periods.map(String).join(',') + ']';
  const periodsAuto = '[' + config.automation.periods.map(String).join(',') + ']';
  const branching = cast(['abi-encode', 'f(uint256)', String(config.core.treeBranching)]);
  const contentContext = cast(['keccak', 'honey-v2.stake-context.content-challenge']);
  const setupTargets = [
    d.sortition,
    d.core,
    d.core,
    d.core,
    d.core,
    d.core,
    d.core,
    d.executor,
    d.contentManager,
    d.stakeRegistry,
    d.stakeRegistry,
    d.optimisticAdapter,
    d.optimisticAdapter,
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
    calldata('changeConsumer(address)', d.sortition),
    calldata('verifyIdentity(address,address[])', keeper, '[' + keeper + ']'),
  ];

  await t.test('activating staking in the setup vote fails pre-cutover check', async () => snapshot(async () => {
    node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
      '[' + [...setupTargets, d.core].join(',') + ']', '[' + [...setupCalls, calldata('unpause()')].join(',') + ']']);
    assert.throws(() => check('pre-cutover'));
  }));

  node.send(operator, [config.dao, 'executeBatch(address[],bytes[])',
    '[' + setupTargets.join(',') + ']', '[' + setupCalls.join(',') + ']']);

  await t.test('pre-cutover verification and state check pass and every deployer call reverts', async () => {
    assert.equal(node.read([d.core, 'paused()(bool)']), 'true');
    assert.equal((await verify('pre-cutover')).passed, true);
    const output = check('pre-cutover');
    assert.match(output, /Core staking paused before cutover \| PASS/);
    assert.match(output, /Approved Keepers verified and self-linked \| PASS/);
    assert.match(output, /No deployer or EOA holds any protocol role \| PASS/);
    await assertAllDeployerCallsRevert(node, config, d);
  });

  await t.test('member actions and content challenges work while staking is paused', async () => snapshot(async () => {
    const executorBond = String(config.executor.submitterBond);
    node.send(member, [config.honey, 'approve(address,uint256)', d.executor, executorBond]);
    node.send(member, [d.executor, 'scheduleAction(uint256,address[],uint256[],bytes[],string)', '1',
      '[' + config.honey + ']', '[0]', '[' + calldata('balanceOf(address)', member) + ']', 'Read Honey balance']);
    const lock = String(config.content.sideFundingTarget);
    node.send(member, [d.stakeRegistry, 'approveManager(bytes32,address,uint256)', contentContext, d.contentManager, lock]);
    const files = [cast(['keccak', 'Local discussion']), cast(['keccak', 'Moderation request'])];
    const payload = cast(['abi-encode', 'payload((bytes32,bytes32,address,uint256,string))',
      '(' + [...files, keeper, lock, 'Local context'].join(',') + ')']);
    const intent = cast(['abi-encode', 'intent(uint8,bytes)', '1', payload]);
    node.send(member, [config.honey, 'approveAndCall(address,uint256,bytes)', d.approveAndCallAdapter, lock, intent]);
    assert.equal((await verify('pre-cutover')).passed, true);
    assert.match(check('pre-cutover'), /Core staking paused before cutover \| PASS/);
    node.send(member, [d.executor, 'cancel(uint256)', '1']);
  }));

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
    });
  });

  await t.test('after enable-staking and Keeper stake, before-agreement-switch passes and deployer calls revert', async () => {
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
    await assertAllDeployerCallsRevert(node, config, d);
  });
});
