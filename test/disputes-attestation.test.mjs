import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import test from 'node:test';
import { attest, contextHash } from '../script/cutover/attest-deployment.mjs';

const word = (value, length = 64) => '0x' + Number(value).toString(16).padStart(length, '0');
const address = (value) => word(value, 40);
const signature = (name) => execFileSync('cast', ['keccak', name], { encoding: 'utf8' }).trim();
const nomination = signature('OwnershipTransferStarted(address,address)');
const acceptance = signature('OwnershipTransferred(address,address)');
const upgrade = signature('Upgraded(address)');

function fixture(optimistic = false) {
  const config = {
    chainId: 100, deployer: address(101), dao: address(102), honey: address(103), rng: address(104),
    agreement: { app: address(105) }, identity: { useOptimisticIdentityRegistry: optimistic },
  };
  const names = [
    'coreImplementation', 'sortitionImplementation', 'disputeKitImplementation', 'ratesConverter',
    'sortition', 'disputeKit', 'core', 'stakeRegistry', 'optimisticAdapter', 'identityRegistry',
    'delegationRegistry', 'eligibility', 'weighting', 'executor', 'contentManager',
    'approveAndCallAdapter', 'agreementAdapter', 'readinessGuard',
  ];
  if (optimistic) names.splice(9, 0, 'optimisticIdentityRegistry');
  const addresses = Object.fromEntries(names.map((name, i) => [name, address(i + 1)]));
  if (!optimistic) addresses.optimisticIdentityRegistry = address(0);
  const owned = ['core', 'sortition', 'disputeKit', 'ratesConverter', 'stakeRegistry', 'executor', 'optimisticAdapter', 'contentManager'];
  const policy = { keepers: [address(106)], minimumKeepers: 1, minimumStake: '1000000000000000000' };
  const transactionHashes = Array.from({ length: optimistic ? 45 : 40 }, (_, i) => word(1000 + i));
  const txs = transactionHashes.map((hash, i) => ({
    from: config.deployer, to: i < names.length ? null : addresses.core, nonce: word(i),
    input: '0xabcd', value: '0x0', hash, blockHash: word(100), blockNumber: word(100),
  }));
  const receipts = txs.map((tx, i) => ({
    contractAddress: tx.to ? null : addresses[names[i]], transactionHash: tx.hash, from: tx.from,
    status: '0x1', blockNumber: '0x64', blockHash: tx.blockHash, logs: [],
  }));
  const expected = { transactions: receipts.map((receipt, i) => ({
    contractAddress: receipt.contractAddress, transaction: { ...txs[i] },
  })) };
  const broadcast = { transactions: transactionHashes.map((hash) => ({ hash })) };
  const logs = [];
  function emit(emitter, topic, accounts, block, txIndex) {
    const receipt = receipts[txIndex];
    const log = {
      address: emitter, topics: [topic, ...accounts.map((entry) => '0x' + entry.slice(2).padStart(64, '0'))],
      blockHash: word(block), blockNumber: word(block), logIndex: word(logs.length),
      transactionHash: receipt?.transactionHash ?? word(2000 + block),
    };
    logs.push(log);
    receipt?.logs.push(log);
  }

  for (const name of ['core', 'sortition', 'disputeKit']) {
    emit(addresses[name], upgrade, [addresses[name + 'Implementation']], 100, names.indexOf(name));
  }
  for (const [i, name] of owned.entries()) {
    emit(addresses[name], nomination, [config.deployer, config.dao], 100, 25 + i);
  }

  const rpc = async (calls) => calls.map(([method, params]) => {
    switch (method) {
      case 'eth_chainId': return '0x64';
      case 'eth_getBlockByNumber': return { hash: word(BigInt(params[0])), number: params[0] };
      case 'eth_getTransactionCount': return word(txs.length);
      case 'eth_getCode': return params[0] === config.deployer ? '0x' : '0xabcd';
      case 'eth_getTransactionByHash': return txs[transactionHashes.indexOf(params[0])];
      case 'eth_getTransactionReceipt': return receipts[transactionHashes.indexOf(params[0])];
      case 'eth_getLogs': {
        const [query] = params;
        return logs.filter((log) => BigInt(log.blockNumber) >= BigInt(query.fromBlock)
          && BigInt(log.blockNumber) <= BigInt(query.toBlock) && [query.address].flat().includes(log.address)
          && (query.topics ?? []).every((topic, index) => topic === null || [topic].flat().includes(log.topics[index])));
      }
      default: throw new Error('Unexpected read method ' + method);
    }
  });

  function acceptAndEnable() {
    for (const name of owned) emit(addresses[name], acceptance, [config.deployer, config.dao], 101);
    if (!optimistic) {
      emit(addresses.identityRegistry, signature('IdentityVerified(address)'), policy.keepers, 101);
      emit(addresses.identityRegistry, signature('AccountLinked(address,address)'), [...policy.keepers, ...policy.keepers], 101);
    }
    emit(addresses.core, signature('Unpaused()'), [], 101);
  }

  return { input: { config, addresses, policy, expected, broadcast, rpc, throughBlock: 102 }, emit, acceptAndEnable, receipts, txs };
}

test('attests a staged deployment and binds the Keeper policy', async () => {
  const { input } = fixture();
  const result = await attest(input);
  assert.deepEqual(result, {
    passed: true, blockNumber: 102, blockHash: word(102),
    context: contextHash(input.config, input.addresses, input.policy),
  });
  assert.notEqual(result.context, contextHash(input.config, input.addresses, { ...input.policy, minimumStake: '900' }));
});

test('attests the approved enrollment, activation and subsequent stake', async () => {
  const { input, acceptAndEnable, emit } = fixture();
  const { addresses, config, policy } = input;
  acceptAndEnable();
  emit(config.honey, signature('Transfer(address,address,uint256)'), [policy.keepers[0], addresses.core], 102);
  emit(addresses.sortition, signature('StakeSet(address,uint256,uint256,uint256)'), policy.keepers, 102);
  assert.equal((await attest(input)).passed, true);
});

test('requires deployment call data and CREATE receipts to match the approved build', async () => {
  const changedCall = fixture();
  changedCall.txs[22].input = '0xbcde';
  await assert.rejects(attest(changedCall.input), /does not match.*nonce 22/);
  const changedOrigin = fixture();
  changedOrigin.receipts[0].contractAddress = address(201);
  await assert.rejects(attest(changedOrigin.input), /differs from its verified CREATE receipt/);
});

test('rejects ownership, upgrade, allowance and stake events outside the staged sequence', async () => {
  for (const [label, topic, parties, reason] of [
    ['core', nomination, [address(101), address(200)], /Unexpected ownership nomination/],
    ['core', upgrade, [address(201)], /Unexpected proxy implementation change/],
    ['honey', signature('Approval(address,address,uint256)'), [address(7), address(200)], /Honey allowance/],
    ['stakeRegistry', signature('Deposited(address,uint256)'), [address(106)], /before staking was enabled/],
    ['identityRegistry', signature('IdentityVerified(address)'), [address(200)], /Unexpected identity enrollment/],
  ]) {
    const { input, emit } = fixture();
    emit(input.addresses[label] ?? input.config[label], topic, parties, 102);
    await assert.rejects(attest(input), reason);
  }
});

test('allows an approved Keeper to complete optimistic enrollment after activation', async () => {
  const { input, emit, acceptAndEnable } = fixture(true);
  const { addresses, policy } = input;
  const [keeper] = policy.keepers;
  const identityBond = signature('honey-v2.stake-context.identity-bond');
  acceptAndEnable();
  emit(addresses.stakeRegistry, signature('ManagerApproved(address,bytes32,address,uint256)'),
    [keeper, identityBond, addresses.optimisticIdentityRegistry], 102);
  emit(addresses.stakeRegistry, signature('Allocated(address,bytes32,bytes32,uint256)'),
    [keeper, identityBond, word(500)], 102);
  emit(addresses.optimisticIdentityRegistry, signature('ApplicationSubmitted(uint256,address,address,bytes32,uint64)'),
    [word(1), keeper, keeper], 102);
  emit(addresses.optimisticIdentityRegistry, signature('ApplicationFinalized(uint256,address)'), [word(1), keeper], 103);
  assert.equal((await attest({ ...input, throughBlock: 103 })).passed, true);
});
