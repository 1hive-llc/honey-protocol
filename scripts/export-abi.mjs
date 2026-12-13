import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { basename, join } from 'node:path';

const args = process.argv.slice(2);
if (args.length > 1 || (args.length === 1 && args[0] !== '--check')) {
  throw new Error('Usage: npm run abi:export or npm run abi:check');
}
const check = args[0] === '--check';
const { version } = JSON.parse(readFileSync('package.json', 'utf8'));
const release = join('abi', `v${version}`);
const vendor = 'vendor/kleros-v2/contracts/src';
const upstream = [
  `${vendor}/arbitration/KlerosCore.sol`,
  `${vendor}/arbitration/SortitionModule.sol`,
  `${vendor}/arbitration/RatesConverter.sol`,
  `${vendor}/arbitration/dispute-kits/DisputeKitClassic.sol`,
  `${vendor}/honey/HoneyStakeWeightStrategy.sol`,
];

execFileSync('forge', ['build'], { stdio: 'inherit' });
const config = JSON.parse(execFileSync('forge', ['config', '--json'], { encoding: 'utf8' }));
const sourceFiles = readdirSync('src', { recursive: true, encoding: 'utf8' })
  .filter(file => file.endsWith('.sol') && !file.startsWith('mocks/'))
  .map(file => `src/${file}`);
const exports = new Map();
const contracts = {};
const compilerSettings = {};
const json = value => JSON.stringify(value, null, 2) + '\n';

for (const source of [...sourceFiles, ...upstream].sort()) {
  const file = basename(source);
  const contract = basename(file, '.sol');
  const candidates = [
    join(config.out, file, `${contract}.json`),
    join(config.out, source.replace(/^src\//, ''), `${contract}.json`),
  ];
  const artifact = candidates
    .filter(path => existsSync(path))
    .map(path => JSON.parse(readFileSync(path, 'utf8')))
    .find(item => item.metadata?.settings?.compilationTarget?.[source] === contract);
  if (!artifact) {
    throw new Error(`Unexpected compilation target for ${source}`);
  }
  const { compiler, settings } = artifact.metadata;
  const { compilationTarget, ...settingsWithoutTarget } = settings;
  if (artifact.abi.length === 0) continue;
  if (Object.hasOwn(contracts, contract)) throw new Error(`Duplicate ABI export: ${contract}`);

  // Solidity omits revert-string handling from artifact metadata.
  const compilerConfiguration = {
    compiler,
    settings: { ...settingsWithoutTarget, debug: { revertStrings: config.revert_strings } },
  };
  const settingsId = createHash('sha256')
    .update(json(compilerConfiguration))
    .digest('hex');
  compilerSettings[settingsId] = compilerConfiguration;
  const selectors = Object.fromEntries(Object.entries(artifact.methodIdentifiers).sort(([a], [b]) => (
    a < b ? -1 : a > b ? 1 : 0
  )).map(([signature, selector]) => [signature, `0x${selector}`]));
  const fileName = `${contract}.json`;
  exports.set(fileName, json({ abi: artifact.abi, selectors }));
  contracts[contract] = { source, file: fileName, compilerSettings: settingsId };
}

exports.set('manifest.json', json({ version: `v${version}`, contracts, compilerSettings }));
const checksums = [...exports.keys()].sort().map(file => (
  `${createHash('sha256').update(exports.get(file)).digest('hex')}  ${file}\n`
)).join('');
exports.set('SHA256SUMS', checksums);

if (check) {
  const actualFiles = new Set(readdirSync(release));
  const changed = [];
  for (const [file, contents] of exports) {
    if (!actualFiles.delete(file) || !readFileSync(join(release, file)).equals(Buffer.from(contents))) {
      changed.push(file);
    }
  }
  if (changed.length || actualFiles.size) {
    throw new Error(`ABI release differs from build. Missing or changed: ${changed.join(', ')}. Unexpected: ${[...actualFiles].join(', ')}.`);
  }
} else {
  if (existsSync(release)) throw new Error(`Release already exists: ${release}. Bump the version for a new release.`);
  mkdirSync(release, { recursive: true });
  for (const [file, contents] of exports) writeFileSync(join(release, file), contents);
}
console.log(`${check ? 'Verified' : 'Exported'} ${Object.keys(contracts).length} contract ABIs in ${release}.`);
