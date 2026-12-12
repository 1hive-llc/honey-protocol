import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';

const URL = 'https://gnosis-rpc.publicnode.com';
const ZERO = '0x' + '0'.repeat(40);
const HEX = /^0x(?:[0-9a-f]{2})*$/i;
const ADDRESS = /^0x[0-9a-f]{40}$/i;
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

function expectedCreations(enabled) {
  return [
    'coreImplementation', 'sortitionImplementation', 'disputeKitImplementation', 'ratesConverter',
    'sortition', 'disputeKit', 'core', 'stakeRegistry', 'optimisticAdapter',
    ...(enabled ? ['optimisticIdentityRegistry'] : []),
    'identityRegistry', 'delegationRegistry', 'eligibility', 'weighting', 'executor',
    'contentManager', 'approveAndCallAdapter', 'agreementAdapter', 'readinessGuard',
  ];
}

export async function attest({rpc, config, addresses, policy, expected, broadcast, throughBlock}) {
  const through = BigInt(throughBlock);
  const [chainId, anchor, nonce, deployerCode] = await rpc([
    ['eth_chainId', []], ['eth_getBlockByNumber', [quantity(through), false]],
    ['eth_getTransactionCount', [config.deployer, quantity(through)]], ['eth_getCode', [config.deployer, quantity(through)]],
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

  const expectedTxs = expected.transactions;
  const broadcastTxs = broadcast.transactions;
  requireThat(expectedTxs.length === Number(BigInt(nonce)) && broadcastTxs.length === expectedTxs.length, 'Incorrect deployment transaction count');
  const hashes = broadcastTxs.map((entry) => lower(entry.hash));
  requireThat(hashes.every((hash) => hash && HEX.test(hash) && hash.length === 66) && new Set(hashes).size === hashes.length, 'Invalid deployment transaction hashes');
  const envelopes = await rpc(hashes.flatMap((hash) => [
    ['eth_getTransactionByHash', [hash]], ['eth_getTransactionReceipt', [hash]],
  ]));
  const creationKeys = expectedCreations(optimistic);
  const deploymentByHash = new Map();
  let start;
  let priorBlock;
  for (const [i, expectedEntry] of expectedTxs.entries()) {
    const plan = expectedEntry.transaction;
    const actual = envelopes[2 * i];
    const receipt = envelopes[2 * i + 1];
    const hash = hashes[i];
    requireThat(actual && receipt && lower(actual.hash) === hash && lower(receipt.transactionHash) === hash
      && lower(actual.from) === deployer && lower(receipt.from) === deployer && BigInt(actual.nonce) === BigInt(i)
      && BigInt(plan.nonce) === BigInt(i) && lower(plan.from) === deployer
      && lower(actual.to) === lower(plan.to) && lower(actual.input) === lower(plan.input ?? plan.data)
      && BigInt(actual.value ?? 0) === BigInt(plan.value ?? 0) && BigInt(receipt.status) === 1n,
    'Transaction does not match the independently simulated deploy at nonce ' + i);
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
  const identityBond = topic('honey-v2.stake-context.identity-bond');
  const managerApproved = topic('ManagerApproved(address,bytes32,address,uint256)');
  const allocated = topic('Allocated(address,bytes32,bytes32,uint256)');
  const applicationSubmitted = topic('ApplicationSubmitted(uint256,address,address,bytes32,uint64)');
  const applicationFinalized = topic('ApplicationFinalized(uint256,address)');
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
  const initializedProxies = new Set();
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
  const applications = new Map();
  const applicationLocks = new Set();
  let enabled = false;
  const permittedTransfers = new Set();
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
    seenLogs.add(hash + ':' + log.logIndex);
    if (address === honey) {
      if (event === approval) reject('Honey allowance from a stack address');
      if (event === transfer) {
        if (!enabled) reject('Honey moved into or out of the stack before staking was enabled');
        // Transfer logs precede StakeSet, Deposited or Withdrawn in regular calls.
        continue;
      }
      reject('Unexpected Honey event');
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
      if (!deployment || deployment.creation !== address || implementations.get(address) !== first
        || initializedProxies.has(address)) {
        reject('Unexpected proxy implementation change');
      }
      initializedProxies.add(address);
    } else if (event === verified || event === linked) {
      if (optimistic || deployment || address !== supplied.identityRegistry
        || accepted.size !== owners.size || !keepers.includes(first)) {
        reject('Unexpected identity enrollment');
      }
      if (event === verified && !enrolled.has(first)) enrolled.set(first, hash);
      else if (event === linked && first === second && enrolled.get(first) === hash) enrolled.set(first, 'complete');
      else reject('Unexpected identity enrollment sequence');
    } else if (!deployment && optimistic && address === supplied.stakeRegistry
      && [managerApproved, allocated].includes(event)) {
      if (!enabled || !keepers.includes(first) || lower(log.topics[2]) !== identityBond) {
        reject('Unexpected identity bond activity');
      }
      if (event === managerApproved) {
        if (topicAddress(lower(log.topics[3])) !== supplied.optimisticIdentityRegistry) reject('Unexpected identity bond manager');
      } else {
        applicationLocks.add(hash + ':' + first);
      }
    } else if (!deployment && optimistic && address === supplied.optimisticIdentityRegistry
      && [applicationSubmitted, applicationFinalized].includes(event)) {
      if (!enabled || !keepers.includes(second)) reject('Unexpected optimistic identity enrollment');
      const id = lower(log.topics[1]);
      if (event === applicationSubmitted) {
        if (applications.has(id) || topicAddress(lower(log.topics[3])) !== second
          || !applicationLocks.delete(hash + ':' + second)) reject('Unexpected optimistic identity application');
        applications.set(id, second);
      } else {
        if (applications.get(id) !== second) reject('Unexpected optimistic identity finalization');
        applications.delete(id);
      }
    } else if (event === unpaused && address === supplied.core) {
      if (deployment || enabled || accepted.size !== owners.size) reject('Unexpected staking activation');
      enabled = true;
    } else if ((address === supplied.sortition && event === staked)
      || (address === supplied.stakeRegistry && [deposit, withdrawal].includes(event))) {
      if (!enabled || deployment) reject('Stake movement before staking was enabled');
      permittedTransfers.add(hash + ':' + (address === supplied.sortition ? supplied.core : supplied.stakeRegistry));
    } else if (!deployment) {
      reject('Event outside the permitted deployment and cutover sequence');
    }
  }
  for (const log of logs) {
    if (lower(log.address) !== honey || lower(log.topics[0]) !== transfer) continue;
    for (const address of log.topics.slice(1, 3).map((word) => topicAddress(lower(word)))) {
      if (stack.includes(address) && !permittedTransfers.has(lower(log.transactionHash) + ':' + address)) {
        throw new Error('Unexpected Honey movement for ' + address + ' in ' + log.transactionHash);
      }
    }
  }
  for (const [hash, {receipt}] of deploymentByHash) {
    for (const log of receipt.logs) {
      if (stack.includes(lower(log.address))) requireThat(seenLogs.has(hash + ':' + log.logIndex), 'Receipt log missing from range scan');
    }
  }
  requireThat(nominated.size === owners.size && initializedProxies.size === implementations.size
    && (accepted.size === 0 || accepted.size === owners.size)
    && [...enrolled.values()].every((state) => state === 'complete')
    && applicationLocks.size === 0, 'Incomplete deployment, handover or enrollment events');
  const [finalAnchor] = await rpc([['eth_getBlockByNumber', [quantity(through), false]]]);
  requireThat(lower(finalAnchor?.hash) === lower(anchor.hash), 'Attested block changed during the scan');
  return { passed: true, blockNumber: Number(through), blockHash: lower(anchor.hash), context: contextHash(config, supplied, policy) };
}

function publicRpc() {
  let id = 0;
  let sent = false;
  return async (requests) => {
    const result = [];
    for (let i = 0; i < requests.length; i += 12) {
      const calls = requests.slice(i, i + 12).map(([method, params]) => ({ id: ++id, method, params, jsonrpc: '2.0' }));
      if (sent) await sleep(650);
      sent = true;
      for (let retry = 0; ; ++retry) {
        const response = await fetch(URL, {
          method: 'POST', headers: {'content-type': 'application/json'}, body: JSON.stringify(calls),
          signal: AbortSignal.timeout(45_000),
        });
        const rows = response.ok ? await response.json() : [];
        const rateLimited = response.status === 429 || (Array.isArray(rows) && rows.some((row) => /rate limit|too many requests/i.test(row.error?.message ?? '')));
        if (rateLimited && retry < 4) {
          const seconds = Math.max(10 * (retry + 1), Number(response.headers.get('retry-after')) || 0);
          console.error('PublicNode rate limited the read batch. Waiting ' + seconds + ' seconds.');
          await sleep(seconds * 1000);
          continue;
        }
        requireThat(response.ok && Array.isArray(rows), 'PublicNode rejected a historical read batch: ' + response.status);
        const byId = new Map(rows.map((row) => [row.id, row]));
        for (const call of calls) {
          const reply = byId.get(call.id);
          requireThat(reply && !reply.error, 'PublicNode ' + call.method + ' failed: ' + (reply?.error?.message ?? 'missing response'));
          result.push(reply.result);
        }
        break;
      }
    }
    return result;
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [config, addresses, policy, expected, broadcast, throughBlock] = process.argv.slice(2);
  if (process.argv.length !== 8 || !/^\d+$/.test(throughBlock)) {
    throw new Error('Usage: node script/cutover/attest-deployment.mjs <deploy-config> <addresses> <readiness-policy> <trusted-dry-run> <broadcast> <through-block>');
  }
  const read = (path) => JSON.parse(readFileSync(path, 'utf8'));
  const result = await attest({
    rpc: publicRpc(), config: read(config), addresses: read(addresses), policy: read(policy),
    expected: read(expected), broadcast: read(broadcast), throughBlock,
  });
  console.log(JSON.stringify(result, null, 2));
}
