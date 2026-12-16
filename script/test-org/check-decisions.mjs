// Checks a deployed test org against the documented Honey decisions (D1-D9 in README.md).
// Usage: node script/test-org/check-decisions.mjs --run-dir DIR --rpc-url URL --operator ADDR --voter ADDR
//   [--stage configured|final]
// "final" (default) also requires the operator's temporary roles to be gone. Exits 1 on any failure.
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { parseArgs } from 'node:util';

const { values: o } = parseArgs({ options: {
  'run-dir': { type: 'string' }, 'rpc-url': { type: 'string' }, operator: { type: 'string' },
  voter: { type: 'string' }, stage: { type: 'string', default: 'final' }, block: { type: 'string', default: 'latest' },
} });
if (!o['run-dir'] || !o['rpc-url'] || !o.operator || !o.voter || !['configured', 'final'].includes(o.stage)) {
  console.error('Usage: node script/test-org/check-decisions.mjs --run-dir DIR --rpc-url URL --operator ADDR --voter ADDR [--stage configured|final]');
  process.exit(2);
}
const json = (name) => JSON.parse(readFileSync(resolve(o['run-dir'], name), 'utf8'));
const org = json('org.json');
const d = json('addresses.json');
const config = json('config.json');
const orgConfig = JSON.parse(readFileSync('script/config/test-org.gnosis.json', 'utf8'));
const lower = (a) => String(a).toLowerCase();
const ANY = '0x' + 'f'.repeat(40);
const STRANGER = '0x000000000000000000000000000000000000dead';

const cast = (...args) => execFileSync('cast', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const call = (to, sig, ...args) => cast('call', '--rpc-url', o['rpc-url'], '--block', o.block, to, sig, ...args.map(String))
  .split('\n')[0].replace(/\s*\[.*\]$/, '');
const role = (name) => cast('keccak', name);
const has = (who, where, name) => call(org.kernel, 'hasPermission(address,address,bytes32,bytes)(bool)', who, where, role(name), '0x') === 'true';
const manager = (where, name) => lower(call(org.acl, 'getPermissionManager(address,bytes32)(address)', where, role(name)));

const rows = [];
function check(decision, title, what, test) {
  let ok = false;
  let note = '';
  try { ok = test(); } catch (error) { note = ' (' + String(error.stderr || error.message).split('\n')[0] + ')'; }
  rows.push({ decision, title, what, ok, note });
}

// D1: test HNY is a MiniMe clone of HNY at the snapshot block, controlled by the Token Manager.
check('D1', 'Test HNY is an HNY snapshot clone', 'TESTHNY parent is HNY', () => lower(call(org.token, 'parentToken()(address)')) === lower(orgConfig.honey));
check('D1', 'Test HNY is an HNY snapshot clone', 'clone snapshot block = ' + orgConfig.snapshotBlock,
  () => BigInt(call(org.token, 'parentSnapShotBlock()(uint256)')) === BigInt(orgConfig.snapshotBlock));
check('D1', 'Test HNY is an HNY snapshot clone', 'Token Manager controls TESTHNY', () => lower(call(org.token, 'controller()(address)')) === lower(org.tokenManager));
check('D1', 'Test HNY is an HNY snapshot clone', 'holder balances carried over (supply ≥ HNY supply at snapshot)', () =>
  BigInt(call(org.token, 'totalSupply()(uint256)')) >= BigInt(call(orgConfig.honey, 'totalSupplyAt(uint256)(uint256)', orgConfig.snapshotBlock)));

// D2: self-serve Keeper identity. Only Keeper staking needs a verified identity.
check('D2', 'Self-serve Keeper identity', 'config uses the self-serve identity registry', () => config.identity.useOptimisticIdentityRegistry === true);
check('D2', 'Self-serve Keeper identity', 'Keeper eligibility reads the self-serve registry', () =>
  lower(call(d.eligibility, 'identityRegistry()(address)')) === lower(d.optimisticIdentityRegistry));
check('D2', 'Self-serve Keeper identity', 'registry can hold application bonds', () =>
  lower(call(d.stakeRegistry, 'contextManager(bytes32)(address)', role('honey-v2.stake-context.identity-bond'))) === lower(d.optimisticIdentityRegistry));
check('D2', 'Self-serve Keeper identity', 'identity challenges can open Disputes', () =>
  call(d.optimisticAdapter, 'disputeRequesters(address)(bool)', d.optimisticIdentityRegistry) === 'true');

// D3, D4, D5: who may propose, challenge and open Decisions.
check('D3', 'Open proposals', 'anyone can create Conviction proposals', () => has(STRANGER, org.convictionVoting, 'CREATE_PROPOSALS_ROLE'));
check('D4', 'Open challenges', 'anyone can challenge proposals', () => has(STRANGER, org.convictionVoting, 'CHALLENGE_ROLE'));
check('D4', 'Open challenges', 'anyone can challenge Decisions', () => has(STRANGER, org.decisionVoting, 'CHALLENGE_ROLE'));
check('D5', 'Admin opens Decisions', 'only the admin opens Decisions', () =>
  has(o.voter, org.decisionVoting, 'CREATE_VOTES_ROLE') && !has(STRANGER, org.decisionVoting, 'CREATE_VOTES_ROLE'));

// D6: the common pool is funded.
check('D6', 'Funded common pool', 'common pool holds ≥ 10,000 TESTHNY', () =>
  BigInt(call(org.token, 'balanceOf(address)(uint256)', org.vault)) >= 10_000n * 10n ** 18n);

// D7: hidden votes off for both Dispute policies.
for (const [court, name] of [[1, 'Human'], [2, 'Automation']]) {
  check('D7', 'Public Dispute votes', name + ' Disputes votes are public', () => {
    let last;
    for (let i = 0; i < 8; ++i) {
      try { last = call(d.core, 'getAdditionalCourtParams(uint96,uint256)((bool,uint256,uint256[4]))', court, i); } catch { break; }
    }
    return last !== undefined && last.startsWith('(false,');
  });
}

// D8: the DAO owns everything; admin rights pass to the DAO.
const owned = ['core', 'sortition', 'disputeKit', 'ratesConverter', 'stakeRegistry', 'identityRegistry', 'executor', 'optimisticAdapter', 'contentManager'];
check('D8', 'The DAO owns everything', 'the DAO Agent owns every Disputes contract', () => owned.every((key) =>
  lower(call(d[key], 'owner()(address)')) === lower(org.vault) && BigInt(call(d[key], 'pendingOwner()(address)')) === 0n));
check('D8', 'The DAO owns everything', 'the DAO Agent guards Disputes and owns randomness', () =>
  lower(call(d.core, 'guardian()(address)')) === lower(org.vault) && lower(call(config.rng, 'owner()(address)')) === lower(org.vault));
check('D8', 'The DAO owns everything', 'Decision Voting can direct the Agent', () =>
  has(org.decisionVoting, org.vault, 'RUN_SCRIPT_ROLE') && has(org.decisionVoting, org.vault, 'EXECUTE_ROLE'));
if (o.stage === 'final') {
  check('D8', 'The DAO owns everything', 'operator holds no Agent script right', () => !has(o.operator, org.vault, 'RUN_SCRIPT_ROLE'));
  check('D8', 'The DAO owns everything', 'Agent holds no Agreement switch right', () => !has(org.vault, org.agreement, 'CHANGE_AGREEMENT_ROLE'));
  const managed = [[org.vault, 'RUN_SCRIPT_ROLE'], [org.vault, 'EXECUTE_ROLE'], [org.agreement, 'CHANGE_AGREEMENT_ROLE'],
    [org.kernel, 'APP_MANAGER_ROLE'], [org.acl, 'CREATE_PERMISSIONS_ROLE'], [org.tokenManager, 'MINT_ROLE'],
    [org.convictionVoting, 'CREATE_PROPOSALS_ROLE'], [org.decisionVoting, 'CREATE_VOTES_ROLE']];
  check('D8', 'The DAO owns everything', 'Decision Voting manages every admin role', () =>
    managed.every(([where, name]) => manager(where, name) === lower(org.decisionVoting)));
  // Roles anyone holds (D3) are not admin rights; the admin keeps CREATE_VOTES when it is also the operator (D5).
  let held = [];
  try { held = managed.filter(([where, name]) => has(o.operator, where, name) && !has(STRANGER, where, name)
    && !(name === 'CREATE_VOTES_ROLE' && lower(o.operator) === lower(o.voter))).map(([, name]) => name); } catch (error) { held = ['unknown: ' + String(error.message).split('\n')[0]]; }
  check('D8', 'The DAO owns everything', 'operator holds no admin role' + (held.length ? ' (holds ' + held.join(', ') + ')' : ''),
    () => held.length === 0);
}

// D9: no setup votes.
check('D9', 'No setup votes', 'no Decision votes were used for setup', () => BigInt(call(org.decisionVoting, 'votesLength()(uint256)')) === 0n);
check('D9', 'No setup votes', 'Disputes Agreement switched without a vote', () =>
  o.stage === 'configured' || BigInt(call(org.agreement, 'getCurrentSettingId()(uint256)')) === 2n);

console.log('| | Decision | Check | Result |');
console.log('| --- | --- | --- | --- |');
for (const r of rows) console.log(`| ${r.decision} | ${r.title} | ${r.what} | ${r.ok ? 'PASS' : 'FAIL' + r.note} |`);
const failed = rows.filter((r) => !r.ok);
if (failed.length) {
  console.error(failed.length + ' documented decision check(s) failed: ' + [...new Set(failed.map((r) => r.decision + ' (' + r.title + ')'))].join(', '));
  process.exit(1);
}
console.log('All ' + rows.length + ' documented decision checks passed.');
