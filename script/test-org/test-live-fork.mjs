import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createWriteStream, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { actor, anvil } from '../../test/helpers/disputes-anvil.mjs';

const [block, output] = process.argv.slice(2);
assert(/^\d+$/.test(block) && output, 'Usage: node script/test-org/test-live-fork.mjs <finalized-block> <log-directory>');
const upstream = process.env.TEST_ORG_FORK_RPC ?? 'https://rpc.gnosischain.com';
mkdirSync(output, { recursive: true });
mkdirSync('cache/disputes-local', { recursive: true });
const dir = mkdtempSync('cache/disputes-local/test-live-');
const anvilProc = spawn('anvil', ['--host', '127.0.0.1', '--port', '0', '--accounts', '0', '--chain-id', '100',
  '--slots-in-an-epoch', '1', '--fork-url', upstream, '--fork-block-number', block,
  '--compute-units-per-second', '60', '--fork-retry-backoff', '6500'], { stdio: ['ignore', 'pipe', 'inherit'] });
const anvilLog = createWriteStream(resolve(output, 'anvil.log'));
const log = createWriteStream(resolve(output, 'driver.log'));
const reviewerLog = createWriteStream(resolve(output, 'reviewer.log'));
const journalFile = resolve(dir, 'progress.json');
const signals = () => anvilProc.kill();
process.once('exit', signals);
const endpoint = await new Promise((accept, reject) => {
  anvilProc.once('error', reject);
  anvilProc.once('exit', (status) => reject(Error('Loopback Anvil exited before listening: ' + status)));
  createInterface({ input: anvilProc.stdout }).on('line', (line) => {
    if (!/Mnemonic:|Private Keys/.test(line)) anvilLog.write(line + '\n');
    const match = line.match(/^Listening on (127\.0\.0\.1:\d+)$/);
    if (match) accept('http://' + match[1]);
  });
});

const node = anvil(endpoint, dir);
const parties = ['operator and voter', 'second Keeper'].map((name) => actor('Live driver fork ' + name));
for (const who of parties) await node.unlock(who);
await node.call('anvil_setAutomine', false);
const args = ['script/test-org/live.sh', '--fork', '--rpc-url', endpoint, '--run-dir', dir,
  '--operator', parties[0], '--keeper', parties[1]];
const journal = () => JSON.parse(readFileSync(journalFile, 'utf8'));
let prompts = 0;
let reviews = 0;

async function drive(stopAt) {
  const child = spawn('bash', args, { stdio: ['pipe', 'pipe', 'inherit'] });
  const status = once(child, 'close');
  let review;
  try {
    for await (const line of createInterface({ input: child.stdout })) {
      log.write(line + '\n');
      if (line === 'BEGIN REVIEW COMMANDS') review = [];
      else if (line === 'END REVIEW COMMANDS') {
        const reviewer = spawn('bash', { stdio: ['pipe', 'pipe', 'pipe'] });
        reviewer.stdout.pipe(reviewerLog, { end: false });
        reviewer.stderr.pipe(reviewerLog, { end: false });
        reviewer.stdin.end(review.join('\n') + '\n');
        const [status] = await once(reviewer, 'close');
        assert.equal(status, 0, 'Printed reviewer command failed. See reviewer.log');
        reviews++;
        review = undefined;
      } else if (review) review.push(line);
      else if (/^Reviewer finished .+ \[y\]$/.test(line)) child.stdin.write('y\n');
      else if (line === 'Broadcast this transaction? [y]') child.stdin.write(++prompts === stopAt ? 'n\n' : 'y\n');
      else if (line.startsWith('Waiting for ')) {
        if (line.includes('identity challenge window')) await node.call('evm_increaseTime', 301);
        else if (!line.includes('finality')) await node.call('evm_increaseTime', 125);
        await node.call('anvil_mine', '0x4');
      }
    }
    return (await status)[0];
  } finally {
    child.kill();
  }
}

try {
  assert.equal(await drive(8), 2, 'Declining must stop the driver');
  const partial = journal();
  assert.equal(Object.values(partial.transactions).filter((entry) => entry.receipt).length, 7);
  // Imitate interruption after the last send reached the chain and before its hash was saved.
  delete partial.transactions['stack-4'].hash;
  delete partial.transactions['stack-4'].receipt;
  writeFileSync(journalFile, JSON.stringify(partial, null, 2));
  assert.equal(await drive(), 0);
  const finished = journal();
  const txCount = Object.values(finished.transactions).filter((entry) => entry.receipt).length;
  assert.equal(txCount, 78);
  assert.equal(new Set(Object.values(finished.transactions).map((entry) => entry.hash)).size, 78);
  assert.equal(reviews, 1, 'Expected one reviewer pause for the pre-setup deployment check');
  assert.equal(prompts, 79, 'Each sent transaction and the declined attempt must have a prompt');
  const preview = JSON.parse(readFileSync(resolve(dir, 'preview.json'), 'utf8'));
  assert.equal(preview.agreementSetting, 2);
  assert.equal(String(preview.rehearsal.agreementRuling), '3');
  assert.equal(String(preview.automationRehearsal.ruling), '1');
  assert.equal(preview.forkOnly, true);
  assert.match(readFileSync(resolve(dir, 'decisions-check.md'), 'utf8'), /All 24 documented decision checks passed\./);
  const gasTotal = Object.values(finished.transactions).reduce((sum, entry) => sum + BigInt(entry.receipt.gasUsed), 0n);
  const counts = { prompts, reviews, transactions: txCount, gasTotal: String(gasTotal) };
  writeFileSync(resolve(output, 'result.json'), JSON.stringify({ dir, block, ...counts, preview }, null, 2) + '\n');
  console.log('PASS 78 loopback transactions, 79 confirmation prompts, 1 reviewer pause, 24 documented decision checks, Human + Automation rulings, resume and Preview handoff');
} finally {
  anvilProc.kill();
  log.end();
  reviewerLog.end();
  anvilLog.end();
}
