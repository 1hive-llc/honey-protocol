import { resolve } from 'node:path';
import { actor, anvil, cast, deployStack, fixtureConfig, writeJson } from './disputes-anvil.mjs';

const [endpoint, directory] = process.argv.slice(2);
const node = anvil(endpoint, directory);
const { CUTOVER_AGREEMENT, CUTOVER_DECISION, CUTOVER_HONEY, CUTOVER_CELESTE, CUTOVER_POOL, CUTOVER_WRAPPED_NATIVE } = process.env;
const bootstrap = actor('Fork-only randomness deployer');
const keeper = actor('Fork-only Keeper');
const zero = '0x' + '0'.repeat(40);
const config = fixtureConfig();
const id = BigInt(node.read([CUTOVER_AGREEMENT, 'getCurrentSettingId()(uint256)']).split(' ')[0]);
const result = await node.call('eth_call', {
  to: CUTOVER_AGREEMENT, data: cast(['calldata', 'getSetting(uint256)', String(id)]),
}, 'latest');
const [arbitrator, cashier, title, content] = JSON.parse(cast(['abi-decode', '--json', 'setting()(address,address,string,bytes)', result]));
if (arbitrator.toLowerCase() !== CUTOVER_CELESTE.toLowerCase() || cashier !== zero) {
  throw new Error('Fork incumbent Agreement setting differs from the expected arbitrator or cashier');
}
await node.unlock(bootstrap);
const rng = node.create(bootstrap, 'BlockhashRNG.sol/BlockHashRNG', 'constructor(address,address,uint256)', CUTOVER_DECISION, zero, '30');
Object.assign(config, {
  chainId: 100, deployer: actor('Fork-only Disputes deployer'), dao: CUTOVER_DECISION, guardian: CUTOVER_DECISION,
  honey: CUTOVER_HONEY, rng, wrappedNative: CUTOVER_WRAPPED_NATIVE,
});
config.agreement = { app: CUTOVER_AGREEMENT, content, previousArbitrator: arbitrator, previousSettingId: id, title };
config.content.treasury = CUTOVER_POOL;
const deployment = await deployStack(node, directory, config, {
  keepers: [keeper], minimumKeepers: 1, minimumStake: String(config.human.minStake),
});
const verification = await deployment.verify('pre-setup', deployment.blockNumber);
writeJson(resolve(directory, 'verification.json'), verification);
process.stdout.write(keeper + ' ' + String(deployment.blockNumber) + '\n');
