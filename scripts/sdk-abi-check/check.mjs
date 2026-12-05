import { readFileSync } from 'node:fs';
import {
  adapterAbi, classicAbi, coreAbi, eligibilityAbi, sortitionAbi, strategyAbi,
} from '@1hive/honey-sdk/kleros-abis';

const groups = {
  DisputeKitClassic: classicAbi,
  HoneyStakeWeightStrategy: strategyAbi,
  IdentityRegistryEligibility: eligibilityAbi,
  KlerosAgreementAdapter: adapterAbi,
  KlerosCore: coreAbi,
  SortitionModule: sortitionAbi,
};
const { version } = JSON.parse(readFileSync(new URL('../../package.json', import.meta.url), 'utf8'));
const release = new URL(`../../abi/v${version}/`, import.meta.url);

function canonicalType({ type, components }) {
  return components ? `(${components.map(canonicalType).join(',')})${type.slice('tuple'.length)}` : type;
}

function signature({ name, inputs }) {
  return `${name}(${inputs.map(canonicalType).join(',')})`;
}

function outputShape({ type, components }) {
  // viem decodes named tuple components into object properties.
  return components ? {
    type,
    components: components.map(component => ({ name: component.name, ...outputShape(component) })),
  } : { type };
}

let checked = 0;
let mismatches = 0;
for (const [contract, sdkAbi] of Object.entries(groups)) {
  const { abi } = JSON.parse(readFileSync(new URL(`${contract}.json`, release), 'utf8'));
  const functions = new Map(abi.filter(entry => entry.type === 'function').map(entry => [signature(entry), entry]));
  for (const client of sdkAbi) {
    if (client.type !== 'function') throw new Error(`Unexpected SDK ABI entry type: ${client.type}`);
    checked++;
    const key = signature(client);
    const built = functions.get(key);
    if (!built) {
      console.error(`${contract}.${key}: missing from compiled ABI`);
      mismatches++;
      continue;
    }
    const shapes = entry => JSON.stringify(entry.outputs.map(outputShape));
    if (client.stateMutability !== built.stateMutability || shapes(client) !== shapes(built)) {
      console.error(`${contract}.${key}: SDK ${client.stateMutability} ${shapes(client)}; compiled ${built.stateMutability} ${shapes(built)}`);
      mismatches++;
    }
  }
}
console.log(`Compared ${checked} SDK functions across ${Object.keys(groups).length} compiled ABIs. Mismatches: ${mismatches}.`);
if (mismatches) process.exitCode = 1;
