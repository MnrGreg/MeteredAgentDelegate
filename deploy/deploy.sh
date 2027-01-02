#!/usr/bin/env bash
# Deploy the Metered agent delegate set with CREATE2.
# The same factory, salts, bytecode, and beacon owner produce the same
# addresses on every chain. EIP-7702 authorizations point at the proxy.
#
# The beacon owner is read from a Ledger at m/44'/60'/8'/0/0. That key does
# not sign this deployment. The deployer at m/44'/60'/5'/0/0 pays gas and
# signs the CREATE2 factory transactions.
#
# Usage:
#   deploy/deploy.sh --rpc-url https://sepolia.base.org
#   deploy/deploy.sh --rpc-url https://sepolia.base.org --broadcast
#
# A run without --broadcast prints the addresses and what is already deployed.
# With --broadcast, confirm each factory transaction on the Ledger.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
FACTORY=0x4e59b44847b379578588920cA78FbF26c0B4956C
OWNER_PATH="m/44'/60'/8'/0/0"
EXPECTED_OWNER=0x0889eaC513517720F31486649830369A2EAa887F
DEPLOYER_PATH="m/44'/60'/5'/0/0"
EXPECTED_DEPLOYER=0x2260b08c0ad20622E4DEf9CC799f3Fdb611C6a1c

IMPL_SALT=0x2505db055df3be58cb63764288afea1da349f2cf0ab19b2c2058aa1ea0bb5429
BEACON_SALT=0x9b4b09af30d93488d8e7a55d8d9ae8e6a0c69c2dbed95e23854f98dafedc0459
PROXY_SALT=0xd85d77038f3c63099526c363a5bd31c18e806484d4042bb87ff4a521f6a4af91

IMPL_INIT_HASH=0xb015fd1d116116f0ed19ec8bb9d7296b63f5028556536a3108c5234edf969f3b
BEACON_CREATION_HASH=0xce662aae27a48c81d60f222a3c9812040f036d52e691a502f7c3a5e4365a42df
PROXY_CREATION_HASH=0x64e222dcf8fb9c71df13fa4f2365e82adbd79f43f2494f3540f98cfd8e1262b3
BEACON_INIT_HASH=0xaae216a26057858ac34af45cb931f74493b0f469d14335c4ca1809207c006d5d
PROXY_INIT_HASH=0xd79db3ed8a5f8cbbece815b1548adf38edb2d42ba24e0b040e3adb3102daa9df

IMPL=0x05C09d0aD232718c8db28f1B6b92669382F73160
BEACON=0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c
PROXY=0xCA9F40B3B21fA0a8e853b615FD1A7D30cDBFa4E9

RPC=""
BROADCAST=0
GAS_LIMIT=15000000

usage() {
  cat <<'EOF'
Usage: deploy/deploy.sh --rpc-url URL [--broadcast] [--gas-limit N]

Reads the beacon owner from Ledger path m/44'/60'/8'/0/0.
The deployer at m/44'/60'/5'/0/0 pays gas. Without --broadcast, nothing is sent.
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

[[ -n "$RPC" ]] || die "pass --rpc-url. The chain is whichever RPC you point at."
command -v cast >/dev/null || die "cast is not on PATH"
command -v forge >/dev/null || die "forge is not on PATH"
[[ -f "$ROOT/foundry.toml" ]] || die "foundry.toml missing under $ROOT"

chain=$(cast chain-id --rpc-url "$RPC")
factory_code=$(code_at "$FACTORY")
[[ "$factory_code" != "0x" ]] || die "CREATE2 factory $FACTORY has no code on chain $chain"

echo "Confirm the beacon owner on the Ledger ($OWNER_PATH)."
owner=$(ledger_addr "$OWNER_PATH" "$EXPECTED_OWNER")
echo "Confirm the deployer on the Ledger ($DEPLOYER_PATH)."
deployer=$(ledger_addr "$DEPLOYER_PATH" "$EXPECTED_DEPLOYER")
[[ "$deployer" != "$owner" ]] || die "deployer $deployer is the beacon owner. The owner key stays on a different Ledger path."

cd "$ROOT"

require_hex "$(cast keccak "Metered agent delegate.v1")" "$IMPL_SALT" "implementation salt"
require_hex "$(cast keccak "Metered agent delegate.beacon.v1")" "$BEACON_SALT" "beacon salt"
require_hex "$(cast keccak "Metered agent delegate.proxy.v1")" "$PROXY_SALT" "proxy salt"

# initcode.hex is implementation v1. The current source is v3 and must not
# be deployed at the v1 address. deploy/upgrade.sh publishes that source at
# the v3 CREATE2 address.
impl_init=$(tr -d '[:space:]' < "$ROOT/deploy/initcode.hex")
require_hex "$(cast keccak "$impl_init")" "$IMPL_INIT_HASH" "deploy/initcode.hex"

beacon_creation=$(forge inspect src/MeteredAgentBeacon.sol:MeteredAgentBeacon bytecode --offline | tr -d '[:space:]')
proxy_creation=$(forge inspect src/MeteredAgentProxy.sol:MeteredAgentProxy bytecode --offline | tr -d '[:space:]')
require_hex "$(cast keccak "$beacon_creation")" "$BEACON_CREATION_HASH" "MeteredAgentBeacon bytecode"
require_hex "$(cast keccak "$proxy_creation")" "$PROXY_CREATION_HASH" "MeteredAgentProxy bytecode"

beacon_args=$(cast abi-encode "constructor(address,address)" "$IMPL" "$owner")
beacon_init=$(cast concat-hex "$beacon_creation" "$beacon_args")
require_hex "$(cast keccak "$beacon_init")" "$BEACON_INIT_HASH" "beacon init code"

proxy_args=$(cast abi-encode "constructor(address)" "$BEACON")
proxy_init=$(cast concat-hex "$proxy_creation" "$proxy_args")
require_hex "$(cast keccak "$proxy_init")" "$PROXY_INIT_HASH" "proxy init code"

impl_addr=$(cast create2 --salt "$IMPL_SALT" --init-code "$impl_init" --deployer "$FACTORY")
beacon_addr=$(cast create2 --salt "$BEACON_SALT" --init-code "$beacon_init" --deployer "$FACTORY")
proxy_addr=$(cast create2 --salt "$PROXY_SALT" --init-code "$proxy_init" --deployer "$FACTORY")
require_addr "$impl_addr" "$IMPL" "implementation address" >/dev/null
require_addr "$beacon_addr" "$BEACON" "beacon address" >/dev/null
require_addr "$proxy_addr" "$PROXY" "proxy address" >/dev/null

state_of() {
  if has_code "$1"; then
    echo "deployed"
  else
    echo "absent"
  fi
}

echo "chain              $chain"
echo "beacon owner       $owner"
echo "owner path         $OWNER_PATH"
echo "deployer           $deployer"
echo "deployer path      $DEPLOYER_PATH"
echo "implementation     $IMPL  $(state_of "$IMPL")"
echo "beacon             $BEACON  $(state_of "$BEACON")"
echo "proxy              $PROXY  $(state_of "$PROXY")"
echo "7702 target        $PROXY"

deploy_one() {
  local name="$1" addr="$2" salt="$3" init="$4"
  if has_code "$addr"; then
    echo "$name already at $addr"
    return
  fi
  local payload
  payload=$(cast concat-hex "$salt" "$init")
  echo "Confirm the $name deployment on the Ledger ($DEPLOYER_PATH)."
  cast send "$FACTORY" "$payload" \
    --ledger \
    --mnemonic-derivation-path "$DEPLOYER_PATH" \
    --rpc-url "$RPC" \
    --gas-limit "$GAS_LIMIT"
  wait_for_code "$addr" "$name"
  echo "$name deployed at $addr"
}

verify() {
  local ping got_owner got_impl got_beacon
  if has_code "$IMPL"; then
    ping=$(cast call "$IMPL" "ping()(bytes4)" --rpc-url "$RPC" | tr -d '[:space:]')
    require_hex "$ping" "0x5c36b186" "implementation ping()"
  fi
  if has_code "$BEACON"; then
    got_owner=$(cast call "$BEACON" "owner()(address)" --rpc-url "$RPC")
    got_impl=$(cast call "$BEACON" "implementation()(address)" --rpc-url "$RPC")
    require_addr "$got_owner" "$owner" "beacon owner()" >/dev/null
    got_impl=$(checksum "$got_impl")
    case "$got_impl" in
      "$IMPL"|0x49a7251b7445C59BD1B5e194982347dad65dFf7F|0x42e3Ea69C08D6a72f1fC098D08760b0Cd51E74BB) ;;
      *) die "beacon implementation() is $got_impl, expected v1, v2, or v3" ;;
    esac
  fi
  if has_code "$PROXY"; then
    got_beacon=$(cast call "$PROXY" "beacon()(address)" --rpc-url "$RPC")
    ping=$(cast call "$PROXY" "ping()(bytes4)" --rpc-url "$RPC" | tr -d '[:space:]')
    require_addr "$got_beacon" "$BEACON" "proxy beacon()" >/dev/null
    require_hex "$ping" "0x5c36b186" "proxy ping()"
  fi
}

if has_code "$IMPL" && has_code "$BEACON" && has_code "$PROXY"; then
  verify
  echo "All three contracts are already deployed. EIP-7702 target is $PROXY."
  exit 0
fi

if [[ "$BROADCAST" -eq 0 ]]; then
  verify
  echo "Dry run. Re-run with --broadcast to deploy whatever is absent."
  exit 0
fi

balance=$(cast balance "$deployer" --rpc-url "$RPC")
min=1000000000000000
if [[ "$balance" -lt "$min" ]]; then
  die "deployer $deployer has $balance wei on chain $chain. It needs enough for three CREATE2 deployments."
fi

deploy_one "implementation" "$IMPL" "$IMPL_SALT" "$impl_init"
deploy_one "beacon" "$BEACON" "$BEACON_SALT" "$beacon_init"
deploy_one "proxy" "$PROXY" "$PROXY_SALT" "$proxy_init"
verify

echo "Deployed. Point EIP-7702 authorizations at $PROXY."
echo "The beacon still points at implementation v1. Run deploy/upgrade.sh to publish v3, then send upgradeTo from the Ledger."
