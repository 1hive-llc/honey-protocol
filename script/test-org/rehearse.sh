#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 4 || ! $1 =~ ^[0-9]+$ || ! $2 =~ ^0x[0-9a-fA-F]{40}$ || ! $3 =~ ^0x[0-9a-fA-F]{40}$ ]]; then
  echo 'Usage: bash script/test-org/rehearse.sh <finalized-block> <voter> <second-keeper> <log-directory>' >&2
  exit 2
fi
block="$1"
output="$(realpath -m "$4")"
mkdir -p "$output" cache/disputes-local
scratch="$(mktemp -d "$PWD/cache/disputes-local/test-org.XXXXXX")"
rpc="${TEST_ORG_FORK_RPC:-https://rpc.gnosischain.com}"

anvil --host 127.0.0.1 --port 0 --accounts 0 --chain-id 100 --slots-in-an-epoch 1 \
  --fork-url "$rpc" --fork-block-number "$block" --compute-units-per-second 60 --fork-retry-backoff 6500 \
  > >(awk '!/Mnemonic:|Private Keys/ { print; fflush() }' >"$output/anvil.log") 2>&1 &
anvil_pid=$!
cleanup() {
  kill "$anvil_pid" 2>/dev/null || true
  wait "$anvil_pid" 2>/dev/null || true
  rm -rf "$scratch"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 150; attempt++)); do
  endpoint="$(awk '/^Listening on 127[.]0[.]0[.]1:[0-9]+$/ { print $3; exit }' "$output/anvil.log")"
  if [[ -n "$endpoint" ]]; then
    node script/test-org/rehearse.mjs "http://$endpoint" "$scratch" "$output" "$2" "$3" 2>&1 | tee "$output/rehearsal.log"
    exit
  fi
  if ! kill -0 "$anvil_pid" 2>/dev/null; then break; fi
  sleep 0.2
done

cat "$output/anvil.log" >&2
echo 'Anvil did not start its loopback Gnosis fork' >&2
exit 1
