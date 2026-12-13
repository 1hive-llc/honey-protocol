import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';
import { setTimeout as sleep } from 'node:timers/promises';

const ZERO = '0x' + '0'.repeat(40);
const HEX = /^0x(?:[0-9a-f]{2})*$/i;
const HASH = /^0x[0-9a-f]{64}$/i;
const ADDRESS = /^0x[0-9a-f]{40}$/i;
const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const ADMIN_SLOT = '0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103';
const BEACON_SLOT = '0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50';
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
const requireThat = (condition, reason) => { if (!condition) throw new Error(reason); };

export function expectedCreations(useOptimisticIdentityRegistry) {
  return [
    'coreImplementation', 'sortitionImplementation', 'disputeKitImplementation', 'ratesConverter',
    'sortition', 'disputeKit', 'core', 'stakeRegistry', 'optimisticAdapter',
    ...(useOptimisticIdentityRegistry ? ['optimisticIdentityRegistry'] : []),
    'identityRegistry', 'delegationRegistry', 'eligibility', 'weighting', 'executor',
    'contentManager', 'approveAndCallAdapter', 'agreementAdapter', 'readinessGuard',
  ];
}

export function contextHash(config, addresses, policy, startNonce, mode) {
  const fields = ADDRESS_KEYS.map((key) => lower(addresses[key]));
  const addressTypes = fields.map(() => 'address').join(',');
  const modeHash = topic(mode);
  return cast(
    'keccak',
    cast(
      'abi-encode',
      `bind(uint256,address,uint256,address,address,address,address,(${addressTypes}),(address[],uint256,uint256),bytes32)`,
      String(config.chainId),
      lower(config.deployer),
      String(BigInt(startNonce)),
      lower(config.dao),
      lower(config.honey),
      lower(config.rng),
      lower(config.agreement.app),
      '(' + fields.join(',') + ')',
      '([' + policy.keepers.map(lower).join(',') + '],' + String(policy.minimumKeepers) + ',' + String(policy.minimumStake) + ')',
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
        .sort((a, b) => Number(BigInt(a.transaction.nonce) - BigInt(b.transaction.nonce)))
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
  return inputs;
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
  addresses,
  policy,
  deployer,
  startNonce,
  txHashes,
  endBlock,
  mode = 'pre-setup',
  artifactsDir = 'out',
  requireFinalized = true,
}) {
  requireThat(VALID_MODES.has(mode), 'Invalid verification mode: ' + mode);
  const through = BigInt(endBlock);
  const nonceStart = BigInt(startNonce);
  requireThat(nonceStart >= 0n, 'Invalid starting nonce');

  const expectedDeployer = lower(deployer);
  requireThat(ADDRESS.test(expectedDeployer) && expectedDeployer !== ZERO, 'Invalid deployer address');
  requireThat(expectedDeployer === lower(config.deployer), 'Deployer argument differs from config.deployer');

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

  const [chainId, latestBlock, finalizedBlock] = await rpc([
    ['eth_chainId', []],
    ['eth_getBlockByNumber', ['latest', false]],
    ['eth_getBlockByNumber', ['finalized', false]],
  ]);
  requireThat(BigInt(chainId) === BigInt(config.chainId), 'Chain ID mismatch');
  requireThat(latestBlock && through <= BigInt(latestBlock.number), 'End block exceeds latest chain height');
  if (requireFinalized && finalizedBlock) {
    requireThat(through <= BigInt(finalizedBlock.number), 'Choose a pinned finalized block');
  }
  const [anchor] = await rpc([['eth_getBlockByNumber', [quantity(through), false]]]);
  requireThat(anchor?.hash && BigInt(anchor.number) === through, 'Could not read pinned end block');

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
  const expectedInputs = buildExpectedCreationInputs(config, d, artifactsDir);
  const creationTxHashes = new Set();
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
  //    sortition phase and outstanding draws.
  const [
    rngCode, rngImplSlot, rngAdminSlot, rngBeaconSlot, rngLookaheadRaw, rngReqTsRaw,
    sortitionPhaseRaw, sortitionDrawsRaw, sortitionRandRaw,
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
  }

  // 5. Scan stack contract logs from creation block to endBlock for upgrade, ownership, role, identity and approval events.
  const UPGRADE_TOPICS = new Set([
    topic('Upgraded(address)'),
    topic('AdminChanged(address,address)'),
    topic('BeaconUpgraded(address)'),
    topic('Initialized(uint64)'),
  ]);
  const OWNERSHIP_STARTED_TOPIC = topic('OwnershipTransferStarted(address,address)');
  const OWNERSHIP_CHANGED_TOPICS = new Set([
    topic('OwnershipTransferred(address,address)'),
    topic('OwnerChanged(address,address)'),
  ]);
  const IDENTITY_VERIFIED_TOPIC = topic('IdentityVerified(address)');
  const ACCOUNT_LINKED_TOPIC = topic('AccountLinked(address,address)');
  const IDENTITY_REVOKED_TOPIC = topic('IdentityRevoked(address)');
  const ROLE_TOPICS = new Set([
    topic('CourtCreated(uint96,uint96,bool,uint256,uint256,uint256,uint256,uint256[4],uint256[])'),
    topic('CourtModified(uint96,bool,uint256,uint256,uint256,uint256,uint256[4])'),
    topic('DisputeKitCreated(uint256,address)'),
    topic('DisputeKitEnabled(uint96,uint256,bool)'),
    topic('Paused()'),
    topic('Unpaused()'),
    topic('ArbitrationPaused()'),
    topic('ArbitrationUnpaused(uint256)'),
    topic('ArbitrableWhitelistChanged(address,bool)'),
    topic('StakeWeightStrategyChanged(address)'),
    topic('NextRoundSettingsChanged(uint96,(bool,uint96,uint256,uint256,uint256))'),
    topic('NewCurrencyRate(address,uint64,uint8)'),
    topic('ManagerSet(bytes32,address)'),
    topic('ManagerChangeScheduled(bytes32,address,uint64)'),
    topic('DepositorSet(address,bool)'),
    topic('AgreementCreated(uint256,string)'),
    topic('AgreementUpdated(uint256,string,bool)'),
    topic('RequesterSet(address,bool)'),
    topic('ExtraDataChanged(bytes)'),
    topic('FeeTokenChanged(address)'),
    topic('FinalityDelayChanged(uint64)'),
    topic('ConfigChanged(address,address,uint256,uint64)'),
    topic('IntentExecutorSet(address,bool)'),
    IDENTITY_VERIFIED_TOPIC,
    ACCOUNT_LINKED_TOPIC,
    IDENTITY_REVOKED_TOPIC,
  ]);
  const EXECUTE_VOTE_TOPIC = topic('ExecuteVote(uint256)');
  const APPROVAL_TOPIC = topic('Approval(address,address,uint256)');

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
  stackLogs.sort((a, b) => Number(BigInt(a.blockNumber) - BigInt(b.blockNumber)) || Number(BigInt(a.logIndex) - BigInt(b.logIndex)));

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

  // Re-verify pinned block anchor has not changed.
  const [finalAnchor] = await rpc([['eth_getBlockByNumber', [quantity(through), false]]]);
  requireThat(lower(finalAnchor?.hash) === lower(anchor.hash), 'Pinned block changed during verification');

  const blockHash = lower(anchor.hash);
  const context = contextHash(config, d, policy, nonceStart, mode);
  const passed = true;
  const outputHash = cast(
    'keccak',
    cast(
      'abi-encode',
      'record(bytes32,uint256,bytes32,bool,bytes32,uint256)',
      blockHash,
      String(through),
      context,
      'true',
      rngRuntimeHash,
      String(nonceStart),
    ),
  );

  return {
    blockHash,
    blockNumber: Number(through),
    context,
    outputHash,
    passed,
    rngRuntimeHash,
    startNonce: Number(nonceStart),
  };
}

export function rpcReader(url, interval = 350) {
  let id = 0;
  let sent = false;
  const isLoopback = /^http:\/\/(?:127\.0\.0\.1|localhost):\d+/.test(url);
  return async (requests) => {
    const result = [];
    for (let i = 0; i < requests.length; i += 12) {
      const calls = requests.slice(i, i + 12).map(([method, params]) => ({ id: ++id, method, params, jsonrpc: '2.0' }));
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
        if (rateLimited && retry < 4) {
          const seconds = Math.max(5 * (retry + 1), Number(response.headers.get('retry-after')) || 0);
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
    },
  });
  const rpcUrl = values['rpc-url'] ?? process.env.DISPUTES_VERIFY_RPC ?? process.env.RPC_URL;
  if (!values.config || !values.addresses || !values.policy || !values.deployer
    || values['start-nonce'] === undefined || !values['tx-hashes'] || !values.block || !rpcUrl) {
    console.error(
      'Usage: node script/cutover/verify-deployment.mjs --config <file> --addresses <file> --policy <file> '
      + '--deployer <addr> --start-nonce <n> --tx-hashes <file-or-csv> --block <n> '
      + '[--mode pre-setup|pre-cutover|before-agreement-switch|post-cutover] [--rpc-url <url>] [--artifacts out]',
    );
    process.exit(2);
  }
  const config = readJsonWithBigInts(values.config);
  const addresses = JSON.parse(readFileSync(values.addresses, 'utf8'));
  const policy = readJsonWithBigInts(values.policy);
  const report = await verifyDeployment({
    rpc: rpcReader(rpcUrl),
    config,
    addresses,
    policy,
    deployer: values.deployer,
    startNonce: values['start-nonce'],
    txHashes: values['tx-hashes'],
    endBlock: values.block,
    mode: values.mode,
    artifactsDir: values.artifacts,
    requireFinalized: !values['allow-unfinalized'],
  });
  console.log(JSON.stringify(report, null, 2));
}
