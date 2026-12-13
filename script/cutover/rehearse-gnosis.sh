#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 3 || ! $1 =~ ^[0-9]+$ || ! $2 =~ ^0x[0-9a-fA-F]{40}$ ]]; then
  echo 'Usage: bash script/cutover/rehearse-gnosis.sh <finalized-block-number> <wrapped-xdai-address> <log-directory>' >&2
  exit 2
fi
block="$1"
export CUTOVER_WRAPPED_NATIVE="$2"
output="$3"
mkdir -p "$output" cache/disputes-local
rehearsal_state="$(mktemp -d cache/disputes-local/rehearsal.XXXXXX)"
export CUTOVER_REHEARSAL_CONFIG="$rehearsal_state/config.json"
export DISPUTES_ADDRESSES="$rehearsal_state/addresses.json"
export CUTOVER_VERIFICATION_SETUP="$rehearsal_state/verification-setup.json"
export CUTOVER_VERIFICATION_ENABLE="$rehearsal_state/verification-enable.json"
export CUTOVER_VERIFICATION_SWITCH="$rehearsal_state/verification-switch.json"

documented_address() {
  awk -F'|' -v label="$1" '{
    name = $2
    gsub(/^ +| +$/, "", name)
    if (name == label && match($3, /0x[[:xdigit:]]{40}/)) {
      print substr($3, RSTART, RLENGTH)
      exit
    }
  }' docs/gnosis-honey-v1.md docs/gnosis-honey-v1-background.md
}

export CUTOVER_ACL="$(documented_address 'Aragon ACL')"
export CUTOVER_CONVICTION="$(documented_address 'Conviction Voting')"
export CUTOVER_DECISION="$(documented_address 'Decision Voting (Disputable Voting)')"
export CUTOVER_KERNEL="$(documented_address 'DAO Kernel')"
export CUTOVER_AGREEMENT="$(documented_address 'Agreement')"
export CUTOVER_STAKING="$(documented_address 'Honey Staking')"
export CUTOVER_HONEY="$(documented_address 'Honey token (HNY)')"
export CUTOVER_POOL="$(documented_address 'Common Pool (Aragon Agent/Vault)')"
export CUTOVER_CELESTE="$(documented_address 'Celeste court')"
export GNOSIS_CUTOVER_REHEARSAL=true

anvil --host 127.0.0.1 --port 0 --accounts 0 --chain-id 100 --slots-in-an-epoch 1 \
  --fork-url "${GNOSIS_FORK_RPC:-https://rpc.gnosischain.com}" --fork-block-number "$block" \
  --compute-units-per-second 120 --fork-retry-backoff 1500 \
  > >(awk '!/Mnemonic:|Private Keys/ { print; fflush() }' >"$output/anvil.log") 2>&1 &
anvil_pid=$!
cleanup() {
  kill "$anvil_pid" 2>/dev/null || true
  wait "$anvil_pid" 2>/dev/null || true
  rm -rf "$rehearsal_state"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 150; attempt++)); do
  endpoint="$(awk '/^Listening on 127[.]0[.]0[.]1:[0-9]+$/ { print $3; exit }' "$output/anvil.log")"
  if [[ -n "$endpoint" ]]; then
    export CUTOVER_FORK_URL="http://$endpoint"
    rehearsal="$(node test/helpers/prepare-gnosis-disputes.mjs "$CUTOVER_FORK_URL" "$rehearsal_state")"
    read -r CUTOVER_KEEPER CUTOVER_SETUP_BLOCK CUTOVER_ENABLE_BLOCK CUTOVER_SWITCH_BLOCK \
      CUTOVER_EXPECTED_SETUP_HASH CUTOVER_EXPECTED_ENABLE_HASH CUTOVER_EXPECTED_SWITCH_HASH <<< "$rehearsal"
    export CUTOVER_KEEPER CUTOVER_SETUP_BLOCK CUTOVER_ENABLE_BLOCK CUTOVER_SWITCH_BLOCK
    export CUTOVER_EXPECTED_SETUP_HASH CUTOVER_EXPECTED_ENABLE_HASH CUTOVER_EXPECTED_SWITCH_HASH
    forge test --match-path test/GnosisDisputesCutoverRehearsal.t.sol \
      --fork-url "$CUTOVER_FORK_URL" --fork-block-number "$CUTOVER_SETUP_BLOCK" --no-storage-caching -vvv \
      2>&1 | tee "$output/forge-three-phase.log"
    for phase in setup enable-staking switch; do
      awk -v marker="  Fork-only $phase EVMScript bytes" '$0 == marker { getline; print $1; exit }' \
        "$output/forge-three-phase.log" > "$output/cutover-fork-$phase.hex"
      if [[ ! -s "$output/cutover-fork-$phase.hex" ]]; then
        echo "Forge did not log the fork-only $phase payload" >&2
        exit 1
      fi
    done
    exit
  fi
  if ! kill -0 "$anvil_pid" 2>/dev/null; then break; fi
  sleep 0.2
done

cat "$output/anvil.log" >&2
echo 'Anvil did not start its loopback Gnosis fork' >&2
exit 1
