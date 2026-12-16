import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const isAddress = (value) => /^0x[\da-f]{40}$/i.test(value) && BigInt(value) !== 0n;
const parse = (file) => JSON.parse(readFileSync(file, 'utf8'), (_, value, { source } = {}) =>
  typeof value === 'number' && !Number.isSafeInteger(value) && /^\d+$/.test(source) ? BigInt(source) : value);
const json = (value) => JSON.stringify(value, (_, v) => typeof v === 'bigint' ? JSON.rawJSON(String(v)) : v, 2) + '\n';

export function prepareDisputes(org, rng, deployer, voter, keeper, directory) {
  if (![org.acl, org.agreement, org.convictionVoting, org.decisionVoting, org.incumbent,
    org.kernel, org.token, org.vault, rng, deployer, voter, keeper].every(isAddress)
    || voter.toLowerCase() === keeper.toLowerCase()) throw Error('Expected deployed addresses and two distinct Keeper addresses');
  const config = parse('script/config/disputes.test-org.json');
  // The org's Agent owns Disputes from creation; Decision Voting governs the Agent (no setup votes).
  Object.assign(config, { dao: org.vault, guardian: org.vault, honey: org.token, rng, deployer });
  config.agreement.app = org.agreement;
  config.agreement.previousArbitrator = org.incumbent;
  config.content.treasury = org.vault;
  const { acl, convictionVoting, decisionVoting, kernel } = org;
  const legacy = { acl, convictionVoting, decisionVoting, kernel };
  const policy = { keepers: [voter, keeper], minimumKeepers: 2, minimumStake: '200000000000000000' };
  mkdirSync(directory, { recursive: true });
  for (const [name, contents] of Object.entries({ config, legacy, policy })) {
    writeFileSync(resolve(directory, name + '.json'), json(contents));
  }
  return { config, legacy, policy };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [org, rng, deployer, voter, keeper, output] = process.argv.slice(2);
  if (!output) throw Error('Usage: prepare-disputes.mjs <org.json> <rng> <deployer> <voter> <keeper> <output-directory>');
  prepareDisputes(parse(org), rng, deployer, voter, keeper, output);
}
