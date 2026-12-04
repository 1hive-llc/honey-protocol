import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

// Generic rules live here. Organisation-specific names and hosts are not
// committed: CI passes them as newline-separated regular expressions in the
// LEAK_DENYLIST secret, and maintainers can set the same variable locally.
const rules = [
  ['tracker ID', /\b(?:HIVE|META)-\d+\b/i],
  ['local path', /(?<![\w.])\/(?:tmp|home)(?:\/|\b)/i],
  ['private host', /\b(?:[\w-]+\.)+(?:home\.arpa|internal|lan|corp)\b|https?:\/\/[\w.-]+\.local\b/i],
  ...(process.env.LEAK_DENYLIST ?? '')
    .split('\n')
    .map(line => line.trim())
    .filter(line => line && !line.startsWith('#'))
    .map(source => ['deny list', new RegExp(source, 'iu')]),
];

function walk(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap(entry => {
    const path = join(directory, entry.name);
    return entry.isDirectory() ? walk(path) : [path];
  });
}

const tracked = execFileSync('git', ['ls-files', '-z'], { encoding: 'utf8' }).split('\0').filter(Boolean);
const generated = existsSync('dist') ? walk('dist') : [];
let findings = 0;
function scan(path, content, line) {
  for (const [label, pattern] of rules) {
    if (!pattern.test(content)) continue;
    console.error(`${path}${line ? `:${line}` : ''} (${label})`);
    findings++;
  }
}

for (const path of new Set([...tracked, ...generated])) {
  scan(path, path);
  if (path === 'scripts/test-leaks.mjs') continue;
  const text = readFileSync(path, 'utf8');
  if (text.includes('\0')) continue; // binary assets such as fonts
  const lines = text.split('\n');
  lines.forEach((line, index) => scan(path, line, index + 1));
}

const extra = rules.length - 3;
console.log(`Scanned ${tracked.length} tracked paths and ${generated.length} generated files with ${extra} deny-list rules. Findings: ${findings}.`);
if (findings) process.exitCode = 1;
