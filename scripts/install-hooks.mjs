import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';

// Use the repository's Git hooks (.githooks). Skipped in CI and when npm
// installs this package somewhere that is not this repository's checkout.
if (!process.env.CI && existsSync('.git') && existsSync('.githooks/pre-push')) {
  execFileSync('git', ['config', 'core.hooksPath', '.githooks']);
}
