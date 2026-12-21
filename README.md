# zil-2-l1

Migration of ZIL from Zilliqa 2 to Ethereum mainnet as an ERC-20. Zilliqa 2 is frozen by a final hard fork, a public
migration list is compiled from the frozen state, and an escrow on Ethereum holds the whole supply and the list's
Merkle root. Holders claim their ZIL from the escrow by EIP-712 signature (EVM accounts), zero-knowledge proof
(legacy accounts, with the ZKP app) or a direct transaction; every claim carries the account's leaf and Merkle proof.
A relayer pays the gas of relayed claims; direct claims pay their own.

| Path | Contents |
|---|---|
| [`contracts/`](contracts/) | `L1Escrow_v1.sol`, the escrow as deployed, and `L1Escrow_v2.sol`, its upgrade, which adds the guardian's `claimFor` for EVM accounts such as exchanges' (UUPS proxy, with AccessControl roles: a timelock whose proposer, executor and canceller is a Safe holds `DEFAULT_ADMIN_ROLE`; the Safe holds `GUARDIAN_ROLE`, who can pause the claims, or freeze one key's for a time, at once, or claim for EVM accounts), `ZilToken.sol` and the Groth16 verifier, with their Foundry tests |
| [`scripts/`](scripts/) | every script prints its usage and settings with `-h`; `deploy.sh` (timelock, escrow and token), `verify.sh` (their source on Etherscan and Sourcify), `upgrade.sh` (a new escrow implementation: dry run on a fork, deployment, verification), `governance.sh` (the Safe's timelock calls: the root, corrections, unpausing, upgrades, new holders of the timelock's roles or a new timelock as admin; and its calls as guardian: pausing, freezing one key, claiming for EVM accounts), `rehearse.sh` (everything end to end on anvil or a mainnet fork) |
| [`deployments/`](deployments/) | the records of the deployments, `mainnet.json` and `sepolia.json`, as `deploy.sh` wrote them and `upgrade.sh` added each upgrade: pass one as `DEPLOYMENT` to `governance.sh`, `upgrade.sh` and `verify.sh`. Their `timelock` and `safe` are the deployment's: the Sepolia escrow's admin has moved since to a new timelock, whose roles another Safe holds, so `SAFE` names that Safe for timelock operations there (`governance.sh -h`) |
| [`relayer/`](relayer/README.md) | the relayer: validates claims, queues them while gas is above its ceiling, and sends them in batches through Multicall3; it also answers `eth_chainId` and `web3_clientVersion` (the app checks the one and shows the other) |
| [`app/`](app/README.md) | the Flutter claim app |
| [`snapshot/`](snapshot/README.md) | `zil-snapshot`: compiles the migration list from a Zilliqa 2 checkpoint and a zq2 node's database, builds the escrow's Merkle tree, and lets holders fetch, verify and prove from the published files |

```bash
git clone --recurse-submodules git@github.com:Zilliqa/zil-2-l1.git
(cd contracts && forge test)
(cd relayer && cargo test --locked)
(cd snapshot && cargo test --locked)
(cd app && flutter test)
scripts/rehearse.sh   # needs anvil and a migration list (snapshot/out/snapshot.csv, see snapshot/README.md)
```

## Licence

MIT OR Apache-2.0 (`LICENSE-MIT`, `LICENSE-APACHE`), except the escrow contract and the Groth16 verifier, which are
GPL-3.0 (`LICENSE-GPL-3.0`); their tests (`contracts/test/`) are MIT. Most source files state their licence in an SPDX
header or `license` field; the relayer's `Cargo.toml` and the Flutter app's Dart files do not yet.
