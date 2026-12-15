import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';

const ZERO = '0x' + '0'.repeat(40);
const HEX = /^0x(?:[0-9a-f]{2})*$/i;
const HASH = /^0x[0-9a-f]{64}$/i;
const ADDRESS = /^0x[0-9a-f]{40}$/i;
const QUANTITY = /^0x[0-9a-f]+$/i;
const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const ADMIN_SLOT = '0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103';
const BEACON_SLOT = '0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50';
const DISPUTES_SLOT = '0x0000000000000000000000000000000000000000000000000000000000000007';
const VALID_MODES = new Set(['pre-setup', 'pre-cutover', 'before-agreement-switch', 'post-cutover']);

const ADDRESS_KEYS = [
  'agreementAdapter', 'approveAndCallAdapter', 'contentManager', 'core', 'coreImplementation', 'delegationRegistry',
  'disputeKit', 'disputeKitImplementation', 'eligibility', 'executor', 'identityRegistry', 'optimisticAdapter',
  'optimisticIdentityRegistry', 'ratesConverter', 'readinessGuard', 'sortition', 'sortitionImplementation',
  'stakeRegistry', 'weighting',
];

const ARTIFACT_PATHS = {
  coreImplementation: 'KlerosCore.sol/KlerosCore.json',
  sortitionImplementation: 'SortitionModule.sol/SortitionModule.json',
  disputeKitImplementation: 'DisputeKitClassic.sol/DisputeKitClassic.json',
  ratesConverter: 'RatesConverter.sol/RatesConverter.json',
  sortition: 'KlerosProxies.sol/SortitionModuleProxy.json',
  disputeKit: 'KlerosProxies.sol/DisputeKitClassicProxy.json',
  core: 'KlerosProxies.sol/KlerosCoreProxy.json',
  stakeRegistry: 'StakeRegistry.sol/StakeRegistry.json',
  optimisticAdapter: 'KlerosOptimisticArbitratorAdapter.sol/KlerosOptimisticArbitratorAdapter.json',
  optimisticIdentityRegistry: 'OptimisticIdentityRegistry.sol/OptimisticIdentityRegistry.json',
  identityRegistry: 'IdentityRegistry.sol/IdentityRegistry.json',
  delegationRegistry: 'IdentityDelegationRegistry.sol/IdentityDelegationRegistry.json',
  eligibility: 'IdentityRegistryEligibility.sol/IdentityRegistryEligibility.json',
  weighting: 'HoneyStakeWeightStrategy.sol/HoneyStakeWeightStrategy.json',
  executor: 'OptimisticExecutor.sol/OptimisticExecutor.json',
  contentManager: 'ContentChallengeManager.sol/ContentChallengeManager.json',
  approveAndCallAdapter: 'HoneyApproveAndCallAdapter.sol/HoneyApproveAndCallAdapter.json',
  agreementAdapter: 'KlerosAgreementAdapter.sol/KlerosAgreementAdapter.json',
  readinessGuard: 'DisputesReadiness.sol/DisputesReadiness.json',
};

const cast = (...args) => execFileSync('cast', args, { encoding: 'utf8', timeout: 60_000 }).trim().toLowerCase();
const topicCache = new Map();
const topic = (sig) => {
  if (!topicCache.has(sig)) topicCache.set(sig, cast('keccak', sig));
  return topicCache.get(sig);
};
const quantity = (value) => '0x' + BigInt(value).toString(16);
const lower = (value) => (typeof value === 'string' ? value.toLowerCase() : value);
const padAddress = (addr) => '0x' + addr.slice(2).toLowerCase().padStart(64, '0');
const wordHex = (value) => {
  if (typeof value === 'string' && ADDRESS.test(value)) return value.slice(2).toLowerCase().padStart(64, '0');
  return BigInt(value).toString(16).padStart(64, '0');
};
const topicAddress = (word) => '0x' + word.slice(26).toLowerCase();
const compareBigInt = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
const requireThat = (condition, reason) => { if (!condition) throw new Error(reason); };

function canonicalAbiType(param) {
  if (param.type.startsWith('tuple')) {
    return '(' + param.components.map(canonicalAbiType).join(',') + ')' + param.type.slice(5);
  }
  return param.type;
}

export function abiEventSignature(artifactsDir, artifactPath, eventName) {
  const artifact = JSON.parse(readFileSync(resolve(artifactsDir, artifactPath), 'utf8'));
  const matches = (artifact.abi ?? []).filter((item) => item.type === 'event' && item.name === eventName);
  requireThat(matches.length === 1, `Expected unique event ${eventName} in ${artifactPath}, found ${matches.length}`);
  return `${eventName}(${matches[0].inputs.map(canonicalAbiType).join(',')})`;
}

export const PRIVILEGED_EVENT_SPEC = {
  upgrade: [
    ['coreImplementation', 'Upgraded'],
    ['coreImplementation', 'Initialized'],
  ],
  ownershipStarted: [
    ['coreImplementation', 'OwnershipTransferStarted'],
  ],
  ownershipChanged: [
    ['coreImplementation', 'OwnershipTransferred'],
    ['identityRegistry', 'OwnerChanged'],
  ],
  role: [
    ['coreImplementation', 'CourtCreated'],
    ['coreImplementation', 'CourtModified'],
    ['coreImplementation', 'DisputeKitCreated'],
    ['coreImplementation', 'DisputeKitEnabled'],
    ['coreImplementation', 'Paused'],
    ['coreImplementation', 'Unpaused'],
    ['coreImplementation', 'ArbitrationPaused'],
    ['coreImplementation', 'ArbitrationUnpaused'],
    ['coreImplementation', 'ArbitrableWhitelistChanged'],
    ['coreImplementation', 'AcceptedFeeToken'],
    ['sortitionImplementation', 'StakeWeightStrategyChanged'],
    ['disputeKitImplementation', 'NextRoundSettingsChanged'],
    ['ratesConverter', 'NewCurrencyRate'],
    ['stakeRegistry', 'ManagerSet'],
    ['stakeRegistry', 'ManagerChangeScheduled'],
    ['stakeRegistry', 'DepositorSet'],
    ['executor', 'AgreementCreated'],
    ['executor', 'AgreementUpdated'],
    ['optimisticAdapter', 'RequesterSet'],
    ['contentManager', 'ConfigChanged'],
    ['contentManager', 'IntentExecutorSet'],
    ['identityRegistry', 'IdentityVerified'],
    ['identityRegistry', 'AccountLinked'],
    ['identityRegistry', 'IdentityRevoked'],
  ],
};

export function buildEventTopics(artifactsDir = 'out') {
  const fromAbi = (role, name) => topic(abiEventSignature(artifactsDir, ARTIFACT_PATHS[role], name));
  const identityVerified = fromAbi('identityRegistry', 'IdentityVerified');
  const accountLinked = fromAbi('identityRegistry', 'AccountLinked');
  const identityRevoked = fromAbi('identityRegistry', 'IdentityRevoked');
  return {
    upgradeTopics: new Set([
      ...PRIVILEGED_EVENT_SPEC.upgrade.map(([role, name]) => fromAbi(role, name)),
      topic('AdminChanged(address,address)'),
      topic('BeaconUpgraded(address)'),
    ]),
    ownershipStartedTopic: fromAbi('coreImplementation', 'OwnershipTransferStarted'),
    ownershipChangedTopics: new Set(PRIVILEGED_EVENT_SPEC.ownershipChanged.map(([role, name]) => fromAbi(role, name))),
    identityVerifiedTopic: identityVerified,
    accountLinkedTopic: accountLinked,
    identityRevokedTopic: identityRevoked,
    roleTopics: new Set(PRIVILEGED_EVENT_SPEC.role.map(([role, name]) => fromAbi(role, name))),
    executeVoteTopic: topic('ExecuteVote(uint256)'),
    approvalTopic: topic(abiEventSignature(artifactsDir, 'MockMiniMeHoney.sol/MockMiniMeHoney.json', 'Approval')),
  };
}

export function expectedCreations(useOptimisticIdentityRegistry) {
  return [
    'coreImplementation', 'sortitionImplementation', 'disputeKitImplementation', 'ratesConverter',
    'sortition', 'disputeKit', 'core', 'stakeRegistry', 'optimisticAdapter',
    ...(useOptimisticIdentityRegistry ? ['optimisticIdentityRegistry'] : []),
    'identityRegistry', 'delegationRegistry', 'eligibility', 'weighting', 'executor',
    'contentManager', 'approveAndCallAdapter', 'agreementAdapter', 'readinessGuard',
  ];
}

export function configDigest(config) {
  const agreementHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'f(address,bytes,address,uint256,string)',
      lower(config.agreement.app),
      lower(config.agreement.content),
      lower(config.agreement.previousArbitrator),
      String(BigInt(config.agreement.previousSettingId)),
      String(config.agreement.title),
    ),
  );
  const policyHash = (p) => cast(
    'keccak',
    cast(
      'abi-encode',
      'f(uint256,uint256,bool,uint256,uint256,uint256[])',
      String(BigInt(p.alpha)),
      String(BigInt(p.feePerKeeper)),
      String(Boolean(p.hiddenVotes)),
      String(BigInt(p.keepersForAppealJump)),
      String(BigInt(p.minStake)),
      '[' + p.periods.map((v) => String(BigInt(v))).join(',') + ']',
    ),
  );
  const automationHash = policyHash(config.automation);
  const humanHash = policyHash(config.human);
  const contentHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'f(uint64,uint256,address)',
      String(BigInt(config.content.responseDuration)),
      String(BigInt(config.content.sideFundingTarget)),
      lower(config.content.treasury),
    ),
  );
  const coreHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'f(uint256,uint256,uint64,uint8,uint256,uint256,uint256,uint256,uint256,uint256)',
      String(BigInt(config.core.automationKeepers)),
      String(BigInt(config.core.classicKit)),
      String(BigInt(config.core.feeRate)),
      String(BigInt(config.core.feeRateDecimals)),
      String(BigInt(config.core.humanKeepers)),
      String(BigInt(config.core.maxDrawingTime)),
      String(BigInt(config.core.maxStakePerKeeper)),
      String(BigInt(config.core.maxTotalStaked)),
      String(BigInt(config.core.minStakingTime)),
      String(BigInt(config.core.treeBranching)),
    ),
  );
  const executorHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'f(uint64,uint256,uint64,uint64,string,uint64,uint256)',
      String(BigInt(config.executor.challengeDuration)),
      String(BigInt(config.executor.challengerBond)),
      String(BigInt(config.executor.executionWindow)),
      String(BigInt(config.executor.finalityDelay)),
      String(config.executor.metadataURI),
      String(BigInt(config.executor.responseDuration)),
      String(BigInt(config.executor.submitterBond)),
    ),
  );
  const identityHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'f(uint256,uint256,uint64,uint64,uint256,uint64,bool)',
      String(BigInt(config.identity.applicationBond)),
      String(BigInt(config.identity.challengeBond)),
      String(BigInt(config.identity.challengeDuration)),
      String(BigInt(config.identity.exitDelay)),
      String(BigInt(config.identity.responseBond)),
      String(BigInt(config.identity.responseDuration)),
      String(Boolean(config.identity.useOptimisticIdentityRegistry)),
    ),
  );
  return cast(
    'keccak',
    cast(
      'abi-encode',
      'f(bytes32,bytes32,uint256,bytes32,bytes32,address,address,bytes32,address,address,bytes32,bytes32,address,address)',
      agreementHash,
      automationHash,
      String(BigInt(config.chainId)),
      contentHash,
      coreHash,
      lower(config.dao),
      lower(config.deployer),
      executorHash,
      lower(config.guardian),
      lower(config.honey),
      humanHash,
      identityHash,
      lower(config.rng),
      lower(config.wrappedNative),
    ),
  );
}

export function legacyDigest(legacy) {
  return cast(
    'keccak',
    cast(
      'abi-encode',
      'f(address,address,address,address)',
      lower(legacy.acl),
      lower(legacy.convictionVoting),
      lower(legacy.decisionVoting),
      lower(legacy.kernel),
    ),
  );
}

export function contextHash(config, legacy, addresses, policy, startNonce, mode) {
  const fields = ADDRESS_KEYS.map((key) => lower(addresses[key]));
  const addressTypes = fields.map(() => 'address').join(',');
  const modeHash = topic(mode);
  return cast(
    'keccak',
    cast(
      'abi-encode',
      `bind(bytes32,bytes32,uint256,(${addressTypes}),(address[],uint256,uint256),bytes32)`,
      configDigest(config),
      legacyDigest(legacy),
      String(BigInt(startNonce)),
      '(' + fields.join(',') + ')',
      '([' + policy.keepers.map(lower).join(',') + '],' + String(BigInt(policy.minimumKeepers)) + ',' + String(BigInt(policy.minimumStake)) + ')',
      modeHash,
    ),
  );
}

function readJsonWithBigInts(file) {
  return JSON.parse(readFileSync(file, 'utf8'), (_, value, { source } = {}) =>
    typeof value === 'number' && !Number.isSafeInteger(value) && /^\d+$/.test(source) ? BigInt(source) : value);
}

export function loadTxHashes(input) {
  if (Array.isArray(input)) return input.map(lower);
  if (typeof input === 'string') {
    if (input.includes(',') || HASH.test(input.trim())) {
      return input.split(',').map((s) => s.trim().toLowerCase()).filter(Boolean);
    }
    const parsed = JSON.parse(readFileSync(input, 'utf8'));
    if (Array.isArray(parsed)) return parsed.map(lower);
    if (Array.isArray(parsed?.transactions)) {
      return parsed.transactions
        .filter((tx) => !tx.transaction?.to)
        .sort((a, b) => compareBigInt(BigInt(a.transaction.nonce), BigInt(b.transaction.nonce)))
        .map((tx) => lower(tx.hash));
    }
    if (Array.isArray(parsed?.txHashes)) return parsed.txHashes.map(lower);
  }
  throw new Error('Could not parse deployment transaction hashes');
}

function abiEncode(sig, ...args) {
  return cast('abi-encode', sig, ...args.map(String)).slice(2);
}

function calldata(sig, ...args) {
  return cast('calldata', sig, ...args.map(String));
}

function buildExpectedCreationInputs(config, d, artifactsDir) {
  const human = config.human;
  const optimisticExtraData = '0x' + abiEncode('f(uint256,uint256,uint256)', 2, config.core.automationKeepers, config.core.classicKit);
  const agreementExtraData = '0x' + abiEncode('f(uint256,uint256,uint256)', 1, config.core.humanKeepers, config.core.classicKit);
  const selectedRegistry = config.identity.useOptimisticIdentityRegistry ? d.optimisticIdentityRegistry : d.identityRegistry;

  const sortitionInit = calldata(
    'initialize(address,address,uint256,uint256,address,uint256,uint256)',
    config.dao, d.core, config.core.minStakingTime, config.core.maxDrawingTime,
    config.rng, config.core.maxStakePerKeeper, config.core.maxTotalStaked,
  );
  const kitInit = calldata('initialize(address,address,address)', config.dao, d.core, config.wrappedNative);
  const coreParams = '[' + [human.minStake, human.alpha, human.feePerKeeper, human.keepersForAppealJump].map(String).join(',') + ']';
  const humanPeriods = '[' + human.periods.map(String).join(',') + ']';
  const branching = '0x' + abiEncode('f(uint256)', config.core.treeBranching);
  const coreInit = calldata(
    'initialize(address,address,address,address,address,bool,uint256[4],uint256[4],bytes,address,address,address,address)',
    config.dao, config.guardian, ZERO, ZERO, d.disputeKit, String(human.hiddenVotes),
    coreParams, humanPeriods, branching, d.sortition, config.wrappedNative, ZERO, d.ratesConverter,
  );

  const encodedArgs = {
    coreImplementation: '',
    sortitionImplementation: '',
    disputeKitImplementation: '',
    ratesConverter: abiEncode('f(address,address,uint64,uint8)', config.dao, config.honey, config.core.feeRate, config.core.feeRateDecimals),
    sortition: abiEncode('f(address,bytes)', d.sortitionImplementation, sortitionInit),
    disputeKit: abiEncode('f(address,bytes)', d.disputeKitImplementation, kitInit),
    core: abiEncode('f(address,bytes)', d.coreImplementation, coreInit),
    stakeRegistry: abiEncode('f(address,address)', config.honey, config.dao),
    optimisticAdapter: abiEncode('f(address,address,bytes,uint64,address)',
      d.core, config.honey, optimisticExtraData, config.executor.finalityDelay, config.dao),
    optimisticIdentityRegistry: config.identity.useOptimisticIdentityRegistry
      ? abiEncode('f(address,address,uint256,uint256,uint256,uint64,uint64,uint64)',
        d.stakeRegistry, d.optimisticAdapter, config.identity.applicationBond, config.identity.challengeBond,
        config.identity.responseBond, config.identity.challengeDuration, config.identity.responseDuration, config.identity.exitDelay)
      : '',
    identityRegistry: abiEncode('f(address)', config.dao),
    delegationRegistry: abiEncode('f(address,address)', selectedRegistry, d.sortition),
    eligibility: abiEncode('f(address,address,uint96,uint96)', selectedRegistry, d.delegationRegistry, 1, 2),
    weighting: abiEncode('f(uint96,uint96,address)', 1, 2, d.eligibility),
    executor: abiEncode('f(address)', config.dao),
    contentManager: abiEncode('f(address,address,address,uint256,uint64,address)',
      d.stakeRegistry, d.optimisticAdapter, config.content.treasury,
      config.content.sideFundingTarget, config.content.responseDuration, config.dao),
    approveAndCallAdapter: abiEncode('f(address,address,address)', config.honey, d.stakeRegistry, d.contentManager),
    agreementAdapter: abiEncode('f(address,address,address,bytes)', d.core, config.honey, config.agreement.app, agreementExtraData),
    readinessGuard: '',
  };

  const inputs = {};
  for (const name of expectedCreations(config.identity.useOptimisticIdentityRegistry)) {
    const artifact = JSON.parse(readFileSync(resolve(artifactsDir, ARTIFACT_PATHS[name]), 'utf8'));
    const bytecode = lower(artifact.bytecode?.object);
    requireThat(bytecode && HEX.test(bytecode) && bytecode !== '0x', 'Missing compiled creation bytecode for ' + name);
    inputs[name] = bytecode + encodedArgs[name];
  }
  return {
    inputs,
    proxyInitializers: {
      sortition: sortitionInit,
      disputeKit: kitInit,
      core: coreInit,
    },
  };
}

export function buildExpectedRuntime(artifact, immutableValues) {
  const object = lower(artifact.deployedBytecode?.object);
  requireThat(object && HEX.test(object) && object !== '0x', 'Missing compiled runtime bytecode');
  const refs = artifact.deployedBytecode?.immutableReferences ?? {};
  const sortedIds = Object.keys(refs).sort((a, b) => Number(a) - Number(b));
  requireThat(
    sortedIds.length === immutableValues.length,
    `Immutable count mismatch: artifact has ${sortedIds.length}, expected ${immutableValues.length}`,
  );
  const chars = [...object.slice(2)];
  for (let i = 0; i < sortedIds.length; i++) {
    const word = wordHex(immutableValues[i]);
    for (const { start, length } of refs[sortedIds[i]]) {
      requireThat(length === 32 && 2 * (start + length) <= chars.length, 'Invalid immutable reference span');
      for (let j = 0; j < 64; j++) {
        chars[2 * start + j] = word[j];
      }
    }
  }
  return '0x' + chars.join('');
}

function expectedImmutableValues(name, config, d) {
  const selectedRegistry = config.identity.useOptimisticIdentityRegistry ? d.optimisticIdentityRegistry : d.identityRegistry;
  switch (name) {
    case 'coreImplementation': return [d.coreImplementation];
    case 'sortitionImplementation': return [d.sortitionImplementation];
    case 'disputeKitImplementation': return [d.disputeKitImplementation];
    case 'stakeRegistry': return [config.honey];
    case 'optimisticAdapter': return [d.core, config.honey, config.executor.finalityDelay];
    case 'optimisticIdentityRegistry': return [
      d.stakeRegistry, d.optimisticAdapter, config.identity.applicationBond, config.identity.challengeBond,
      config.identity.responseBond, config.identity.challengeDuration, config.identity.responseDuration, config.identity.exitDelay,
    ];
    case 'delegationRegistry': return [selectedRegistry, d.sortition];
    case 'eligibility': return [selectedRegistry, d.delegationRegistry, 1, 2];
    case 'weighting': return [1, 2, d.eligibility];
    case 'contentManager': return [d.stakeRegistry];
    case 'approveAndCallAdapter': return [config.honey, d.stakeRegistry, d.contentManager];
    case 'agreementAdapter': return [d.core, config.honey, config.agreement.app];
    default: return [];
  }
}

async function fetchLogsChunked(rpc, filter, fromBlock, toBlock, chunkSize = 10_000n) {
  const all = [];
  for (let start = fromBlock; start <= toBlock; start += chunkSize) {
    const end = start + chunkSize - 1n < toBlock ? start + chunkSize - 1n : toBlock;
    const [logs] = await rpc([['eth_getLogs', [{ ...filter, fromBlock: quantity(start), toBlock: quantity(end) }]]]);
    requireThat(Array.isArray(logs), 'Invalid eth_getLogs response');
    all.push(...logs);
  }
  return all;
}

export async function verifyDeployment({
  rpc,
  config,
  legacy,
  addresses,
  policy,
  deployer,
  startNonce,
  txHashes,
  endBlock,
  mode = 'pre-setup',
  artifactsDir = 'out',
  requireFinalized = true,
  proxyBindingsPath,
}) {
  requireThat(VALID_MODES.has(mode), 'Invalid verification mode: ' + mode);
  const through = BigInt(endBlock);
  const nonceStart = BigInt(startNonce);
  requireThat(nonceStart >= 0n, 'Invalid starting nonce');

  const expectedDeployer = lower(deployer);
  requireThat(ADDRESS.test(expectedDeployer) && expectedDeployer !== ZERO, 'Invalid deployer address');
  requireThat(expectedDeployer === lower(config.deployer), 'Deployer argument differs from config.deployer');

  requireThat(
    legacy && ['acl', 'convictionVoting', 'decisionVoting', 'kernel'].every(
      (key) => typeof legacy[key] === 'string' && ADDRESS.test(legacy[key]) && lower(legacy[key]) !== ZERO,
    ),
    'Invalid legacy configuration addresses',
  );

  const dao = lower(config.dao);
  const honey = lower(config.honey);
  const wrappedNative = lower(config.wrappedNative);
  const rng = lower(config.rng);
  const optimistic = Boolean(config.identity.useOptimisticIdentityRegistry);

  const keepers = (policy.keepers ?? []).map(lower);
  requireThat(
    keepers.length > 0 && keepers.every((a) => ADDRESS.test(a) && a !== ZERO) && new Set(keepers).size === keepers.length,
    'Invalid Keeper policy list',
  );
  requireThat(
    Number.isSafeInteger(Number(policy.minimumKeepers)) && Number(policy.minimumKeepers) > 0
      && Number(policy.minimumKeepers) <= keepers.length && BigInt(policy.minimumStake) > 0n,
    'Invalid readiness thresholds',
  );

  const d = Object.fromEntries(ADDRESS_KEYS.map((key) => [key, lower(addresses[key])]));
  requireThat(Object.values(d).every((a) => ADDRESS.test(a)), 'Invalid stack addresses');
  requireThat(optimistic ? d.optimisticIdentityRegistry !== ZERO : d.optimisticIdentityRegistry === ZERO,
    'Optimistic identity registry address does not match config');

  const [chainId, latestBlock, ...finalizedResp] = await rpc([
    ['eth_chainId', []],
    ['eth_getBlockByNumber', ['latest', false]],
    ...(requireFinalized ? [['eth_getBlockByNumber', ['finalized', false]]] : []),
  ]);
  requireThat(BigInt(chainId) === BigInt(config.chainId), 'Chain ID mismatch');
  requireThat(
    latestBlock && typeof latestBlock === 'object'
      && typeof latestBlock.number === 'string' && QUANTITY.test(latestBlock.number)
      && (latestBlock.hash === undefined || (typeof latestBlock.hash === 'string' && HASH.test(latestBlock.hash))),
    'Could not read latest block',
  );
  const latestBlockNumber = BigInt(latestBlock.number);
  const latestBlockHash = typeof latestBlock.hash === 'string' ? lower(latestBlock.hash) : null;
  requireThat(through <= latestBlockNumber, 'End block exceeds latest chain height');
  let finalizedBlockNumber = null;
  let finalizedBlockHash = '0x' + '00'.repeat(32);
  if (requireFinalized) {
    const finalizedBlock = finalizedResp[0];
    requireThat(
      finalizedBlock && typeof finalizedBlock === 'object'
        && typeof finalizedBlock.number === 'string' && QUANTITY.test(finalizedBlock.number)
        && typeof finalizedBlock.hash === 'string' && HASH.test(finalizedBlock.hash),
      'Missing or malformed finalized block',
    );
    finalizedBlockNumber = BigInt(finalizedBlock.number);
    finalizedBlockHash = lower(finalizedBlock.hash);
    requireThat(finalizedBlockNumber <= latestBlockNumber, 'Inconsistent finalized block height exceeds latest');
    if (finalizedBlockNumber === latestBlockNumber && latestBlockHash) {
      requireThat(finalizedBlockHash === latestBlockHash, 'Finalized block hash differs from latest block hash');
    }
    requireThat(through <= finalizedBlockNumber, 'Choose a pinned finalized block');
  }
  const [anchor] = await rpc([['eth_getBlockByNumber', [quantity(through), false]]]);
  requireThat(
    anchor && typeof anchor === 'object'
      && typeof anchor.number === 'string' && QUANTITY.test(anchor.number)
      && typeof anchor.hash === 'string' && HASH.test(anchor.hash)
      && BigInt(anchor.number) === through,
    'Could not read pinned end block',
  );
  if (latestBlockNumber === through && latestBlockHash) {
    requireThat(lower(anchor.hash) === latestBlockHash, 'Pinned block hash differs from latest block hash');
  }
  if (requireFinalized && finalizedBlockNumber === through) {
    requireThat(lower(anchor.hash) === finalizedBlockHash, 'Pinned block hash differs from finalized block hash');
  }

  // 1. Verify deployment transactions: consecutive from startNonce, from deployer, succeeded, CREATE addresses match.
  const creationNames = expectedCreations(optimistic);
  const hashes = loadTxHashes(txHashes);
  requireThat(
    hashes.length === creationNames.length && hashes.every((h) => HASH.test(h)) && new Set(hashes).size === hashes.length,
    `Expected ${creationNames.length} distinct deployment transaction hashes, got ${hashes.length}`,
  );

  const txAndReceipts = await rpc(hashes.flatMap((h) => [
    ['eth_getTransactionByHash', [h]],
    ['eth_getTransactionReceipt', [h]],
  ]));

  const byNonce = new Map();
  for (let i = 0; i < hashes.length; i++) {
    const tx = txAndReceipts[2 * i];
    const receipt = txAndReceipts[2 * i + 1];
    requireThat(tx && receipt && lower(tx.hash) === hashes[i] && lower(receipt.transactionHash) === hashes[i],
      'Missing deployment transaction or receipt for ' + hashes[i]);
    const txNonce = BigInt(tx.nonce);
    requireThat(!byNonce.has(txNonce), 'Duplicate nonce in deployment transactions: ' + txNonce);
    byNonce.set(txNonce, { tx, receipt, hash: hashes[i] });
  }

  // 2. Re-derive every creation input byte-for-byte from the pinned build and config.
  const { inputs: expectedInputs, proxyInitializers } = buildExpectedCreationInputs(config, d, artifactsDir);
  const creationTxHashes = new Set();
  const creationTxByRole = new Map();
  const creationBlockByAddress = new Map();
  const receiptBlocks = new Map();
  let minCreationBlock;

  for (let i = 0; i < creationNames.length; i++) {
    const name = creationNames[i];
    const expectedNonce = nonceStart + BigInt(i);
    const entry = byNonce.get(expectedNonce);
    requireThat(entry, `Missing deployment transaction at consecutive nonce ${expectedNonce} (${name})`);
    const { tx, receipt, hash } = entry;
    requireThat(lower(tx.from) === expectedDeployer && lower(receipt.from) === expectedDeployer,
      `Deployment transaction at nonce ${expectedNonce} (${name}) was not sent by deployer`);
    requireThat(tx.to === null, `Deployment transaction at nonce ${expectedNonce} (${name}) is not a CREATE`);
    requireThat(BigInt(tx.value ?? 0) === 0n, `Deployment transaction at nonce ${expectedNonce} (${name}) sent nonzero value`);
    requireThat(BigInt(receipt.status) === 1n, `Deployment transaction at nonce ${expectedNonce} (${name}) reverted`);

    const blockNum = BigInt(receipt.blockNumber);
    requireThat(blockNum <= through && BigInt(tx.blockNumber) === blockNum && lower(receipt.blockHash) === lower(tx.blockHash),
      `Deployment transaction at nonce ${expectedNonce} (${name}) has invalid block location`);
    const priorBlockHash = receiptBlocks.get(receipt.blockNumber);
    requireThat(!priorBlockHash || priorBlockHash === lower(receipt.blockHash), 'Conflicting deployment receipt block hash');
    receiptBlocks.set(receipt.blockNumber, lower(receipt.blockHash));

    const derived = cast('compute-address', expectedDeployer, '--nonce', String(expectedNonce)).split(/\s+/).at(-1);
    const created = lower(receipt.contractAddress);
    requireThat(created && created === derived && created === d[name],
      `CREATE address mismatch at nonce ${expectedNonce} (${name}): expected ${d[name]}, derived ${derived}, got ${created}`);

    requireThat(lower(tx.input) === expectedInputs[name],
      `Creation input mismatch at nonce ${expectedNonce} (${name})`);

    creationTxHashes.add(hash);
    creationTxByRole.set(name, hash);
    creationBlockByAddress.set(created, blockNum);
    if (minCreationBlock === undefined || blockNum < minCreationBlock) minCreationBlock = blockNum;
  }

  // Verify all deployment receipt blocks are canonical.
  const blockEntries = [...receiptBlocks.entries()];
  const canonicalBlocks = await rpc(blockEntries.map(([num]) => ['eth_getBlockByNumber', [num, false]]));
  for (let i = 0; i < blockEntries.length; i++) {
    requireThat(canonicalBlocks[i] && lower(canonicalBlocks[i].hash) === blockEntries[i][1],
      'Deployment receipt block is not canonical: ' + blockEntries[i][0]);
  }

  // 3. Compare deployed runtime code of every proxy, implementation and direct contract against compiled artifacts
  //    with immutables filled in from expected values.
  const stackAddresses = creationNames.map((name) => d[name]);
  requireThat(new Set(stackAddresses).size === stackAddresses.length, 'Duplicate stack addresses');
  const codes = await rpc(stackAddresses.map((addr) => ['eth_getCode', [addr, quantity(through)]]));
  for (let i = 0; i < creationNames.length; i++) {
    const name = creationNames[i];
    const artifact = JSON.parse(readFileSync(resolve(artifactsDir, ARTIFACT_PATHS[name]), 'utf8'));
    const expectedRuntime = buildExpectedRuntime(artifact, expectedImmutableValues(name, config, d));
    const actualCode = lower(codes[i]);
    requireThat(actualCode === expectedRuntime,
      `Deployed runtime bytecode mismatch for ${name} (${d[name]})`);
  }

  // 4. Verify RNG wiring: direct BlockHashRNG implementation & runtime hash, lookahead > 0, no pending request before cutover,
  //    sortition phase, outstanding draws, and zero cases / deferred intake before cutover.
  const [
    rngCode, rngImplSlot, rngAdminSlot, rngBeaconSlot, rngLookaheadRaw, rngReqTsRaw,
    sortitionPhaseRaw, sortitionDrawsRaw, sortitionRandRaw,
    coreDisputesLenRaw, coreWhitelistCountRaw,
    executorNextAgreementRaw, executorNextActionRaw, executorNextChallengeRaw,
    contentNextChallengeRaw, contentIntentExecCountRaw,
    optimisticNextDisputeRaw, optimisticRequesterCountRaw,
    stakeManagerCountRaw, stakeDepositorCountRaw,
  ] = await rpc([
    ['eth_getCode', [rng, quantity(through)]],
    ['eth_getStorageAt', [rng, IMPLEMENTATION_SLOT, quantity(through)]],
    ['eth_getStorageAt', [rng, ADMIN_SLOT, quantity(through)]],
    ['eth_getStorageAt', [rng, BEACON_SLOT, quantity(through)]],
    ['eth_call', [{ to: rng, data: calldata('lookaheadTime()') }, quantity(through)]],
    ['eth_call', [{ to: rng, data: calldata('requestTimestamp()') }, quantity(through)]],
    ['eth_call', [{ to: d.sortition, data: calldata('phase()') }, quantity(through)]],
    ['eth_call', [{ to: d.sortition, data: calldata('disputesWithoutJurors()') }, quantity(through)]],
    ['eth_call', [{ to: d.sortition, data: calldata('randomNumber()') }, quantity(through)]],
    ['eth_getStorageAt', [d.core, DISPUTES_SLOT, quantity(through)]],
    ['eth_call', [{ to: d.core, data: calldata('arbitrableWhitelistCount()') }, quantity(through)]],
    ['eth_call', [{ to: d.executor, data: calldata('nextAgreementId()') }, quantity(through)]],
    ['eth_call', [{ to: d.executor, data: calldata('nextActionId()') }, quantity(through)]],
    ['eth_call', [{ to: d.executor, data: calldata('nextChallengeId()') }, quantity(through)]],
    ['eth_call', [{ to: d.contentManager, data: calldata('nextChallengeId()') }, quantity(through)]],
    ['eth_call', [{ to: d.contentManager, data: calldata('intentExecutorCount()') }, quantity(through)]],
    ['eth_call', [{ to: d.optimisticAdapter, data: calldata('nextLocalDisputeId()') }, quantity(through)]],
    ['eth_call', [{ to: d.optimisticAdapter, data: calldata('disputeRequesterCount()') }, quantity(through)]],
    ['eth_call', [{ to: d.stakeRegistry, data: calldata('managerContextCount()') }, quantity(through)]],
    ['eth_call', [{ to: d.stakeRegistry, data: calldata('depositorCount()') }, quantity(through)]],
  ]);
  requireThat(
    BigInt(rngImplSlot) === 0n && BigInt(rngAdminSlot) === 0n && BigInt(rngBeaconSlot) === 0n,
    'RNG must not have ERC-1967 proxy slots set',
  );
  const rngLookahead = BigInt(rngLookaheadRaw);
  requireThat(rngLookahead > 0n, 'RNG lookaheadTime must be positive');
  const rngArtifact = JSON.parse(readFileSync(resolve(artifactsDir, 'BlockhashRNG.sol/BlockHashRNG.json'), 'utf8'));
  const expectedRngRuntime = buildExpectedRuntime(rngArtifact, [rngLookahead]);
  requireThat(lower(rngCode) === expectedRngRuntime, 'RNG runtime bytecode does not match compiled BlockHashRNG');
  const rngRuntimeHash = cast('keccak', expectedRngRuntime);

  if (mode !== 'post-cutover') {
    requireThat(BigInt(rngReqTsRaw) === 0n, 'RNG has a pending or prior request before cutover');
    requireThat(BigInt(sortitionPhaseRaw) === 0n, 'Sortition is not in staking phase before cutover');
    requireThat(BigInt(sortitionDrawsRaw) === 0n, 'Sortition has outstanding draws before cutover');
    requireThat(BigInt(sortitionRandRaw) === 0n, 'Sortition has a stale random number before cutover');
    requireThat(BigInt(coreDisputesLenRaw) === 0n, 'Core already has disputes before cutover');
    requireThat(BigInt(coreWhitelistCountRaw) === 0n, 'Core arbitrable allowlist must remain empty before cutover');
    requireThat(BigInt(executorNextAgreementRaw) === 1n, 'Executor agreement must remain deferred before cutover');
    requireThat(BigInt(executorNextActionRaw) === 1n, 'Executor already has actions before cutover');
    requireThat(BigInt(executorNextChallengeRaw) === 1n, 'Executor already has challenges before cutover');
    requireThat(BigInt(contentNextChallengeRaw) === 1n, 'ContentChallengeManager already has challenges before cutover');
    requireThat(BigInt(contentIntentExecCountRaw) === 0n, 'ContentChallengeManager intent executors must remain empty before cutover');
    requireThat(BigInt(optimisticNextDisputeRaw) === 0n, 'Optimistic adapter already has disputes before cutover');
    requireThat(BigInt(optimisticRequesterCountRaw) === 0n, 'Optimistic adapter requesters must remain empty before cutover');
    requireThat(BigInt(stakeManagerCountRaw) === 0n, 'StakeRegistry managers must remain empty before cutover');
    requireThat(BigInt(stakeDepositorCountRaw) === 0n, 'StakeRegistry depositors must remain empty before cutover');
  }

  // 5. Scan stack contract logs from creation block to endBlock for upgrade, ownership, role, identity and approval events.
  const {
    upgradeTopics: UPGRADE_TOPICS,
    ownershipStartedTopic: OWNERSHIP_STARTED_TOPIC,
    ownershipChangedTopics: OWNERSHIP_CHANGED_TOPICS,
    identityVerifiedTopic: IDENTITY_VERIFIED_TOPIC,
    accountLinkedTopic: ACCOUNT_LINKED_TOPIC,
    identityRevokedTopic: IDENTITY_REVOKED_TOPIC,
    roleTopics: ROLE_TOPICS,
    executeVoteTopic: EXECUTE_VOTE_TOPIC,
    approvalTopic: APPROVAL_TOPIC,
  } = buildEventTopics(artifactsDir);

  const daoTxCache = new Map();
  async function isDaoExecuted(txHash) {
    if (daoTxCache.has(txHash)) return daoTxCache.get(txHash);
    const [tx, receipt] = await rpc([
      ['eth_getTransactionByHash', [txHash]],
      ['eth_getTransactionReceipt', [txHash]],
    ]);
    const ok = Boolean(
      tx && receipt && BigInt(receipt.status) === 1n && lower(tx.blockHash) === lower(receipt.blockHash)
      && (
        lower(tx.to) === dao
        || receipt.logs.some((l) => lower(l.address) === dao && lower(l.topics?.[0]) === EXECUTE_VOTE_TOPIC)
      ),
    );
    daoTxCache.set(txHash, ok);
    return ok;
  }

  const stackLogs = await fetchLogsChunked(rpc, { address: stackAddresses }, minCreationBlock, through);
  stackLogs.sort((a, b) => compareBigInt(BigInt(a.blockNumber), BigInt(b.blockNumber))
    || compareBigInt(BigInt(a.logIndex), BigInt(b.logIndex)));

  const identityStatus = new Map();
  const accountToIdentity = new Map();

  for (const log of stackLogs) {
    const addr = lower(log.address);
    const createdAt = creationBlockByAddress.get(addr);
    if (createdAt === undefined || BigInt(log.blockNumber) < createdAt) continue;
    const txHash = lower(log.transactionHash);
    const topic0 = lower(log.topics?.[0]);
    const isCreation = creationTxHashes.has(txHash);

    if (UPGRADE_TOPICS.has(topic0)) {
      requireThat(isCreation, `Unexpected proxy upgrade or reinitialization event on ${addr} in ${txHash}`);
      continue;
    }

    if (topic0 === OWNERSHIP_STARTED_TOPIC) {
      throw new Error(`Ownership transfer started on ${addr} in ${txHash}`);
    }

    if (OWNERSHIP_CHANGED_TOPICS.has(topic0)) {
      const prevOwner = topicAddress(log.topics[1]);
      const newOwner = topicAddress(log.topics[2]);
      if (isCreation) {
        requireThat(prevOwner === ZERO && newOwner === dao,
          `Unexpected initial ownership event on ${addr} in ${txHash}: ${prevOwner} -> ${newOwner}`);
      } else {
        requireThat(await isDaoExecuted(txHash) && newOwner === dao,
          `Unauthorized ownership change on ${addr} in ${txHash}: ${prevOwner} -> ${newOwner}`);
      }
      continue;
    }

    if (ROLE_TOPICS.has(topic0)) {
      if (!isCreation) {
        requireThat(await isDaoExecuted(txHash),
          `Privileged role or configuration event outside DAO execution on ${addr} in ${txHash}`);
      }
      if (addr === d.identityRegistry) {
        if (topic0 === IDENTITY_VERIFIED_TOPIC) {
          identityStatus.set(topicAddress(log.topics[1]), 'verified');
        } else if (topic0 === IDENTITY_REVOKED_TOPIC) {
          identityStatus.set(topicAddress(log.topics[1]), 'revoked');
        } else if (topic0 === ACCOUNT_LINKED_TOPIC) {
          accountToIdentity.set(topicAddress(log.topics[1]), topicAddress(log.topics[2]));
        }
      }
    }
  }

  // Reconcile IdentityRegistry enrollment state when using the DAO-managed registry.
  if (!optimistic) {
    const verifiedIds = [...identityStatus.entries()].filter(([, st]) => st === 'verified').map(([id]) => id);
    const activeLinks = [...accountToIdentity.entries()].filter(([, id]) => identityStatus.get(id) === 'verified');
    if (mode === 'pre-setup') {
      requireThat(verifiedIds.length === 0 && activeLinks.length === 0,
        `Unexpected verified identities before setup: ${verifiedIds.join(', ')}`);
    } else {
      const expectedSet = new Set(keepers);
      requireThat(
        verifiedIds.length === expectedSet.size && verifiedIds.every((id) => expectedSet.has(id)),
        `Verified identities mismatch: expected [${keepers.join(', ')}], got [${verifiedIds.join(', ')}]`,
      );
      requireThat(
        activeLinks.length === expectedSet.size
          && activeLinks.every(([acct, id]) => acct === id && expectedSet.has(acct)),
        'Linked Keeper accounts do not match exact self-linked policy list',
      );
    }
  }

  // 6. Approval event reconciliation from each stack contract's creation for every spender.
  const allowedTransientApprovals = new Set([
    `${d.approveAndCallAdapter}:${d.stakeRegistry}`,
    `${d.contentManager}:${d.optimisticAdapter}`,
    `${d.optimisticAdapter}:${d.core}`,
    `${d.agreementAdapter}:${d.core}`,
    `${d.disputeKit}:${d.core}`,
  ]);
  const tokens = [...new Set([honey, wrappedNative])];
  const ownerTopics = stackAddresses.map(padAddress);
  const seenApprovals = new Map();

  for (const token of tokens) {
    const approvalLogs = await fetchLogsChunked(
      rpc,
      { address: token, topics: [APPROVAL_TOPIC, ownerTopics] },
      minCreationBlock,
      through,
    );
    for (const log of approvalLogs) {
      const owner = topicAddress(log.topics[1]);
      const createdAt = creationBlockByAddress.get(owner);
      if (createdAt === undefined || BigInt(log.blockNumber) < createdAt) continue;
      const spender = topicAddress(log.topics[2]);
      const value = BigInt(log.data);
      const pairKey = `${owner}:${spender}`;
      if (owner === d.core || !allowedTransientApprovals.has(pairKey)) {
        if (value !== 0n) {
          throw new Error(`Unexpected token approval from ${owner} to ${spender} on ${token} in ${log.transactionHash}`);
        }
      }
      seenApprovals.set(`${token}:${pairKey}`, { token, owner, spender });
    }
  }

  if (seenApprovals.size > 0) {
    const checks = [...seenApprovals.values()];
    const results = await rpc(checks.map(({ token, owner, spender }) => [
      'eth_call',
      [{ to: token, data: calldata('allowance(address,address)', owner, spender) }, quantity(through)],
    ]));
    for (let i = 0; i < checks.length; i++) {
      requireThat(BigInt(results[i]) === 0n,
        `Nonzero lingering token allowance from ${checks[i].owner} to ${checks[i].spender} on ${checks[i].token}`);
    }
  }

  // Re-verify pinned block anchor and finalized header consistency have not changed.
  const [finalAnchor, ...recheckFinalized] = await rpc([
    ['eth_getBlockByNumber', [quantity(through), false]],
    ...(requireFinalized ? [['eth_getBlockByNumber', ['finalized', false]]] : []),
  ]);
  requireThat(
    finalAnchor && typeof finalAnchor === 'object'
      && typeof finalAnchor.number === 'string' && QUANTITY.test(finalAnchor.number)
      && typeof finalAnchor.hash === 'string' && HASH.test(finalAnchor.hash)
      && BigInt(finalAnchor.number) === through
      && lower(finalAnchor.hash) === lower(anchor.hash),
    'Pinned block changed during verification',
  );
  if (requireFinalized) {
    const endFinalized = recheckFinalized[0];
    requireThat(
      endFinalized && typeof endFinalized === 'object'
        && typeof endFinalized.number === 'string' && QUANTITY.test(endFinalized.number)
        && typeof endFinalized.hash === 'string' && HASH.test(endFinalized.hash)
        && BigInt(endFinalized.number) >= through,
      'Missing or malformed finalized block',
    );
    const endFinalizedNumber = BigInt(endFinalized.number);
    const endFinalizedHash = lower(endFinalized.hash);
    if (endFinalizedNumber === through) {
      requireThat(endFinalizedHash === lower(anchor.hash), 'Pinned block hash differs from finalized block hash');
    }
    if (endFinalizedNumber === finalizedBlockNumber) {
      requireThat(endFinalizedHash === finalizedBlockHash, 'Finalized block hash changed during verification');
    }
  }

  const blockHash = lower(anchor.hash);
  const context = contextHash(config, legacy, d, policy, nonceStart, mode);
  const finalized = Boolean(requireFinalized);
  const passed = true;
  const outputHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'record(bytes32,uint256,bytes32,bool,bytes32,bool,bytes32,uint256)',
      blockHash,
      String(through),
      context,
      String(finalized),
      finalizedBlockHash,
      'true',
      rngRuntimeHash,
      String(nonceStart),
    ),
  );

  if (proxyBindingsPath) {
    const proxyBindings = [
      {
        role: 'core',
        address: d.core,
        implementation: d.coreImplementation,
        contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:KlerosCoreProxy',
        initializer: proxyInitializers.core,
        txHash: creationTxByRole.get('core'),
      },
      {
        role: 'sortition',
        address: d.sortition,
        implementation: d.sortitionImplementation,
        contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:SortitionModuleProxy',
        initializer: proxyInitializers.sortition,
        txHash: creationTxByRole.get('sortition'),
      },
      {
        role: 'disputeKit',
        address: d.disputeKit,
        implementation: d.disputeKitImplementation,
        contract: 'vendor/kleros-v2/contracts/src/proxy/KlerosProxies.sol:DisputeKitClassicProxy',
        initializer: proxyInitializers.disputeKit,
        txHash: creationTxByRole.get('disputeKit'),
      },
    ];
    writeFileSync(proxyBindingsPath, JSON.stringify(proxyBindings, null, 2) + '\n');
  }

  return {
    blockHash,
    blockNumber: through.toString(),
    context,
    finalized,
    finalizedBlockHash,
    outputHash,
    passed,
    rngRuntimeHash,
    startNonce: nonceStart.toString(),
  };
}

export function rpcReader(url, interval = 350, batchSize = 12) {
  requireThat(Number.isInteger(batchSize) && batchSize > 0, 'RPC batch size must be a positive integer');
  let id = 0;
  let sent = false;
  const isLoopback = /^http:\/\/(?:127\.0\.0\.1|localhost):\d+/.test(url);
  return async (requests) => {
    const result = [];
    for (let i = 0; i < requests.length; i += batchSize) {
      const calls = requests.slice(i, i + batchSize).map(([method, params]) => ({ id: ++id, method, params, jsonrpc: '2.0' }));
      if (sent && !isLoopback && interval > 0) await sleep(interval);
      sent = true;
      for (let retry = 0; ; ++retry) {
        const response = await fetch(url, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify(calls),
          signal: AbortSignal.timeout(45_000),
        });
        const rows = response.ok ? await response.json() : [];
        const rateLimited = response.status === 429
          || (Array.isArray(rows) && rows.some((r) => /rate limit|too many requests/i.test(r.error?.message ?? '')));
        // Public endpoints rate-limit by address over a rolling window, so back off for up to several minutes.
        if (rateLimited && retry < 10) {
          const seconds = Math.min(60, Math.max(5 * (retry + 1), Number(response.headers.get('retry-after')) || 0));
          await sleep(seconds * 1000);
          continue;
        }
        requireThat(response.ok && Array.isArray(rows), 'RPC rejected batch request: HTTP ' + response.status);
        const byId = new Map(rows.map((r) => [r.id, r]));
        for (const call of calls) {
          const reply = byId.get(call.id);
          requireThat(reply && !reply.error, `RPC ${call.method} failed: ${reply?.error?.message ?? 'missing response'}`);
          result.push(reply.result);
        }
        break;
      }
    }
    return result;
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const { values } = parseArgs({
    options: {
      config: { type: 'string' },
      legacy: { type: 'string' },
      addresses: { type: 'string' },
      policy: { type: 'string' },
      deployer: { type: 'string' },
      'start-nonce': { type: 'string' },
      'tx-hashes': { type: 'string' },
      block: { type: 'string' },
      mode: { type: 'string', default: 'pre-setup' },
      'rpc-url': { type: 'string' },
      artifacts: { type: 'string', default: 'out' },
      'allow-unfinalized': { type: 'boolean', default: false },
      'proxy-bindings': { type: 'string' },
    },
  });
  const rpcUrl = values['rpc-url'] ?? process.env.DISPUTES_VERIFY_RPC ?? process.env.RPC_URL;
  if (!values.config || !values.legacy || !values.addresses || !values.policy || !values.deployer
    || values['start-nonce'] === undefined || !values['tx-hashes'] || !values.block || !rpcUrl) {
    console.error(
      'Usage: node script/cutover/verify-deployment.mjs --config <file> --legacy <file> --addresses <file> --policy <file> '
      + '--deployer <addr> --start-nonce <n> --tx-hashes <file-or-csv> --block <n> '
      + '[--mode pre-setup|pre-cutover|before-agreement-switch|post-cutover] [--rpc-url <url>] [--artifacts out] '
      + '[--proxy-bindings <file>]',
    );
    process.exit(2);
  }
  const config = readJsonWithBigInts(values.config);
  const legacy = JSON.parse(readFileSync(values.legacy, 'utf8'));
  const addresses = JSON.parse(readFileSync(values.addresses, 'utf8'));
  const policy = readJsonWithBigInts(values.policy);
  const report = await verifyDeployment({
    // Some public endpoints reject batches with more than a few eth_call requests outright.
    rpc: rpcReader(rpcUrl, process.env.VERIFY_RPC_INTERVAL_MS ? Number(process.env.VERIFY_RPC_INTERVAL_MS) : undefined,
      process.env.VERIFY_RPC_BATCH_SIZE ? Number(process.env.VERIFY_RPC_BATCH_SIZE) : undefined),
    config,
    legacy,
    addresses,
    policy,
    deployer: values.deployer,
    startNonce: values['start-nonce'],
    txHashes: values['tx-hashes'],
    endBlock: values.block,
    mode: values.mode,
    artifactsDir: values.artifacts,
    requireFinalized: !values['allow-unfinalized'],
    proxyBindingsPath: values['proxy-bindings'],
  });
  console.log(JSON.stringify(report, null, 2));
}
