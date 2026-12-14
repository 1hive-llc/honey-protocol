import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { setTimeout as pause } from 'node:timers/promises';

const rpc = 'https://gnosis-rpc.publicnode.com';
const tokenList = 'https://raw.githubusercontent.com/1Hive/default-token-list/105a6a0c0c0c5c891c1938fe9c51b6d7f8e06f1b/src/tokens/gnosis.json';
const delay = Number(process.env.GNOSIS_READ_PAUSE_MS ?? 600);
const batchSize = 16;
const blockInput = process.argv[2];
if (process.argv.length > 3 || (blockInput && !/^\d+$/.test(blockInput)) || !Number.isSafeInteger(delay) || delay < 600) {
  throw new Error('Usage: node script/cutover/legacy-holdings.mjs [decimal block]. GNOSIS_READ_PAUSE_MS must be at least 600.');
}

const addressPattern = /^0x[0-9a-f]{40}$/i;
const zero = '0x' + '0'.repeat(40);
const docs = ['gnosis-honey-v1.md', 'gnosis-honey-v1-background.md'].map(
  name => readFileSync(new URL('../../docs/' + name, import.meta.url), 'utf8'),
).join('\n');
const documented = new Map([...docs.matchAll(/^\| ([^|]+) \| `(0x[0-9a-fA-F]{40})` \|/gm)]
  .map(([, label, address]) => [label, address.toLowerCase()]));
function address(label) {
  const value = documented.get(label);
  if (!value) throw new Error('Missing documented address: ' + label);
  return value;
}

const honey = address('Honey token (HNY)');
const agreement = address('Agreement');
const celeste = address('Celeste court');
const commonPool = address('Common Pool (Aragon Agent/Vault)');
const cv = address('Conviction Voting');
const voting = address('Decision Voting (Disputable Voting)');
const registry = address('Celeste Registry module');
const disputes = address('Celeste Dispute module');
const treasury = address('Celeste Treasury module');
const staking = address('Honey Staking');

let id = 0;
let sent = false;
async function request(methods) {
  const replies = [];
  for (let i = 0; i < methods.length; i += batchSize) {
    const calls = methods.slice(i, i + batchSize).map(([method, params]) => ({
      jsonrpc: '2.0', method, params, id: ++id,
    }));
    if (sent) await pause(delay);
    sent = true;
    for (let retry = 0; ; retry++) {
      const response = await fetch(rpc, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(calls),
        signal: AbortSignal.timeout(45_000),
      });
      if (response.status === 429) {
        if (retry === 4) throw new Error('Public RPC still rate-limited after four backoffs');
        const header = response.headers.get('retry-after');
        const wait = Math.max(10 * (retry + 1), Number(header) || 0, (Date.parse(header) - Date.now()) / 1000 || 0);
        console.error('Public RPC rate limit. Waiting ' + wait + 's.');
        await pause(wait * 1000);
        continue;
      }
      if (!response.ok) throw new Error('Public RPC HTTP ' + response.status);
      const results = await response.json();
      if (!Array.isArray(results)) throw new Error('Public RPC returned an invalid batch');
      const byId = new Map(results.map(reply => [reply.id, reply]));
      if (results.some(reply => /rate limit|too many requests/i.test(reply.error?.message ?? ''))) {
        if (retry === 4) throw new Error('Public RPC still rate-limited after four backoffs');
        console.error('Public RPC rate limit. Waiting before retry.');
        await pause(10_000 * (retry + 1));
        continue;
      }
      for (const call of calls) {
        if (!byId.has(call.id)) throw new Error('Public RPC omitted batch ID ' + call.id);
        replies.push(byId.get(call.id));
      }
      break;
    }
  }
  return replies;
}

function result(row) {
  if (row.error || row.result === undefined) throw new Error('RPC failed: ' + JSON.stringify(row.error));
  return row.result;
}

const [chain, anchor] = await request([
  ['eth_chainId', []],
  ['eth_getBlockByNumber', [blockInput ? '0x' + BigInt(blockInput).toString(16) : 'finalized', false]],
]);
if (BigInt(result(chain)) !== 100n) throw new Error('Expected Gnosis');
const block = result(anchor);
if (!block?.hash || !block.number) throw new Error('Missing snapshot block');

const selectors = new Map();
function word(value) {
  const digits = addressPattern.test(String(value)) ? value.slice(2).toLowerCase() : BigInt(value).toString(16);
  if (!/^[0-9a-f]{1,64}$/.test(digits)) throw new Error('Invalid ABI input');
  return digits.padStart(64, '0');
}
function query(to, signature, ...args) {
  if (!selectors.has(signature)) {
    selectors.set(signature, execFileSync('cast', ['sig', signature], { encoding: 'utf8' }).trim());
  }
  return ['eth_call', [{ to, data: selectors.get(signature) + args.map(word).join('') }, block.number]];
}
function words(row) {
  const hex = result(row).slice(2);
  if (!hex.length || hex.length % 64 !== 0) throw new Error('Missing or invalid ABI response');
  return hex.match(/.{64}/g);
}
const uint = field => BigInt('0x' + field);
const addr = field => '0x' + field.slice(24).toLowerCase();

async function count(contract, signature, first, expectedRevert) {
  async function exists(index) {
    const [reply] = await request([query(contract, signature, index)]);
    if (!reply.error) {
      words(reply);
      return true;
    }
    if (reply.error.message.includes(expectedRevert)) return false;
    throw new Error('Unexpected ' + signature + ' failure: ' + reply.error.message);
  }
  if (!await exists(first)) return 0;
  let low = first;
  let high = first + 1;
  while (await exists(high)) {
    low = high;
    high = first + (high - first) * 2;
    if (high > 50_000) throw new Error('Refusing an unexpected contract-wide scan');
  }
  while (low + 1 < high) {
    const mid = Math.floor((low + high) / 2);
    if (await exists(mid)) low = mid;
    else high = mid;
  }
  return high - first;
}

const summary = (await request([
  query(celeste, 'getJurorsRegistry()'), query(celeste, 'getDisputeManager()'), query(celeste, 'getTreasury()'),
  query(registry, 'token()'), query(registry, 'totalStaked()'), query(registry, 'totalActiveBalance()'),
  query(celeste, 'getDisputeFees()'), query(agreement, 'getCurrentSettingId()'),
  query(cv, 'totalStaked()'), query(cv, 'stakeToken()'),
  query(agreement, 'getDisputableInfo(address)', cv), query(agreement, 'getDisputableInfo(address)', voting),
])).map(words);
if (addr(summary[0][0]) !== registry || addr(summary[1][0]) !== disputes || addr(summary[2][0]) !== treasury) {
  throw new Error('Celeste module addresses changed since the documented inventory');
}
const settingId = uint(summary[7][0]);
const [currentSetting] = await request([query(agreement, 'getSetting(uint256)', settingId)]);
const [arbitrator, cashier] = words(currentSetting).map(addr);

const actionCount = await count(agreement, 'getAction(uint256)', 1, 'AGR_ACTION_DOES_NOT_EXIST');
const disputeCount = await count(disputes, 'getDispute(uint256)', 0, 'DM_DISPUTE_DOES_NOT_EXIST');
const sequence = (length, first) => Array.from({ length }, (_, i) => first + i);
const actions = (await request(sequence(actionCount, 1).map(i => query(agreement, 'getAction(uint256)', i))))
  .map((reply, i) => {
    const fields = words(reply);
    return { id: i + 1, app: addr(fields[0]), appId: uint(fields[1]), requirement: uint(fields[2]),
      setting: uint(fields[3]), submitter: addr(fields[4]), closed: uint(fields[5]) !== 0n, challenge: uint(fields[7]),
      active: uint(fields[8]) !== 0n };
  });
const cases = (await request(sequence(disputeCount, 0).map(i => query(disputes, 'getDispute(uint256)', i))))
  .map((reply, id) => {
    const fields = words(reply);
    return { id, subject: addr(fields[0]), state: Number(uint(fields[2])), ruling: uint(fields[3]),
      round: uint(fields[4]) };
  });
// The published DisputeManager constructor can reserve IDs without creating a subject or round.
const createdCases = cases.filter(entry => entry.subject !== zero);
const openCases = createdCases.filter(entry => entry.state !== 2);
const openActions = actions.filter(action => !action.closed);
const activeChallenges = openActions.filter(action => action.active);
const requirements = new Map();
const entries = [[cv, uint(summary[10][1])], [voting, uint(summary[11][1])],
  ...openActions.map(action => [action.app, action.requirement])];
for (const [app, id] of entries) if (id) requirements.set(app + ':' + id, [app, id]);
const collateral = new Map();
const requirementData = await request([...requirements.values()].map(([app, id]) =>
  query(agreement, 'getCollateralRequirement(address,uint256)', app, id)));
for (const [i, key] of [...requirements.keys()].entries()) {
  const fields = words(requirementData[i]);
  collateral.set(key, { token: addr(fields[0]), duration: uint(fields[1]), action: uint(fields[2]), challenge: uint(fields[3]) });
}

const stakingToken = addr(words((await request([query(staking, 'token()')]))[0])[0]);
const stakingSubmitters = [...new Set(openActions
  .filter(action => collateral.get(action.app + ':' + action.requirement)?.token === stakingToken)
  .map(action => action.submitter))];
const ledger = (await request([
  query(staking, 'totalStaked()'),
  ...stakingSubmitters.map(account => query(staking, 'getLock(address,address)', account, agreement)),
])).map(words);
const agreementLocks = ledger.slice(1).reduce((sum, entry) => sum + uint(entry[0]), 0n);

const challengeRows = (await request(activeChallenges.map(action => query(agreement, 'getChallenge(uint256)', action.challenge))))
  .map(words);
const feeRows = (await request(activeChallenges.map(action => query(agreement, 'getChallengeArbitratorFees(uint256)', action.challenge))))
  .map(words);
const tokenEntries = JSON.parse(execFileSync('curl', ['-fsS', '--max-time', '25', tokenList], { encoding: 'utf8' }));
const catalog = new Map(tokenEntries.filter(token => token.chainId === 100 && addressPattern.test(token.address))
  .map(token => [token.address.toLowerCase(), token]));
const protocolTokens = new Set([honey, stakingToken, addr(summary[3][0]), addr(summary[6][1]), addr(summary[9][0]),
  ...[...collateral.values()].map(entry => entry.token), ...feeRows.flatMap(row => [addr(row[0]), addr(row[2])])]);
protocolTokens.delete(zero);
const targets = [
  ['Common Pool', commonPool], ['Celeste Treasury', treasury],
  ['Celeste', celeste], ['Celeste Disputes', disputes], ['Celeste Registry', registry],
  ['Celeste Voting', address('Celeste Voting module (deployment output and pinned court read)')],
  ['Celeste Subscriptions', address('Celeste Subscriptions module (developer inventory and pinned court read)')],
  ['Agreement', agreement], ['Honey Staking', staking], ['Conviction Voting', cv], ['Decision Voting', voting],
  ['Honey Staking Factory', address('Staking Factory')],
  ['Hooked Token Manager', address('Hooked Token Manager')],
  ['Celeste Fees Updater', address('Celeste Fees Updater')], ['Collateral Requirement Updater', address('Collateral Requirement Updater')],
];
const balanceChecks = targets.flatMap(([name, account], i) => ([
  { name, token: zero, call: ['eth_getBalance', [account, block.number]] },
  ...[...new Set([...protocolTokens, ...(i < 2 ? catalog.keys() : [])])].map(token =>
    ({ name, token, call: query(token, 'balanceOf(address)', account) })),
]));
const balances = await request(balanceChecks.map(check => check.call));
const verified = balances.map((reply, i) => ({
  ...balanceChecks[i],
  balance: reply.error || !/^0x[0-9a-f]{64}$/i.test(reply.result) && balanceChecks[i].token !== zero
    ? null : BigInt(result(reply)),
}));
const failed = verified.filter(row => row.balance === null);

function format(amount, token) {
  const decimals = token === zero || token === honey ? 18 : catalog.get(token)?.decimals;
  if (!Number.isInteger(decimals)) return amount + ' base units';
  const digits = amount.toString().padStart(decimals + 1, '0');
  if (!decimals) return digits;
  return (digits.slice(0, -decimals) + '.' + digits.slice(-decimals)).replace(/\.?0+$/, '');
}
const symbol = token => token === zero ? 'xDAI' : token === honey ? 'HNY' : catalog.get(token)?.symbol ?? 'ERC20';
const lines = [
  '# Legacy holdings on Gnosis', '',
  `Snapshot block **${BigInt(block.number)}** (${block.hash}), ${new Date(Number(BigInt(block.timestamp)) * 1000).toISOString()}.`,
  '', `Source: read-only calls to [PublicNode](${rpc}). Contract provenance is the repository's public Gnosis manifest and background.`,
  '', '## Custody by token', '',
  `Common Pool and Celeste Treasury cover ${catalog.size} tokens from the [pinned 1Hive token list](${tokenList}) plus observed protocol tokens. Related contracts cover observed protocol tokens. All rows also include native xDAI. Other unlisted tokens, LP positions and NFTs fall outside this inventory.`,
  '', '| Contract | Token | Address | Balance |', '| --- | --- | --- | ---: |',
];
for (const row of verified) {
  if (row.balance !== null && (row.balance > 0n || row.token === honey || row.token === zero)) {
    lines.push(`| ${row.name} | ${symbol(row.token)} | ${row.token === zero ? 'Native' : row.token} | ${format(row.balance, row.token)} |`);
  }
}
lines.push('', `**Coverage:** ${verified.length} balance reads, ${failed.length} unavailable or non-ERC20 responses.`);
for (const row of failed) lines.push(`- ${row.name} · ${symbol(row.token)} · ${row.token}`);
lines.push('', '## Legacy staking and fees', '',
  `- Celeste registry stake: ${format(uint(summary[4][0]), addr(summary[3][0]))} ${symbol(addr(summary[3][0]))} total; ${format(uint(summary[5][0]), addr(summary[3][0]))} active.`,
  `- Honey Staking recorded stake: ${format(uint(ledger[0][0]), stakingToken)} ${symbol(stakingToken)}.`,
  `- Conviction Voting recorded support stake: ${format(uint(summary[8][0]), addr(summary[9][0]))} ${symbol(addr(summary[9][0]))}.`,
  `- Celeste's current fee quote: ${format(uint(summary[6][2]), addr(summary[6][1]))} ${symbol(addr(summary[6][1]))}, recipient ${addr(summary[6][0])}.`,
  `- Agreement current setting ${settingId}: arbitrator ${arbitrator}, cashier ${cashier}.`,
  '- Token custody includes outstanding liabilities. Historical fee or reward allocations may already have been claimed; a wallet balance is not a withdrawal entitlement.',
  '', '## Outstanding cases and action collateral', '',
  `Agreement has ${openActions.length} open actions of ${actionCount}, including ${activeChallenges.length} active challenges. Celeste has ${openCases.length} open disputes of ${createdCases.length}. Reserved Celeste ID slots: ${disputeCount - createdCases.length}.`,
  '', '| Open Celeste dispute | Subject | Stage | Last round |', '| ---: | --- | --- | ---: |');
for (const c of openCases) lines.push(`| ${c.id} | ${c.subject} | ${['Waiting for draw','Adjudicating'][c.state] ?? 'Unknown'} | ${c.round} |`);

const sums = new Map();
for (const action of openActions) {
  const req = collateral.get(action.app + ':' + action.requirement);
  sums.set(req.token, (sums.get(req.token) ?? 0n) + req.action);
}
lines.push('', '| Open Agreement action | App | App action | Setting | Challenge |', '| ---: | --- | ---: | ---: | ---: |');
for (const action of openActions) {
  lines.push(`| ${action.id} | ${action.app} | ${action.appId} | ${action.setting} | ${action.active ? action.challenge : '—'} |`);
}
lines.push('', '| Active Agreement challenge | State | Celeste dispute ID when disputed | Challenge collateral | Challenger fee record |',
  '| ---: | --- | ---: | ---: | ---: |');
for (const [i, action] of activeChallenges.entries()) {
  const c = challengeRows[i];
  const f = feeRows[i];
  const state = Number(uint(c[5]));
  const req = collateral.get(action.app + ':' + action.requirement);
  lines.push(`| ${action.challenge} | ${['Waiting','Settled','Disputed','Rejected','Accepted','Voided'][state]} | ${state === 2 ? uint(c[8]) : '—'} | ${format(req.challenge, req.token)} ${symbol(req.token)} | ${format(uint(f[3]), addr(f[2]))} ${symbol(addr(f[2]))} |`);
}
lines.push('', 'Action collateral requirements for open actions, denominated by token and held through the legacy staking system:');
for (const [token, amount] of sums) lines.push(`- ${format(amount, token)} ${symbol(token)} (${token})`);
lines.push('', `Honey Staking reports ${format(agreementLocks, stakingToken)} ${symbol(stakingToken)} actually locked by Agreement across the ${stakingSubmitters.length} distinct submitters of these open actions.`,
  '', 'Action requirements and actual ledger locks are separate views of liabilities already included in ERC20 custody.', '');
console.log(lines.join('\n'));
