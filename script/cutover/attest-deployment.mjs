import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';

const URL = 'https://gnosis-rpc.publicnode.com';
const ZERO = '0x' + '0'.repeat(40);
const HEX = /^0x(?:[0-9a-f]{2})*$/i;
const ADDRESS = /^0x[0-9a-f]{40}$/i;
const IMPLEMENTATION_SLOT = '0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc';
const keys = [
  'agreementAdapter', 'approveAndCallAdapter', 'contentManager', 'core', 'coreImplementation', 'delegationRegistry',
  'disputeKit', 'disputeKitImplementation', 'eligibility', 'executor', 'identityRegistry', 'optimisticAdapter',
  'optimisticIdentityRegistry', 'ratesConverter', 'readinessGuard', 'sortition', 'sortitionImplementation',
  'stakeRegistry', 'weighting',
];
const ownedKeys = ['core', 'sortition', 'disputeKit', 'ratesConverter', 'stakeRegistry', 'executor', 'optimisticAdapter', 'contentManager'];
const cast = (...args) => execFileSync('cast', args, { encoding: 'utf8' }).trim().toLowerCase();
const eventTopics = new Map();
const topic = (signature) => {
  if (!eventTopics.has(signature)) eventTopics.set(signature, cast('keccak', signature));
  return eventTopics.get(signature);
};
const quantity = (value) => '0x' + BigInt(value).toString(16);
const lower = (value) => value?.toLowerCase();
const pad = (address) => '0x' + address.slice(2).padStart(64, '0');
const topicAddress = (word) => '0x' + word.slice(26);
const requireThat = (condition, reason) => { if (!condition) throw new Error(reason); };

export function contextHash(config, addresses, policy) {
  const fields = keys.map((key) => addresses[key]);
  const addressTypes = fields.map(() => 'address').join(',');
  return cast('keccak', cast('abi-encode', 'bind(uint256,address,address,address,address,address,(' + addressTypes + '),(address[],uint256,uint256))',
    String(config.chainId), config.deployer, config.dao, config.honey, config.rng, config.agreement.app,
    '(' + fields.join(',') + ')',
    '([' + policy.keepers.join(',') + '],' + policy.minimumKeepers + ',' + policy.minimumStake + ')'));
}

export function expectedCreations(enabled) {
  return [
    'coreImplementation', 'sortitionImplementation', 'disputeKitImplementation', 'ratesConverter',
    'sortition', 'disputeKit', 'core', 'stakeRegistry', 'optimisticAdapter',
    ...(enabled ? ['optimisticIdentityRegistry'] : []),
    'identityRegistry', 'delegationRegistry', 'eligibility', 'weighting', 'executor',
    'contentManager', 'approveAndCallAdapter', 'agreementAdapter', 'readinessGuard',
  ];
}

export function rederiveDeployment({url, configFile, config, preDeployBlock}) {
  mkdirSync('cache', {recursive: true});
  const output = mkdtempSync(resolve('cache/disputes-review.'));
  try {
    execFileSync('forge', [
      'script', 'script/DeployDisputes.s.sol:DeployDisputes', '--rpc-url', url,
      '--fork-block-number', String(preDeployBlock), '--sender', config.deployer, '--compute-units-per-second', '100',
      '--no-storage-caching',
    ], {encoding: 'utf8', env: {...process.env, DISPUTES_CONFIG: resolve(configFile), FOUNDRY_BROADCAST: output}, timeout: 240_000});
    return JSON.parse(readFileSync(resolve(output, 'DeployDisputes.s.sol', String(config.chainId), 'dry-run/run-latest.json'), 'utf8'));
  } finally {
    rmSync(output, {recursive: true, force: true});
  }
}

function planEntries(manifest) {
  return [...manifest.transactions].sort((a, b) => Number(BigInt(a.transaction.nonce) - BigInt(b.transaction.nonce)));
}

function transactionFields(transaction) {
  return [
    lower(transaction.from), String(BigInt(transaction.nonce)), lower(transaction.to) ?? null,
    lower(transaction.input ?? transaction.data), String(BigInt(transaction.value ?? 0)),
  ];
}

function verifyPlan(expected, rederived, deployer, count, optimistic) {
  const reviewed = planEntries(expected);
  const simulated = planEntries(rederived);
  requireThat(reviewed.length === count && simulated.length === count, 'Incorrect deployment transaction count');
  const creationKeys = expectedCreations(optimistic);
  for (const [i, entry] of simulated.entries()) {
    const transaction = transactionFields(entry.transaction);
    const reference = reviewed[i];
    requireThat(transaction[0] === deployer && transaction[1] === String(i)
      && HEX.test(transaction[3]) && JSON.stringify(transaction) === JSON.stringify(transactionFields(reference.transaction)),
    'Review manifest differs from the simulated deployment at nonce ' + i);
    if (transaction[2] === null) {
      const derived = cast('compute-address', deployer, '--nonce', String(i)).split(' ').at(-1);
      requireThat(creationKeys.shift() && derived === lower(entry.contractAddress) && derived === lower(reference.contractAddress),
        'Review manifest has a different CREATE address at nonce ' + i);
    }
  }
  requireThat(creationKeys.length === 0, 'Missing reviewed CREATE transactions');
  return simulated;
}

export async function attest({rpc, config, addresses, policy, expected, rederived, preDeployBlock, broadcast, throughBlock}) {
  const through = BigInt(throughBlock);
  const [chainId, finalized] = await rpc([
    ['eth_chainId', []], ['eth_getBlockByNumber', ['finalized', false]],
  ]);
  requireThat(finalized && through <= BigInt(finalized.number), 'Choose a pinned finalized block');
  const [anchor, nonce, deployerCode] = await rpc([
    ['eth_getBlockByNumber', [quantity(through), false]],
    ['eth_getTransactionCount', [config.deployer, quantity(through)]],
    ['eth_getCode', [config.deployer, quantity(through)]],
  ]);
  const deployer = lower(config.deployer);
  const dao = lower(config.dao);
  const optimistic = config.identity.useOptimisticIdentityRegistry;
  const keepers = policy.keepers.map(lower);
  requireThat((typeof policy.minimumStake === 'string' && /^\d+$/.test(policy.minimumStake)
    || Number.isSafeInteger(policy.minimumStake)) && BigInt(policy.minimumStake) > 0n
    && Number.isSafeInteger(policy.minimumKeepers) && policy.minimumKeepers > 0
    && policy.minimumKeepers <= keepers.length, 'Invalid readiness thresholds');
  const supplied = Object.fromEntries(keys.map((key) => [key, lower(addresses[key])]));
  requireThat(anchor?.hash && BigInt(anchor.number) === through && BigInt(chainId) === BigInt(config.chainId), 'Wrong chain or attestation block');
  requireThat(deployerCode === '0x' && BigInt(nonce) === BigInt(optimistic ? 45 : 40), 'Unexpected deployer code or nonce');
  requireThat(keepers.every((address) => ADDRESS.test(address) && address !== ZERO) && new Set(keepers).size === keepers.length, 'Invalid Keeper list');
  requireThat(Object.values(supplied).every((address) => ADDRESS.test(address)), 'Invalid stack addresses');

  const expectedTxs = verifyPlan(expected, rederived, deployer, Number(BigInt(nonce)), optimistic);
  const broadcastTxs = broadcast.transactions;
  requireThat(expectedTxs.length === Number(BigInt(nonce)) && broadcastTxs.length === expectedTxs.length, 'Incorrect deployment transaction count');
  const hashes = broadcastTxs.map((entry) => lower(entry.hash));
  requireThat(hashes.every((hash) => hash && HEX.test(hash) && hash.length === 66) && new Set(hashes).size === hashes.length, 'Invalid deployment transaction hashes');
  const envelopes = await rpc(hashes.flatMap((hash) => [
    ['eth_getTransactionByHash', [hash]], ['eth_getTransactionReceipt', [hash]],
  ]));
  // Foundry may list broadcast results in completion order. Pair each receipt with
  // its queried hash, then reconcile the chain's sender nonces with the reviewed plan.
  const byNonce = new Map();
  for (const [i, hash] of hashes.entries()) {
    const actual = envelopes[2 * i];
    const receipt = envelopes[2 * i + 1];
    requireThat(actual && receipt && lower(actual.hash) === hash && lower(receipt.transactionHash) === hash,
      'Missing deployment transaction or receipt for ' + hash);
    const nonce = BigInt(actual.nonce);
    requireThat(!byNonce.has(nonce), 'Repeated deployment transaction nonce');
    byNonce.set(nonce, {actual, receipt, hash});
  }
  const creationKeys = expectedCreations(optimistic);
  const deploymentByHash = new Map();
  let start;
  let priorBlock;
  for (const [i, expectedEntry] of expectedTxs.entries()) {
    const plan = expectedEntry.transaction;
    const deployment = byNonce.get(BigInt(i));
    requireThat(deployment, 'Missing deployment transaction at nonce ' + i);
    const {actual, receipt, hash} = deployment;
    const differences = [
      ['sender', lower(actual.from) === deployer && lower(receipt.from) === deployer && lower(plan.from) === deployer],
      ['nonce', BigInt(actual.nonce) === BigInt(i) && BigInt(plan.nonce) === BigInt(i)],
      ['target', lower(actual.to) === lower(plan.to)],
      ['input', lower(actual.input) === lower(plan.input ?? plan.data)],
      ['value', BigInt(actual.value ?? 0) === BigInt(plan.value ?? 0)],
      ['receipt status', BigInt(receipt.status) === 1n],
    ].filter(([, matches]) => !matches).map(([field]) => field);
    requireThat(differences.length === 0,
      'Transaction does not match the independently simulated deploy at nonce ' + i + ': ' + differences.join(', '));
    const height = BigInt(receipt.blockNumber);
    requireThat(height <= through && BigInt(actual.blockNumber) === height
      && (priorBlock === undefined || height >= priorBlock) && lower(receipt.blockHash) === lower(actual.blockHash),
      'Invalid deployment receipt location');
    start ??= height;
    priorBlock = height;
    let creation;
    if (!actual.to) {
      const key = creationKeys.shift();
      creation = lower(receipt.contractAddress);
      requireThat(key && creation && creation === supplied[key] && creation === lower(expectedEntry.contractAddress),
        'Deployment address differs from its verified CREATE receipt: ' + key);
    } else {
      requireThat(!receipt.contractAddress, 'Unexpected CREATE');
    }
    deploymentByHash.set(hash, {creation, receipt});
  }
  requireThat(BigInt(preDeployBlock) < start, 'Review simulation must precede deployment');
  requireThat(creationKeys.length === 0 && (optimistic || supplied.optimisticIdentityRegistry === ZERO), 'Stack has a missing or unexpected creation');

  const stack = Object.values(supplied).filter((address) => address !== ZERO);
  requireThat(new Set(stack).size === stack.length, 'Duplicate stack addresses');
  const codes = await rpc(stack.map((address) => ['eth_getCode', [address, quantity(through)]]));
  requireThat(codes.every((code) => typeof code === 'string' && code !== '0x'), 'Stack code missing');
  const receiptBlocks = new Map();
  for (const {receipt} of deploymentByHash.values()) {
    const prior = receiptBlocks.get(receipt.blockNumber);
    const hash = lower(receipt.blockHash);
    requireThat(!prior || prior === hash, 'Conflicting deployment receipt blocks');
    receiptBlocks.set(receipt.blockNumber, hash);
  }
  const blocks = [...receiptBlocks];
  const canonical = await rpc(blocks.map(([number]) => ['eth_getBlockByNumber', [number, false]]));
  for (const [i, block] of canonical.entries()) {
    requireThat(block && lower(block.hash) === blocks[i][1], 'Deployment receipt block is not canonical');
  }

  const approval = topic('Approval(address,address,uint256)');
  const transfer = topic('Transfer(address,address,uint256)');
  const staked = topic('StakeSet(address,uint256,uint256,uint256)');
  const deposit = topic('Deposited(address,uint256)');
  const withdrawal = topic('Withdrawn(address,uint256)');
  const honeyIntent = topic('HoneyIntentExecuted(address,uint8,uint256,bytes)');
  const events = (signatures) => new Set(signatures.map(topic));
  const memberEvents = new Map([
    [supplied.contentManager, events([
      'ContentChallengeOpened(uint256,bytes32,bytes32,address,address,uint256,uint64,string)',
      'RestoreFunded(uint256,address,uint256,uint256,string)', 'ContentChallengeDisputed(uint256,uint256,uint256,string)',
      'ContentChallengeDefaulted(uint256)', 'ContentChallengeSettled(uint256,uint256)',
    ])],
    [supplied.stakeRegistry, events(['Allocated(address,bytes32,bytes32,uint256)', 'Released(address,bytes32,bytes32,uint256)',
      'ManagerApproved(address,bytes32,address,uint256)'])],
    [supplied.optimisticIdentityRegistry, events([
      'ApplicationSubmitted(uint256,address,address,bytes32,uint64)', 'ApplicationChallenged(uint256,address,bytes32)',
      'ApplicationDisputeOpened(uint256,uint256)', 'ApplicationNoDecision(uint256,address)',
      'ApplicationDefended(uint256,address,bytes32)', 'ApplicationFinalized(uint256,address)',
      'ApplicationRejected(uint256,address)', 'MemberChallengeSubmitted(uint256,address,address,bytes32)',
      'MemberChallengeDefended(uint256,address,uint256,bytes32)', 'MemberChallengeResolved(uint256,address,uint256)',
      'ExitRequested(address,uint64)', 'ExitFinalized(address)',
    ])],
    [supplied.optimisticAdapter, events([
      'KlerosDisputeCreated(uint256,uint256,address,bytes)', 'KlerosRulingReceived(uint256,uint256,uint256,bool)',
      'EvidenceSubmitted(uint256,address,bytes)',
    ])],
    [supplied.core, events([
      'DisputeCreation(uint256,address)', 'NewPeriod(uint256,uint8)', 'AppealPossible(uint256,address)',
      'Draw(address,uint256,uint256,uint256)', 'CourtJump(uint256,uint256,uint96,uint96)',
      'DisputeKitJump(uint256,uint256,uint256,uint256)', 'Ruling(address,uint256,uint256)',
      'RulingExecuted(address,uint256,uint256)',
    ])],
    [supplied.sortition, events([
      'NewPhase(uint8)', 'StakeLocked(address,uint256,bool)', 'LeftoverPNK(address,uint256)',
      'StakeDelayedExecutionFailed(address,uint96,uint256)',
    ])],
    [supplied.disputeKit, events([
      'DisputeCreation(uint256,uint256,bytes)', 'CommitCast(uint256,address,uint256[],bytes32)',
      'VoteCast(uint256,address,uint256[],uint256,string)', 'Contribution(uint256,uint256,uint256,address,uint256)',
      'ChoiceFunded(uint256,uint256,uint256)',
    ])],
  ]);
  const schedule = topic('ActionScheduled(uint256,uint256,address,bytes32,string)');
  const challenge = topic('ActionChallenged(uint256,uint256,address,uint256,string)');
  const actionDisputed = topic('ActionDisputed(uint256,uint256,uint256,string)');
  const settlement = topic('SettlementAccepted(uint256,uint256,uint256)');
  const defaultClaimed = topic('DefaultClaimed(uint256,uint256)');
  const rejected = topic('ActionRejected(uint256,uint256)');
  const allowed = topic('ActionAllowed(uint256,uint256)');
  const cancelled = topic('ActionCancelled(uint256)');
  const executed = topic('ActionExecuted(uint256)');
  const actionEvents = new Set([schedule, challenge, actionDisputed, settlement, defaultClaimed, rejected, allowed, cancelled, executed]);
  const ledgerPayments = events(['Slashed(address,bytes32,bytes32,address,uint256)', 'Spent(address,bytes32,bytes32,address,uint256)']);
  const contributionPaid = topic('ContributionClaimed(uint256,uint8,address,uint256,uint256)');
  const arbitrationPaid = topic('ArbitrationFeePaid(uint256,address,address,uint256)');
  const delayedStake = topic('StakeDelayed(address,uint96,uint256)');
  const leftoverStake = topic('LeftoverPNKWithdrawn(address,uint256)');
  const rewards = topic('JurorRewardPenalty(address,uint256,uint256,uint256,uint256,int256,int256,address)');
  const leftoverReward = topic('LeftoverRewardSent(uint256,uint256,uint256,uint256,address)');
  const appeal = topic('AppealDecision(uint256,address)');
  const kitWithdrawal = topic('Withdrawal(uint256,uint256,address,uint256)');
  const nominations = new Set(['OwnershipTransferStarted(address,address)'].map(topic));
  const ownership = new Set(['OwnershipTransferred(address,address)', 'OwnerChanged(address,address)'].map(topic));
  const upgrades = topic('Upgraded(address)');
  const unpaused = topic('Unpaused()');
  const linked = topic('AccountLinked(address,address)');
  const verified = topic('IdentityVerified(address)');
  const owners = new Set(ownedKeys.map((key) => supplied[key]));
  const implementations = new Map([
    [supplied.core, supplied.coreImplementation], [supplied.disputeKit, supplied.disputeKitImplementation],
    [supplied.sortition, supplied.sortitionImplementation],
  ]);
  const implementationWords = await rpc([...implementations.keys()].map((proxy) =>
    ['eth_getStorageAt', [proxy, IMPLEMENTATION_SLOT, quantity(through)]]));
  requireThat([...implementations.values()].every((implementation, i) =>
    implementation === topicAddress(lower(implementationWords[i]))), 'Unexpected proxy implementation slot');
  const protectedAddresses = stack.map(pad);
  const honey = lower(config.honey);
  const logRows = [];
  const groups = [
    {address: stack},
    {address: honey, topics: [approval, protectedAddresses]},
    {address: honey, topics: [transfer, protectedAddresses]},
    {address: honey, topics: [transfer, null, protectedAddresses]},
  ];
  // Small historical windows keep each log query bounded. The transport also paces batches.
  for (let begin = start; begin <= through; begin += 2000n) {
    const end = begin + 1999n < through ? begin + 1999n : through;
    const rows = await rpc(groups.map((group) => ['eth_getLogs', [{
      ...group, fromBlock: quantity(begin), toBlock: quantity(end),
    }]]));
    for (const group of rows) logRows.push(...group);
  }
  const unique = new Map(logRows.map((log) => [log.blockHash + ':' + log.logIndex, log]));
  const logs = [...unique.values()].sort((a, b) => Number(BigInt(a.blockNumber) - BigInt(b.blockNumber) || BigInt(a.logIndex) - BigInt(b.logIndex)));
  const nominated = new Set();
  const accepted = new Set();
  let handoverTx;
  const enrolled = new Map();
  const actions = new Map();
  const stakeAdjustments = new Map();
  const appealApprovals = new Map();
  const submitterBond = BigInt(config.executor.submitterBond);
  const challengerBond = BigInt(config.executor.challengerBond);
  let enabled = false;
  const movements = new Map();
  const allowances = new Map();
  const deposits = new Map();
  const balances = new Map();
  const keyFor = (hash, from, to, amount) => [hash, from, to, amount].join(':');
  const increment = (map, key) => map.set(key, (map.get(key) ?? 0) + 1);
  const consume = (map, key) => {
    const count = map.get(key);
    if (!count) return false;
    if (count === 1) map.delete(key);
    else map.set(key, count - 1);
    return true;
  };
  const word = (log, index) => '0x' + log.data.slice(2 + index * 64, 66 + index * 64);
  const seenLogs = new Set();
  for (const log of logs) {
    requireThat(!log.removed, 'Reorged deployment log');
    const address = lower(log.address);
    const hash = lower(log.transactionHash);
    const event = lower(log.topics[0]);
    const deployment = deploymentByHash.get(hash);
    const first = log.topics[1] && topicAddress(lower(log.topics[1]));
    const second = log.topics[2] && topicAddress(lower(log.topics[2]));
    const reject = (reason) => { throw new Error(reason + ' at ' + address + ' in ' + hash); };
    const pay = (from, to, amount) => {
      if (amount !== 0n && !consume(movements, keyFor(hash, from, to, amount))) {
        reject('Payment does not match a Honey transfer');
      }
    };
    const spendApproval = (from, to, amount) => {
      if (!consume(allowances, keyFor(hash, from, to, amount))) reject('Payment does not match its Honey allowance');
      pay(from, to, amount);
    };
    seenLogs.add(hash + ':' + log.logIndex);
    if (address === honey) {
      const key = keyFor(hash, first, second, BigInt(log.data));
      if (event === transfer) {
        if (BigInt(log.data) !== 0n) increment(movements, key);
      }
      else if (event === approval && first === supplied.approveAndCallAdapter && second === supplied.stakeRegistry) {
        increment(allowances, key);
      } else if ((first === supplied.optimisticAdapter && second === supplied.core)
        || (first === supplied.contentManager && second === supplied.optimisticAdapter)
        || (first === supplied.disputeKit && second === supplied.core)) {
        increment(allowances, key);
        if (first === supplied.disputeKit) {
          const amounts = appealApprovals.get(hash) ?? [];
          amounts.push(BigInt(log.data));
          appealApprovals.set(hash, amounts);
        }
      } else {
        reject('Honey allowance from a stack address');
      }
      continue;
    }

    if (nominations.has(event)) {
      if (!deployment || !owners.has(address) || nominated.has(address) || first !== deployer || second !== dao) {
        reject('Unexpected ownership nomination');
      }
      nominated.add(address);
    } else if (ownership.has(event)) {
      if (first === ZERO && deployment?.creation === address
        && second === (address === supplied.identityRegistry ? dao : deployer)) continue;
      if (deployment || !nominated.has(address) || accepted.has(address) || first !== deployer || second !== dao
        || (handoverTx && handoverTx !== hash)) {
        reject('Unexpected ownership acceptance');
      }
      handoverTx ??= hash;
      accepted.add(address);
    } else if (event === upgrades) {
      // The vendored proxy constructors initialize the ERC-1967 slot without emitting Upgraded.
      reject('Unexpected proxy implementation change');
    } else if (event === verified || event === linked) {
      if (optimistic || deployment || address !== supplied.identityRegistry
        || accepted.size !== owners.size || handoverTx !== hash || !keepers.includes(first)) {
        reject('Unexpected identity enrollment');
      }
      if (event === verified && !enrolled.has(first)) enrolled.set(first, hash);
      else if (event === linked && first === second && enrolled.get(first) === hash) enrolled.set(first, 'complete');
      else reject('Unexpected identity enrollment sequence');
    } else if (address === supplied.executor && actionEvents.has(event)) {
      const id = log.topics[1];
      const action = actions.get(id);
      if (event === schedule) {
        actions.set(id, {submitter: topicAddress(log.topics[3])});
      } else {
        requireThat(action, 'Executor action is missing its schedule');
        if (event === challenge) action.challenger = topicAddress(log.topics[3]);
        else if (event === settlement) {
          const offer = BigInt(log.data);
          pay(address, action.challenger, offer);
          pay(address, action.submitter, submitterBond - offer);
          pay(address, action.challenger, challengerBond);
        } else if (event === defaultClaimed || event === rejected) {
          pay(address, action.challenger, submitterBond);
          pay(address, action.challenger, challengerBond);
        } else if (event === allowed) {
          pay(address, action.submitter, challengerBond);
          delete action.challenger;
        } else if (event === cancelled || event === executed) {
          pay(address, action.submitter, submitterBond);
          if (action.challenger) pay(address, action.challenger, challengerBond);
        }
      }
    } else if (address === supplied.contentManager && event === contributionPaid) {
      pay(address, topicAddress(log.topics[3]), BigInt(word(log, 0)) + BigInt(word(log, 1)));
    } else if (address === supplied.stakeRegistry && ledgerPayments.has(event)) {
      pay(address, topicAddress(word(log, 0)), BigInt(word(log, 1)));
    } else if (address === supplied.optimisticAdapter && event === arbitrationPaid && topicAddress(log.topics[3]) === honey) {
      const amount = BigInt(log.data);
      spendApproval(address, supplied.core, amount);
      if (second === supplied.contentManager) spendApproval(second, address, amount);
    } else if (address === supplied.core && event === appeal) {
      for (const amount of appealApprovals.get(hash) ?? []) spendApproval(supplied.disputeKit, address, amount);
      appealApprovals.delete(hash);
    } else if (address === supplied.core && event === rewards) {
      const stake = BigInt.asIntN(256, BigInt(word(log, 2)));
      const fee = BigInt.asIntN(256, BigInt(word(log, 3)));
      if (fee > 0n && topicAddress(word(log, 4)) === honey) pay(address, first, fee);
      if (stake !== 0n && !consume(stakeAdjustments, keyFor(hash, address, first, stake))) {
        if (stake < 0n) reject('Stake penalty does not match a balance change');
        pay(address, first, stake);
      }
    } else if (address === supplied.core && event === leftoverReward) {
      pay(address, dao, BigInt(word(log, 0)));
      if (topicAddress(word(log, 2)) === honey) pay(address, dao, BigInt(word(log, 1)));
    } else if (address === supplied.disputeKit && event === kitWithdrawal) {
      // Native fees produce no Honey transfer. If a Honey transfer is present, account for it.
      consume(movements, keyFor(hash, address, second, BigInt(word(log, 1))));
    } else if (address === supplied.sortition && event === leftoverStake) {
      pay(supplied.core, first, BigInt(log.data));
      balances.set(first, 0n);
    } else if (address === supplied.sortition && event === delayedStake) {
      if (!enabled || deployment) reject('Stake movement before staking was enabled');
    } else if (event === unpaused && address === supplied.core) {
      if (deployment || enabled || accepted.size !== owners.size || hash === handoverTx
        || (!optimistic && enrolled.size !== keepers.length)) reject('Unexpected staking activation');
      enabled = true;
    } else if (address === supplied.sortition && event === staked) {
      if (!enabled || deployment) reject('Stake movement before staking was enabled');
      const balance = BigInt('0x' + log.data.slice(-64));
      const delta = balance - (balances.get(first) ?? 0n);
      balances.set(first, balance);
      if (delta !== 0n) {
        const [from, to] = delta > 0n ? [first, supplied.core] : [supplied.core, first];
        if (!consume(movements, keyFor(hash, from, to, delta > 0n ? delta : -delta))) {
          // Core penalties and restaked rewards change balances without a token transfer.
          increment(stakeAdjustments, keyFor(hash, supplied.core, first, delta));
        }
      }
    } else if (address === supplied.stakeRegistry && event === deposit) {
      // The deposit event identifies its beneficiary. The payer may be the callback adapter.
      const amount = BigInt(log.data);
      if (!consume(movements, keyFor(hash, first, address, amount))) {
        const approvalKey = keyFor(hash, supplied.approveAndCallAdapter, address, amount);
        if (!consume(movements, approvalKey) || !consume(allowances, approvalKey)
          || !consume(movements, keyFor(hash, first, supplied.approveAndCallAdapter, amount))) {
          reject('Deposit does not match its Honey transfers and allowance');
        }
        increment(deposits, keyFor(hash, first, supplied.approveAndCallAdapter, amount));
      }
    } else if (address === supplied.approveAndCallAdapter && event === honeyIntent) {
      const amount = BigInt('0x' + log.data.slice(2, 66));
      if (!consume(deposits, keyFor(hash, first, address, amount))) reject('Honey intent does not match its deposit');
    } else if (address === supplied.stakeRegistry && event === withdrawal) {
      if (!consume(movements, keyFor(hash, address, first, BigInt(log.data)))) {
        reject('Withdrawal does not match a Honey transfer');
      }
    } else if (!deployment && address !== supplied.delegationRegistry
      && !memberEvents.get(address)?.has(event)) {
      reject('Event outside the permitted deployment and cutover sequence');
    }
  }
  requireThat(allowances.size === 0 && deposits.size === 0, 'Honey allowance outside a completed deposit or dispute');
  requireThat(stakeAdjustments.size === 0, 'Stake event does not match a Honey transfer or reward adjustment');
  for (const key of movements.keys()) {
    const [hash, from] = key.split(':');
    // The receiving contract cannot prevent an unrelated wallet from sending it Honey.
    requireThat(!stack.includes(from), 'Unexpected Honey movement for ' + from + ' in ' + hash);
  }
  for (const [hash, {receipt}] of deploymentByHash) {
    for (const log of receipt.logs) {
      if (stack.includes(lower(log.address))) requireThat(seenLogs.has(hash + ':' + log.logIndex), 'Receipt log missing from range scan');
    }
  }
  requireThat(nominated.size === owners.size
    && (accepted.size === 0 || (accepted.size === owners.size && (optimistic || enrolled.size === keepers.length)))
    && [...enrolled.values()].every((state) => state === 'complete'), 'Incomplete deployment, handover or enrollment events');
  const [finalAnchor] = await rpc([['eth_getBlockByNumber', [quantity(through), false]]]);
  requireThat(lower(finalAnchor?.hash) === lower(anchor.hash), 'Attested block changed during the scan');
  const blockHash = lower(anchor.hash);
  const context = contextHash(config, supplied, policy);
  const outputHash = cast('keccak', cast('abi-encode', 'record(bytes32,uint256,bytes32,bool)', blockHash, String(through), context, 'true'));
  return { blockHash, blockNumber: Number(through), context, outputHash, passed: true };
}

export function rpcReader(url = URL, interval = 650) {
  let id = 0;
  let sent = false;
  return async (requests) => {
    const result = [];
    for (let i = 0; i < requests.length; i += 12) {
      const calls = requests.slice(i, i + 12).map(([method, params]) => ({ id: ++id, method, params, jsonrpc: '2.0' }));
      if (sent) await sleep(interval);
      sent = true;
      for (let retry = 0; ; ++retry) {
        const response = await fetch(url, {
          method: 'POST', headers: {'content-type': 'application/json'}, body: JSON.stringify(calls),
          signal: AbortSignal.timeout(45_000),
        });
        const rows = response.ok ? await response.json() : [];
        const rateLimited = response.status === 429 || (Array.isArray(rows) && rows.some((row) => /rate limit|too many requests/i.test(row.error?.message ?? '')));
        if (rateLimited && retry < 4) {
          const seconds = Math.max(10 * (retry + 1), Number(response.headers.get('retry-after')) || 0);
          console.error('RPC rate limited the read batch. Waiting ' + seconds + ' seconds.');
          await sleep(seconds * 1000);
          continue;
        }
        requireThat(response.ok && Array.isArray(rows), 'RPC rejected a historical read batch: ' + response.status);
        const byId = new Map(rows.map((row) => [row.id, row]));
        for (const call of calls) {
          const reply = byId.get(call.id);
          requireThat(reply && !reply.error, 'RPC ' + call.method + ' failed: ' + (reply?.error?.message ?? 'missing response'));
          result.push(reply.result);
        }
        break;
      }
    }
    return result;
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [configFile, addresses, policy, expected, broadcast, preDeployBlock, throughBlock] = process.argv.slice(2);
  if (process.argv.length !== 9 || !/^\d+$/.test(preDeployBlock) || !/^\d+$/.test(throughBlock)
    || BigInt(preDeployBlock) >= BigInt(throughBlock)) {
    throw new Error('Usage: node script/cutover/attest-deployment.mjs <deploy-config> <addresses> <readiness-policy> <reviewer-dry-run> <broadcast> <pre-deploy-block> <through-block>');
  }
  const read = (path) => JSON.parse(readFileSync(path, 'utf8'));
  const config = JSON.parse(readFileSync(configFile, 'utf8'), (_, value, {source} = {}) =>
    typeof value === 'number' && !Number.isSafeInteger(value) && /^\d+$/.test(source) ? BigInt(source) : value);
  const url = process.env.DISPUTES_ATTEST_RPC ?? URL;
  const rederived = rederiveDeployment({url, configFile, config, preDeployBlock});
  const result = await attest({
    rpc: rpcReader(url), config, addresses: read(addresses), policy: read(policy),
    expected: read(expected), rederived, preDeployBlock, broadcast: read(broadcast), throughBlock,
  });
  console.log(JSON.stringify(result, null, 2));
}
