#!/usr/bin/env bash
set -euo pipefail

mkdir -p cache
anvil_log="$(mktemp cache/anvil.XXXXXX)"
anvil --host 127.0.0.1 --port 0 --accounts 0 --slots-in-an-epoch 1 >"$anvil_log" 2>&1 &
anvil_pid=$!
cleanup() {
  kill "$anvil_pid" 2>/dev/null || true
  wait "$anvil_pid" 2>/dev/null || true
  rm -f "$anvil_log"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 100; attempt++)); do
  endpoint="$(sed -n 's/^Listening on \(127\.0\.0\.1:[0-9][0-9]*\)$/\1/p' "$anvil_log")"
  if [[ -n "$endpoint" ]]; then
    forge test --match-path 'test/Deploy*.t.sol' --fork-url "http://$endpoint" --no-storage-caching
    DISPUTES_LOCAL_ANVIL="http://$endpoint" node --test test/disputes-attestation.test.mjs
    exit
  fi
  if ! kill -0 "$anvil_pid" 2>/dev/null; then
    break
  fi
  sleep 0.1
done

cat "$anvil_log" >&2
echo 'Local Anvil did not start' >&2
exit 1
