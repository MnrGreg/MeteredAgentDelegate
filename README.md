# Metered agent delegate

EIP-7702 delegate that lets a registered session key authorize EIP-3009 payments from an existing EOA, and submit a bounded batch of calls, under one daily cap per token and lane.

The account stays the user's address. The user signs an EIP-7702 authorization for the proxy, then the wallet calls `registerAgent` on itself. After that, the session key can sign. The user does not approve each in-budget payment.

This contract is unaudited custody code.

## Benefits

- The user keeps the same address and the same token balance. Funds are not moved into a new smart account or into the agent's own wallet before a payment.
- One approval sets the delegation and the allowance. Later payments inside that allowance do not need another user signature.
- The daily cap is checked on chain when the token settles the payment. A service that prepares the payment cannot raise the cap.
- Several agents can be registered on the same wallet. Each agent has its own allowance, and unused allowance stays in the user's account.
- An x402 seller that accepts EIP-3009 can be paid from the user's wallet. The facilitator submits the transfer and pays the gas.
- The session key can also submit a bounded token call. It cannot send the wallet's ETH, and it can call only a listed token or a contract the user approved.
- `revokeAgent` stops that agent on the next signature check, including an authorization that was signed and not yet settled.
- The proxy address stays the same when the beacon points at a new implementation. Wallets do not sign a new EIP-7702 authorization for that upgrade.

## What it enforces

- A session key is registered once. `revokeAgent` stops it on the next signature check, including authorizations that were already signed.
- EIP-3009 pulls and `executeWithAgentSig` share one cap per token and lane. The reference profile is 2 USDC on the fine lane and 8 USDC on the coarse lane.
- The EIP-3009 budget is a quantized nonce chain. A payment rounds up to the lane quantum. The chain check reads burned token nonces. `isValidSignature` does not write storage and does not revert. Success is `0x1626ba7e`. Failure is `0xffffffff`.
- The signature passed to the token is `0x01` plus the ABI-encoded agent envelope. It is longer than 65 bytes, so the token uses the `bytes` overload. Do not wrap it in ERC-6492.
- A 65-byte signature is accepted only as the account itself.
- Agent calls cannot send ETH from the wallet. A call target must be a listed token or a contract approved in `targets`. `approve`, allowance changes, `permit`, and `setApprovalForAll` are rejected.
- Admin calls are wallet self-calls: `registerAgent`, `revokeAgent`, `setLane`, `setPayees`, `setTargets`.

The contract does not use MetaMask DelegationManager, caveat enforcers, or ERC-7710.

## Addresses

Wallets authorize the proxy. The beacon holds the implementation. `upgradeTo` changes the code of every wallet delegated to the proxy.

| | |
| --- | --- |
| Proxy, the EIP-7702 target | `0xCA9F40B3B21fA0a8e853b615FD1A7D30cDBFa4E9` |
| Beacon | `0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c` |
| Beacon owner | `0x0889eaC513517720F31486649830369A2EAa887F` |
| Implementation v1 | `0x05C09d0aD232718c8db28f1B6b92669382F73160` |
| Implementation v2 | `0x49a7251b7445C59BD1B5e194982347dad65dFf7F` |
| Implementation v3 | `0x42e3Ea69C08D6a72f1fC098D08760b0Cd51E74BB` |
| CREATE2 factory | `0x4e59b44847b379578588920cA78FbF26c0B4956C` |

The proxy address stays fixed because the beacon was created with the v1 implementation. `deploy/initcode.hex` is that v1 bytecode, kept so the same beacon and proxy can be reproduced. The live implementation is whichever address the beacon currently returns.

`ping()` returns `0x5c36b186`. After delegation, wallet code is `0xef0100` plus the proxy address.

## Build and test

Foundry, Solidity 0.8.28, EVM Prague. `via_ir` stays off.

```bash
forge test --no-match-contract Fork
```

Fork tests need a Base Sepolia RPC and are named with `Fork`.

## Deploy

`deploy/deploy.sh` publishes the v1 implementation, the beacon, and the proxy at the CREATE2 addresses above. The beacon owner is Ledger path `m/44'/60'/8'/0/0`. The deployer at `m/44'/60'/5'/0/0` pays gas and is not the owner. A later implementation is published at its own address, and the beacon owner calls `upgradeTo`. The proxy address does not change.

```bash
deploy/deploy.sh --rpc-url https://sepolia.base.org
deploy/deploy.sh --rpc-url https://sepolia.base.org --broadcast
```

Without `--broadcast` the script only prints what is already deployed. The beacon owner later calls `upgradeTo` to point every delegated wallet at a new implementation.

## Layout

- `src/MeteredAgentDelegate.sol` — the delegate
- `src/MeteredAgentBeacon.sol` — upgrade beacon
- `src/MeteredAgentProxy.sol` — EIP-7702 target; the beacon address is immutable
- `src/TwoLaneProfile.sol` — reference lane parameters
- `deploy/initcode.hex` — frozen v1 creation bytecode, required to reproduce the beacon address
- `test/` — unit tests and Base Sepolia fork tests

## License

MIT. See `LICENSE`.
