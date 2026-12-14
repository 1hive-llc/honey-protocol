import { resolve } from 'node:path';
import { actor, anvil, cast, deployStack, fixtureConfig, writeJson } from './disputes-anvil.mjs';

const [endpoint, directory] = process.argv.slice(2);
const node = anvil(endpoint, directory);
const {
  CUTOVER_ACL, CUTOVER_CONVICTION, CUTOVER_DECISION, CUTOVER_KERNEL,
  CUTOVER_AGREEMENT, CUTOVER_HONEY, CUTOVER_CELESTE, CUTOVER_POOL, CUTOVER_WRAPPED_NATIVE,
} = process.env;
const bootstrap = actor('Fork-only randomness deployer');
const keeper = actor('Fork-only Keeper');
const zero = '0x' + '0'.repeat(40);
const config = fixtureConfig();
const id = BigInt(node.read([CUTOVER_AGREEMENT, 'getCurrentSettingId()(uint256)']).split(' ')[0]);
const result = await node.call('eth_call', {
  to: CUTOVER_AGREEMENT, data: cast(['calldata', 'getSetting(uint256)', String(id)]),
}, 'latest');
const [arbitrator, cashier, title, content] = JSON.parse(cast(['abi-decode', '--json', 'setting()(address,address,string,bytes)', result]));
if (arbitrator.toLowerCase() !== CUTOVER_CELESTE.toLowerCase() || cashier !== zero) {
  throw new Error('Fork incumbent Agreement setting differs from the expected arbitrator or cashier');
}
await node.unlock(bootstrap);
const rng = node.create(bootstrap, 'BlockhashRNG.sol/BlockHashRNG', 'constructor(address,address,uint256)', CUTOVER_DECISION, zero, '30');
Object.assign(config, {
  chainId: 100, deployer: actor('Fork-only Disputes deployer'), dao: CUTOVER_DECISION, guardian: CUTOVER_DECISION,
  honey: CUTOVER_HONEY, rng, wrappedNative: CUTOVER_WRAPPED_NATIVE,
});
config.agreement = { app: CUTOVER_AGREEMENT, content, previousArbitrator: arbitrator, previousSettingId: id, title };
config.content.treasury = CUTOVER_POOL;
const legacy = {
  acl: CUTOVER_ACL,
  convictionVoting: CUTOVER_CONVICTION,
  decisionVoting: CUTOVER_DECISION,
  kernel: CUTOVER_KERNEL,
};
const policy = { keepers: [keeper], minimumKeepers: 1, minimumStake: String(config.human.minStake) };
const deployment = await deployStack(node, directory, config, policy, legacy);

function reviewPhase(phase, verificationFile, blockNumber) {
  const out = node.forge('script/cutover/BuildDisputesCutover.s.sol:BuildDisputesCutover',
    ['--sig', 'review()', '--fork-block-number', String(blockNumber)], {
      DISPUTES_CONFIG: deployment.configFile,
      DISPUTES_ADDRESSES: deployment.addressesFile,
      CUTOVER_LEGACY_CONFIG: deployment.legacyFile,
      CUTOVER_READINESS_CONFIG: deployment.policyFile,
      CUTOVER_VERIFICATION: verificationFile,
      CUTOVER_PHASE: phase,
    });
  const match = out.match(/^\s*EVMScript\s*\n\s*(0x[0-9a-f]+)\s*\n\s*EVMScript hash\s*\n\s*(0x[0-9a-f]{64})/mi);
  if (!match) throw new Error('Could not parse BuildDisputesCutover review output for ' + phase);
  return { script: match[1], hash: match[2].toLowerCase() };
}

let submitterReady = false;
async function executeVoteOnAnvil(script) {
  const submitter = actor('Fork-only rehearsal submitter');
  await node.unlock(submitter);
  await node.unlock(CUTOVER_POOL);
  if (!submitterReady) {
    const [, req] = JSON.parse(cast(['abi-decode', '--json', 'f()(bool,uint256)',
      await node.call('eth_call', { to: CUTOVER_AGREEMENT, data: cast(['calldata', 'getDisputableInfo(address)', CUTOVER_DECISION]) }, 'latest')]));
    const [,, submitterAmount] = JSON.parse(cast(['abi-decode', '--json', 'f()(address,uint64,uint256,uint256)',
      await node.call('eth_call', { to: CUTOVER_AGREEMENT, data: cast(['calldata', 'getCollateralRequirement(address,uint256)', CUTOVER_DECISION, String(req)]) }, 'latest')]));
    const staking = process.env.CUTOVER_STAKING;
    const totalCollateral = String(BigInt(submitterAmount) * 3n);
    node.send(CUTOVER_POOL, [CUTOVER_HONEY, 'transfer(address,uint256)', submitter, totalCollateral]);
    node.send(submitter, [CUTOVER_HONEY, 'approve(address,uint256)', staking, totalCollateral]);
    node.send(submitter, [staking, 'stake(uint256,bytes)', totalCollateral, '0x']);
    node.send(submitter, [staking, 'allowManager(address,uint256,bytes)', CUTOVER_AGREEMENT, totalCollateral, '0x']);
    node.send(submitter, [CUTOVER_AGREEMENT, 'sign(uint256)', String(id)]);
    submitterReady = true;
  }
  const voteId = node.read([CUTOVER_DECISION, 'votesLength()(uint256)']).split(' ')[0];
  node.send(submitter, [CUTOVER_DECISION, 'newVote(bytes,bytes)', script, '0x466f726b']);
  node.send(CUTOVER_POOL, [CUTOVER_DECISION, 'vote(uint256,bool)', voteId, 'true']);
  const [,,,,,, setting] = JSON.parse(cast(['abi-decode', '--json',
    'f()(uint256,uint256,uint256,uint64,uint64,uint8,uint256,uint256,uint64,uint64,uint64,uint8,bytes32)',
    await node.call('eth_call', { to: CUTOVER_DECISION, data: cast(['calldata', 'getVote(uint256)', voteId]) }, 'latest')]));
  const [voteTime,,,,, quietExt, execDelay] = JSON.parse(cast(['abi-decode', '--json',
    'f()(uint64,uint64,uint64,uint64,uint64,uint64,uint64)',
    await node.call('eth_call', { to: CUTOVER_DECISION, data: cast(['calldata', 'getSetting(uint256)', String(setting)]) }, 'latest')]));
  await node.call('evm_increaseTime', Number(BigInt(voteTime) + BigInt(quietExt) + BigInt(execDelay) + 2n));
  await node.call('anvil_mine', '0x1');
  node.send(submitter, [CUTOVER_DECISION, 'executeVote(uint256,bytes)', voteId, script]);
}

// Phase 1: pre-setup verification & review.
const setupVerificationFile = resolve(directory, 'verification-setup.json');
const setupVerification = await deployment.verify('pre-setup', deployment.blockNumber);
writeJson(setupVerificationFile, setupVerification);
const setupReview = reviewPhase('setup', setupVerificationFile, setupVerification.blockNumber);

// Execute vote 1 on Anvil, then verify pre-cutover & review enable-staking.
await executeVoteOnAnvil(setupReview.script);
const enableVerificationFile = resolve(directory, 'verification-enable.json');
const enableVerification = await deployment.verify('pre-cutover');
writeJson(enableVerificationFile, enableVerification);
const enableReview = reviewPhase('enable-staking', enableVerificationFile, enableVerification.blockNumber);

// Execute vote 2 and stake Keeper on Anvil, then verify before-agreement-switch & review switch-agreement.
await executeVoteOnAnvil(enableReview.script);
await node.unlock(keeper);
await node.unlock(CUTOVER_POOL);
const totalKeeperStake = BigInt(config.human.minStake) + BigInt(config.automation.minStake);
node.send(CUTOVER_POOL, [CUTOVER_HONEY, 'transfer(address,uint256)', keeper, String(totalKeeperStake)]);
node.send(keeper, [CUTOVER_HONEY, 'approve(address,uint256)', deployment.addresses.core, String(totalKeeperStake)]);
node.send(keeper, [deployment.addresses.core, 'setStake(uint96,uint256)', '1', String(config.human.minStake)]);
node.send(keeper, [deployment.addresses.core, 'setStake(uint96,uint256)', '2', String(config.automation.minStake)]);
const switchVerificationFile = resolve(directory, 'verification-switch.json');
const switchVerification = await deployment.verify('before-agreement-switch');
writeJson(switchVerificationFile, switchVerification);
const switchReview = reviewPhase('switch-agreement', switchVerificationFile, switchVerification.blockNumber);

process.stdout.write([
  keeper,
  setupVerification.blockNumber,
  enableVerification.blockNumber,
  switchVerification.blockNumber,
  setupReview.hash,
  enableReview.hash,
  switchReview.hash,
].join(' ') + '\n');
