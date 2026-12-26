#!/usr/bin/env bash
# Publish MeteredAgentDelegate v2 at a new CREATE2 address and print the
# beacon upgrade the Ledger owner must send.
#
# v2 shares each lane cap between EIP-3009 and executeWithAgentSig.
# Wallets stay delegated to the proxy. The owner calls upgradeTo on the beacon.
# This script never sends upgradeTo. The deployer key only publishes the
# implementation.
#
# Usage:
#   deploy/upgrade.sh --rpc-url https://sepolia.base.org
#   deploy/upgrade.sh --rpc-url https://sepolia.base.org --broadcast
#
# With --broadcast, the deployer key is PRIVATE_KEY, --private-key, or a
# hidden prompt. The prompt is not written to shell history.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C
BEACON=0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c
OWNER_PATH="m/44'/60'/8'/0/0"
EXPECTED_OWNER=0x0889eaC513517720F31486649830369A2EAa887F

V2_SALT=0xf610b0dd80b704ec8557418c5efdc0dafd26414491402a918f42f8a7b48267d6
V2_CREATION_HASH=0xe4cd372c45944ddf80f96f444ab6b3118bbad4ce152c8c667da2d17e65df6ad4
V2=0x49a7251b7445C59BD1B5e194982347dad65dFf7F

RPC=""
BROADCAST=0
GAS_LIMIT=15000000
KEY="${PRIVATE_KEY:-}"

usage() {
  cat <<'EOF'
Usage: deploy/upgrade.sh --rpc-url URL [--broadcast] [--private-key KEY] [--gas-limit N]

Publishes the current MeteredAgentDelegate at its v2 CREATE2 address.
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

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rpc-url)
      [[ $# -ge 2 ]] || die "missing value for --rpc-url"
      RPC="$2"
      shift 2
      ;;
    --private-key)
      [[ $# -ge 2 ]] || die "missing value for --private-key"
      KEY="$2"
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

trap 'unset KEY' EXIT

cd "$ROOT"
require_hex "$(cast keccak "Metered agent delegate.v2")" "$V2_SALT" "v2 salt"

init=$(forge inspect src/MeteredAgentDelegate.sol:MeteredAgentDelegate bytecode --offline | tr -d '[:space:]')
require_hex "$(cast keccak "$init")" "$V2_CREATION_HASH" "MeteredAgentDelegate v2 bytecode"
predicted=$(cast create2 --salt "$V2_SALT" --init-code "$init" --deployer "$FACTORY")
require_addr "$predicted" "$V2" "v2 address" >/dev/null

chain=$(cast chain-id --rpc-url "$RPC")
factory_code=$(code_at "$FACTORY")
[[ "$factory_code" != "0x" ]] || die "CREATE2 factory $FACTORY has no code on chain $chain"
beacon_code=$(code_at "$BEACON")
[[ "$beacon_code" != "0x" ]] || die "beacon $BEACON is not deployed on chain $chain. Run deploy/deploy.sh first."

echo "Confirm the beacon owner on the Ledger ($OWNER_PATH)."
if ! owner_raw=$(cast wallet address --ledger --mnemonic-derivation-path "$OWNER_PATH"); then
  die "Could not read the Ledger. Unlock it, open the Ethereum app, and quit Ledger Live."
fi
owner=$(one_addr "$owner_raw")
[[ -n "$owner" ]] || die "Ledger did not return an address at $OWNER_PATH"
owner=$(require_addr "$owner" "$EXPECTED_OWNER" "Ledger $OWNER_PATH")

current=$(cast call "$BEACON" "implementation()(address)" --rpc-url "$RPC")
current=$(checksum "$current")

echo "chain              $chain"
echo "beacon             $BEACON"
echo "beacon owner       $owner"
echo "current impl       $current"
echo "v2 impl            $V2"

if has_code "$V2"; then
  echo "v2 already deployed"
else
  echo "v2 absent"
fi

if [[ "$BROADCAST" -eq 1 ]] && ! has_code "$V2"; then
  if [[ -z "$KEY" ]]; then
    read -r -s -p "Deployer private key: " KEY </dev/tty
    printf '\n' >/dev/tty
  fi
  KEY=$(echo "$KEY" | tr -d '[:space:]')
  [[ "$KEY" =~ ^0x[0-9a-fA-F]{64}$ ]] || die "deployer private key must be a 0x-prefixed 32-byte hex string"
  deployer=$(checksum "$(cast wallet address --private-key "$KEY")")
  [[ "$deployer" != "$owner" ]] || die "deployer $deployer is the beacon owner. Pass a different key."
  payload=$(cast concat-hex "$V2_SALT" "$init")
  cast send "$FACTORY" "$payload" \
    --private-key "$KEY" \
    --rpc-url "$RPC" \
    --gas-limit "$GAS_LIMIT"
  has_code "$V2" || die "v2 missing at $V2 after the factory transaction"
  echo "v2 deployed at $V2"
fi

ping=""
if has_code "$V2"; then
  ping=$(cast call "$V2" "ping()(bytes4)" --rpc-url "$RPC" | tr -d '[:space:]')
  require_hex "$ping" "0x5c36b186" "v2 ping()"
fi

echo
echo "From the Ledger, after v2 has code:"
echo "cast send $BEACON \"upgradeTo(address)\" $V2 --ledger --mnemonic-derivation-path \"$OWNER_PATH\" --rpc-url $RPC"
echo
echo "Then confirm:"
echo "cast call $BEACON \"implementation()(address)\" --rpc-url $RPC"
