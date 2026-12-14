import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  PRIVILEGED_EVENT_SPEC,
  abiEventSignature,
  buildEventTopics,
} from '../script/cutover/verify-deployment.mjs';

const OWNED_CONTRACTS = [
  {
    role: 'coreImplementation',
    artifact: 'KlerosCore.sol/KlerosCore.json',
    source: 'vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol',
    // Setters that emit events indirectly through internal helpers.
    indirectEmits: {
      enableDisputeKits: ['DisputeKitEnabled'],
      _authorizeUpgrade: ['Upgraded'],
    },
    // Setters with no emitted event; covered by CheckDisputes current-state checks.
    eventlessSetters: new Set([
      'changeGuardian',
      'changePinakion',
      'changeJurorProsecutionModule',
      'changeRatesConverter',
      'changeSortitionModule',
      'changeJurorNft',
      'changeArbitrableWhitelistEnabled',
      'executeOwnerProposal',
    ]),
  },
  {
    role: 'sortitionImplementation',
    artifact: 'SortitionModule.sol/SortitionModule.json',
    source: 'vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol',
    indirectEmits: {
      _authorizeUpgrade: ['Upgraded'],
    },
    eventlessSetters: new Set([
      'changeCore',
      'changeMinStakingTime',
      'changeMaxDrawingTime',
      'changeRandomNumberGenerator',
      'changeMaxStakePerJuror',
      'changeMaxTotalStaked',
    ]),
  },
  {
    role: 'disputeKitImplementation',
    artifact: 'DisputeKitClassic.sol/DisputeKitClassic.json',
    source: 'vendor/kleros-v2/contracts/src/arbitration/dispute-kits/DisputeKitClassic.sol',
    indirectEmits: {
      _authorizeUpgrade: ['Upgraded'],
    },
    eventlessSetters: new Set([
      'changeCore',
      'executeOwnerProposal',
    ]),
  },
  {
    role: 'ratesConverter',
    artifact: 'RatesConverter.sol/RatesConverter.json',
    source: 'vendor/kleros-v2/contracts/src/arbitration/RatesConverter.sol',
    indirectEmits: {},
    eventlessSetters: new Set(),
  },
  {
    role: 'stakeRegistry',
    artifact: 'StakeRegistry.sol/StakeRegistry.json',
    source: 'src/staking/StakeRegistry.sol',
    indirectEmits: {
      setManager: ['ManagerSet', 'ManagerChangeScheduled'],
    },
    eventlessSetters: new Set(),
  },
  {
    role: 'identityRegistry',
    artifact: 'IdentityRegistry.sol/IdentityRegistry.json',
    source: 'src/identity/IdentityRegistry.sol',
    indirectEmits: {
      verifyIdentity: ['IdentityVerified', 'AccountLinked'],
      linkAccount: ['AccountLinked'],
    },
    eventlessSetters: new Set(),
  },
  {
    role: 'executor',
    artifact: 'OptimisticExecutor.sol/OptimisticExecutor.json',
    source: 'src/optimistic/OptimisticExecutor.sol',
    indirectEmits: {},
    eventlessSetters: new Set(),
  },
  {
    role: 'optimisticAdapter',
    artifact: 'KlerosOptimisticArbitratorAdapter.sol/KlerosOptimisticArbitratorAdapter.json',
    source: 'src/optimistic/KlerosOptimisticArbitratorAdapter.sol',
    indirectEmits: {},
    eventlessSetters: new Set(),
  },
  {
    role: 'contentManager',
    artifact: 'ContentChallengeManager.sol/ContentChallengeManager.json',
    source: 'src/content/ContentChallengeManager.sol',
    indirectEmits: {},
    eventlessSetters: new Set(),
  },
];

function extractPrivilegedFunctions(source) {
  const results = [];
  const fnRe = /function\s+(\w+)\s*\([^)]*\)[^{;]*(?:onlyByOwner|onlyOwner|onlyByOwnerOrGuardian)[^{;]*\{/gs;
  for (const match of source.matchAll(fnRe)) {
    const name = match[1];
    let depth = 1;
    let i = match.index + match[0].length;
    while (i < source.length && depth > 0) {
      if (source[i] === '{') depth++;
      else if (source[i] === '}') depth--;
      i++;
    }
    const body = source.slice(match.index + match[0].length, i);
    const emits = [...body.matchAll(/\bemit\s+(\w+)\s*\(/g)].map((m) => m[1]);
    results.push({ name, emits });
  }
  return results;
}

test('derives privileged event signatures from compiled ABIs and covers every emitting owner-only setter', () => {
  const topics = buildEventTopics('out');
  const allCoveredNames = new Set([
    ...PRIVILEGED_EVENT_SPEC.upgrade.map(([, name]) => name),
    ...PRIVILEGED_EVENT_SPEC.ownershipStarted.map(([, name]) => name),
    ...PRIVILEGED_EVENT_SPEC.ownershipChanged.map(([, name]) => name),
    ...PRIVILEGED_EVENT_SPEC.role.map(([, name]) => name),
  ]);

  // Verify exact ABI-derived signatures for KlerosCore court and fee-token events.
  assert.equal(
    abiEventSignature('out', 'KlerosCore.sol/KlerosCore.json', 'CourtCreated'),
    'CourtCreated(uint96,uint96,bool,uint256,uint256,uint256,uint256,uint256[4],uint256[],address)',
  );
  assert.equal(
    abiEventSignature('out', 'KlerosCore.sol/KlerosCore.json', 'CourtModified'),
    'CourtModified(uint96,bool,uint256,uint256,uint256,uint256,uint256[4],address)',
  );
  assert.equal(
    abiEventSignature('out', 'KlerosCore.sol/KlerosCore.json', 'AcceptedFeeToken'),
    'AcceptedFeeToken(address,bool)',
  );
  assert.ok(topics.roleTopics.size >= 24);

  for (const spec of OWNED_CONTRACTS) {
    const source = readFileSync(spec.source, 'utf8');
    const artifact = JSON.parse(readFileSync(`out/${spec.artifact}`, 'utf8'));
    const abiEvents = new Set((artifact.abi ?? []).filter((e) => e.type === 'event').map((e) => e.name));
    const fns = extractPrivilegedFunctions(source);
    assert.ok(fns.length > 0, `Expected privileged functions in ${spec.source}`);
    for (const { name, emits } of fns) {
      const effectiveEmits = [...new Set([...emits, ...(spec.indirectEmits[name] ?? [])])];
      if (effectiveEmits.length === 0) {
        assert.ok(
          spec.eventlessSetters.has(name),
          `Unlisted eventless privileged setter ${spec.role}.${name} — document and verify current-state coverage`,
        );
        continue;
      }
      for (const eventName of effectiveEmits) {
        assert.ok(abiEvents.has(eventName), `Event ${eventName} from ${spec.role}.${name} missing from compiled ABI`);
        assert.ok(
          allCoveredNames.has(eventName),
          `Privileged event ${eventName} emitted by ${spec.role}.${name} is not covered by verify-deployment.mjs`,
        );
      }
    }
  }
});
