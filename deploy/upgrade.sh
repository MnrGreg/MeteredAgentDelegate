#!/usr/bin/env bash
# Publish MeteredAgentDelegate v3 at its CREATE2 address and print the
# beacon upgrade the Ledger owner must send.
#
# v3 adds the call-target allowlist and rejects agent ETH sends.
# Wallets stay delegated to the proxy. The owner calls upgradeTo on the beacon.
# This script never sends upgradeTo. The deployer at m/44'/60'/5'/0/0 only
# publishes the implementation.
#
# Usage:
#   deploy/upgrade.sh --rpc-url https://sepolia.base.org
#   deploy/upgrade.sh --rpc-url https://sepolia.base.org --broadcast
#
# With --broadcast, confirm the factory transaction on the Ledger.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C
BEACON=0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c
OWNER_PATH="m/44'/60'/8'/0/0"
EXPECTED_OWNER=0x0889eaC513517720F31486649830369A2EAa887F
DEPLOYER_PATH="m/44'/60'/5'/0/0"
EXPECTED_DEPLOYER=0x2260b08c0ad20622E4DEf9CC799f3Fdb611C6a1c

V3_SALT=0x2af3401795db3b614b14caf5757a63b1f65e5dea59eadc21f926ff8da79ee07a
V3_CREATION_HASH=0x66a9a117b6c3f8affd1ac9f241924ec35c660a2b8f68848e87d75a92ff171663
V3=0x42e3Ea69C08D6a72f1fC098D08760b0Cd51E74BB

RPC=""
BROADCAST=0
GAS_LIMIT=15000000

usage() {
  cat <<'EOF'
Usage: deploy/upgrade.sh --rpc-url URL [--broadcast] [--gas-limit N]

Publishes the current MeteredAgentDelegate at its v3 CREATE2 address.
The deployer at m/44'/60'/5'/0/0 pays gas.
Prints the Ledger upgradeTo for beacon 0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c.
Does not send upgradeTo.
EOF
}

die() {
  echo "$1" >&2
  exit 1
}

require_hex() {
  local got="$1" expected="$2" label="$3"
  if [[ "$got" != "$expected" ]]; then
    die "$label is $got, expected $expected"
  fi
}

one_addr() {
  # 40 hex chars only when they are not the prefix of a longer word.
  # cast create2 prints "address<tab>salt", and the salt is 32 bytes.
  printf '%s\n' "$1" | grep -Eo '0x[0-9a-fA-F]{40}([^0-9a-fA-F]|$)' | grep -Eo '0x[0-9a-fA-F]{40}' | head -n 1
}

checksum() {
  cast to-checksum "$(one_addr "$1")"
}

require_addr() {
  local got expected label
  got=$(checksum "$1")
  expected=$(checksum "$2")
  label="$3"
  if [[ "$got" != "$expected" ]]; then
    die "$label is $got, expected $expected"
  fi
  echo "$got"
}

code_at() {
  cast code "$1" --rpc-url "$RPC"
}

has_code() {
  local code
  code=$(code_at "$1")
  [[ "$code" != "0x" ]]
}

wait_for_code() {
  local addr="$1" label="$2" i
  for i in $(seq 1 20); do
    if has_code "$addr"; then
      return 0
    fi
    sleep 1
  done
  die "$label missing at $addr after the factory transaction"
}

ledger_addr() {
  local deriv="$1" expected="$2" raw addr
  if ! raw=$(cast wallet address --ledger --mnemonic-derivation-path "$deriv"); then
    die "Could not read the Ledger. Unlock it, open the Ethereum app, and quit Ledger Live."
  fi
  addr=$(one_addr "$raw")
  [[ -n "$addr" ]] || die "Ledger did not return an address at $deriv"
  require_addr "$addr" "$expected" "Ledger $deriv"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rpc-url)
      [[ $# -ge 2 ]] || die "missing value for --rpc-url"
      RPC="$2"
      shift 2
      ;;
    --gas-limit)
      [[ $# -ge 2 ]] || die "missing value for --gas-limit"
      GAS_LIMIT="$2"
      shift 2
      ;;
    --broadcast)
      BROADCAST=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -n "$RPC" ]] || die "pass --rpc-url"
command -v cast >/dev/null || die "cast is not on PATH"
command -v forge >/dev/null || die "forge is not on PATH"

cd "$ROOT"
require_hex "$(cast keccak "Metered agent delegate.v3")" "$V3_SALT" "v3 salt"

init=$(forge inspect src/MeteredAgentDelegate.sol:MeteredAgentDelegate bytecode --offline | tr -d '[:space:]')
require_hex "$(cast keccak "$init")" "$V3_CREATION_HASH" "MeteredAgentDelegate v3 bytecode"
predicted=$(cast create2 --salt "$V3_SALT" --init-code "$init" --deployer "$FACTORY")
require_addr "$predicted" "$V3" "v3 address" >/dev/null

chain=$(cast chain-id --rpc-url "$RPC")
factory_code=$(code_at "$FACTORY")
[[ "$factory_code" != "0x" ]] || die "CREATE2 factory $FACTORY has no code on chain $chain"
beacon_code=$(code_at "$BEACON")
[[ "$beacon_code" != "0x" ]] || die "beacon $BEACON is not deployed on chain $chain. Run deploy/deploy.sh first."

echo "Confirm the beacon owner on the Ledger ($OWNER_PATH)."
owner=$(ledger_addr "$OWNER_PATH" "$EXPECTED_OWNER")
echo "Confirm the deployer on the Ledger ($DEPLOYER_PATH)."
deployer=$(ledger_addr "$DEPLOYER_PATH" "$EXPECTED_DEPLOYER")
[[ "$deployer" != "$owner" ]] || die "deployer $deployer is the beacon owner. The owner key stays on a different Ledger path."

current=$(cast call "$BEACON" "implementation()(address)" --rpc-url "$RPC")
current=$(checksum "$current")

echo "chain              $chain"
echo "beacon             $BEACON"
echo "beacon owner       $owner"
echo "deployer           $deployer"
echo "deployer path      $DEPLOYER_PATH"
echo "current impl       $current"
echo "v3 impl            $V3"

if has_code "$V3"; then
  echo "v3 already deployed"
else
  echo "v3 absent"
fi

if [[ "$BROADCAST" -eq 1 ]] && ! has_code "$V3"; then
  balance=$(cast balance "$deployer" --rpc-url "$RPC")
  min=1000000000000000
  if [[ "$balance" -lt "$min" ]]; then
    die "deployer $deployer has $balance wei on chain $chain. It needs enough for the v3 CREATE2 deployment."
  fi
  payload=$(cast concat-hex "$V3_SALT" "$init")
  echo "Confirm the v3 deployment on the Ledger ($DEPLOYER_PATH)."
  cast send "$FACTORY" "$payload" \
    --ledger \
    --mnemonic-derivation-path "$DEPLOYER_PATH" \
    --rpc-url "$RPC" \
    --gas-limit "$GAS_LIMIT"
  wait_for_code "$V3" "v3"
  echo "v3 deployed at $V3"
fi

ping=""
if has_code "$V3"; then
  ping=$(cast call "$V3" "ping()(bytes4)" --rpc-url "$RPC" | tr -d '[:space:]')
  require_hex "$ping" "0x5c36b186" "v3 ping()"
fi

echo
echo "From the Ledger, after v3 has code:"
echo "cast send $BEACON \"upgradeTo(address)\" $V3 --ledger --mnemonic-derivation-path \"$OWNER_PATH\" --rpc-url $RPC"
echo
echo "Then confirm:"
echo "cast call $BEACON \"implementation()(address)\" --rpc-url $RPC"
