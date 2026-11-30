# DeSpell Contracts

Solidity contracts of [DeSpell](https://github.com/DeSPELL-Admin/despellwallet), the AI app layer for onchain. This repository holds only the `contracts/` tree and `foundry.toml` of the DeSpell app project.

## On GIWA Sepolia

One contract in this repository is deployed on GIWA Sepolia (chain 91342): **DeSpellQuestBoard**, deployed and verified.

- Address: `0x321dB6a8b9eB320c761a8f801FE4757e60f2484A`
- Explorer: [sepolia-explorer.giwa.io](https://sepolia-explorer.giwa.io/address/0x321dB6a8b9eB320c761a8f801FE4757e60f2484A?tab=contract), source fully verified (solc 0.8.28, optimizer 200 runs, cancun). The verified source is identical to `contracts/DeSpellQuestBoard.sol` here.

The other contracts below are on Base and Arbitrum, or not deployed.

Note: the same address on Base Sepolia (84532) holds a different contract, `DeSpellQuestBadge`, a separate testnet deploy (2026-11-12, Sourcify exact match). Two different contracts share one address on different chains. This is not a CREATE2 deployment.

## Contracts

| Contract | What it does | Where it is deployed |
| --- | --- | --- |
| `DeSpellQuestBoard` (`DeSpellQuestBoard.sol`) | Tokenless quest-completion board | GIWA Sepolia (91342), deployed and verified |
| `DeSpellRouter` v1.2 (`DeSpellRouter.sol`) | Immutable router that executes one DeSpell route in a single transaction. It pulls the input token, takes the DeSpell fee, runs a short list of reviewed calls, checks the output against the quoted minimum, and returns leftover balances. | Arbitrum and Base |
| `DeSpellFeeHook` v3 (`DeSpellFeeHook.sol`) | ERC-7579 type-4 hook for Kernel smart accounts. It does not pull funds. It checks that a fee transfer is present in the batch and reverts the whole execution if the paid fee is short. | Arbitrum, Base, Base Sepolia |
| `DeSpellQuestBadge` (`DeSpellQuestBadge.sol`) | Soulbound ERC-1155 quest badge | Base Sepolia (84532) only. Not deployed on GIWA Sepolia or Base mainnet. |
| `DeSpellRouterV13` (`DeSpellRouterV13.sol`) | v1.3 of the router, adding owner-settable default fee rates (including zero) and a fee-level Merkle root | Not deployed |
| `DeSpellTestVault4626` (`DeSpellTestVault4626.sol`) | Fee-free, non-upgradeable ERC-4626 test vault. It is not a yield strategy. | Not deployed |

## Deployed addresses

Only confirmed deployments are listed. CREATE2 deployments use the same address on every chain where they exist.

### DeSpellQuestBoard

`0x321dB6a8b9eB320c761a8f801FE4757e60f2484A`

| Chain | Chain ID | Status |
| --- | --- | --- |
| GIWA Sepolia | 91342 | Deployed and verified ([explorer](https://sepolia-explorer.giwa.io/address/0x321dB6a8b9eB320c761a8f801FE4757e60f2484A?tab=contract)) |

### DeSpellFeeHook v3

`0xeB7D5DF555a47cD3278f00ceEBc433e6e23aF103`

| Chain | Chain ID | Status |
| --- | --- | --- |
| Arbitrum | 42161 | Deployed |
| Base | 8453 | Deployed |
| Base Sepolia | 84532 | Deployed |

Owner (constructor argument, public on-chain and in `contracts/README-fee-hook.md`): `0x31A78ae6547f273AE9a2D405C67E024642E2BCdd`.

Not deployed on Ethereum (1), Optimism (10), Polygon (137), or BNB (56).

### DeSpellRouter v1.2

`0xb893772FF7A4c25d37e55cec40AeD0e2659c32b7`

| Chain | Chain ID | Status |
| --- | --- | --- |
| Arbitrum | 42161 | Deployed |
| Base | 8453 | Deployed (same CREATE2 address) |

### DeSpellQuestBadge

Base Sepolia (84532) only, at the same address as the QuestBoard above (see the note at the top). No Base mainnet address is committed.

### Not deployed

- **DeSpellRouterV13**: implemented and tested, not deployed and not audited.
- **DeSpellTestVault4626**: not deployed on any chain.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). `foundry.toml` at the repository root sets `src = "contracts"`, `test = "contracts/test"`, and remaps `forge-std/` to the vendored copy. Run from the repository root:

```bash
forge build
forge test
```

Compiler settings: solc 0.8.28, optimizer 200 runs, `evmVersion` cancun, metadata bytecode hash `ipfs`. Forge writes to `.forge-out/` and `.forge-cache/` (gitignored). The committed artifacts under `contracts/artifacts/` are produced by the DeSpell app project's Node build scripts, not by `forge`.

## Vendored dependencies

- OpenZeppelin Contracts 5.6.1 (MIT), flattened into `contracts/vendor/openzeppelin-erc4626-v5.6.1.sol` and `contracts/vendor/openzeppelin-quest-badge-v5.6.1.sol`.
- forge-std 1.16.2 (MIT OR Apache-2.0), at `contracts/vendor/forge-std`. See `contracts/vendor/forge-std/PROVENANCE.txt`.

Do not edit vendored files in place.

## Security

These contracts are MIT-licensed and provided as-is. This repository does not include an audit report.

`DeSpellRouter` v1.1 (and later v1.2) closed findings from a 2026-09-11 review of router v1, as described in the contract comments. Router v1.3 is unaudited and not deployed. The fee hook is immutable at a frozen CREATE2 address; changing constructor arguments would change every Kernel account address derived from it.

See `contracts/README-fee-hook.md` for hook policy, deployment, and operational notes.

## License

MIT. Copyright (c) 2026 DeSpell.
