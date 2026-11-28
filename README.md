# DeSpell Wallet Contracts

Solidity contracts used by [DeSpell Wallet](https://github.com/DeSPELL-Admin/despellwallet). This repository holds only the `contracts/` tree and `foundry.toml` from that project.

## Contracts

- **DeSpellRouter** (`DeSpellRouter.sol`) — immutable router that executes one DeSpell route in a single transaction (v1.2). It pulls the input token, takes the DeSpell fee, runs a short list of reviewed calls, checks the output against the quoted minimum, and returns leftover balances.
- **DeSpellRouterV13** (`DeSpellRouterV13.sol`) — v1.3 of the same router, adding owner-settable default fee rates (including zero) and a fee-level Merkle root. Not deployed.
- **DeSpellFeeHook** (`DeSpellFeeHook.sol`) — ERC-7579 type-4 hook for Kernel smart accounts. It does not pull funds. It checks that a fee transfer is present in the batch and reverts the whole execution if the paid fee is short.
- **DeSpellQuestBoard** (`DeSpellQuestBoard.sol`) — tokenless quest-completion board, intended for a single deploy on GIWA Sepolia (chain 91342).
- **DeSpellQuestBadge** (`DeSpellQuestBadge.sol`) — soulbound ERC-1155 quest badge, intended for a single deploy on Base (chain 8453).
- **DeSpellTestVault4626** (`DeSpellTestVault4626.sol`) — fee-free, non-upgradeable ERC-4626 vault used to prove the testnet yield pipeline. It is not a yield strategy.

## Deployed addresses

Only addresses that appear as confirmed deployments in the DeSpell Wallet source and docs are listed. Paths given as sources (`lib/…`, `docs/…`, `tests/…`) refer to the DeSpell Wallet repository, not this one. CREATE2 deployments use the same address on every chain where they exist.

### DeSpellFeeHook v3

`0xeB7D5DF555a47cD3278f00ceEBc433e6e23aF103`

| Chain | Chain ID | Status |
| --- | --- | --- |
| Arbitrum | 42161 | Deployed |
| Base | 8453 | Deployed |
| Base Sepolia | 84532 | Deployed |

Sources: `lib/account/frozen-config.ts` (`FROZEN_FEE_HOOK_ADDRESS`); `docs/reference/ENGINEERING.md` (operational on Arbitrum and Base; 2026-09-27 read-only verify observed code on Base Sepolia); `docs/reports/pins-handoff.md`; `contracts/README-fee-hook.md`.

Owner (constructor argument, already public on-chain and in `contracts/README-fee-hook.md`): `0x31A78ae6547f273AE9a2D405C67E024642E2BCdd`.

Not yet deployed on Ethereum (1), Optimism (10), Polygon (137), or BNB (56), per `lib/account/frozen-config.ts` and `docs/reference/ENGINEERING.md`.

### DeSpellRouter v1.2

`0xb893772FF7A4c25d37e55cec40AeD0e2659c32b7`

| Chain | Chain ID | Status |
| --- | --- | --- |
| Arbitrum | 42161 | Deployed |
| Base | 8453 | Deployed (same CREATE2 address) |

Sources: `docs/reference/ENGINEERING.md` (the contract is on Arbitrum and Base at this address); `docs/reports/pins-handoff.md` (A2, A5, A6).

### DeSpellQuestBoard

`0x321dB6a8b9eB320c761a8f801FE4757e60f2484A`

| Chain | Chain ID | Status |
| --- | --- | --- |
| GIWA Sepolia | 91342 | Deployed, source fully verified ([explorer](https://sepolia-explorer.giwa.io/address/0x321dB6a8b9eB320c761a8f801FE4757e60f2484A?tab=contract)) |

Sources: `DES-490`; `tests/fixtures/des-525-giwa-contracts.json` (contract name `DeSpellQuestBoard`, chain 91342, verification `full_exact`, compiler v0.8.28).

Note: the same address on Base Sepolia (84532) holds a separate testnet deploy of `DeSpellQuestBadge` (2026-11-12, Sourcify exact match, per `docs/reference/ENGINEERING.md`). These are two different contracts at the same address on different chains, not a CREATE2 deployment.

### Omitted (no committed on-chain address)

- **DeSpellRouter v1.3** (`DeSpellRouterV13`) — implemented and tested, but not deployed and not audited (`docs/reports/pins-handoff.md` V13; `docs/reference/ENGINEERING.md`).
- **DeSpellQuestBadge** (Base mainnet) — target chain is Base (8453). The mainnet address is supplied at runtime via `QUEST_BADGE_CONTRACT` and is not committed. Base deployment remains a human task (`DES-352`).
- **DeSpellTestVault4626** — intended for Base Sepolia (84532). The founder deploy-and-catalog step (`DEFI-04` / manual E2E item 172) has no address in the catalog or docs.

## Build and test

Requires [Foundry](https://book.getfoundry.sh/). `foundry.toml` at the repository root sets `src = "contracts"`, `test = "contracts/test"`, and remaps `forge-std/` to the vendored copy. Run from the repository root:

```bash
forge build
forge test
```

`forge test` should report 327 passing tests.

Compiler settings match the wallet repo: solc 0.8.28, optimizer 200 runs, `evmVersion` cancun, metadata bytecode hash `ipfs`. Forge writes to `.forge-out/` and `.forge-cache/` (gitignored). The committed artifacts under `contracts/artifacts/` are produced by the wallet repo's Node build scripts, not by `forge`.

## Vendored dependencies

- OpenZeppelin Contracts 5.6.1 (MIT), flattened into `contracts/vendor/openzeppelin-erc4626-v5.6.1.sol` and `contracts/vendor/openzeppelin-quest-badge-v5.6.1.sol`.
- forge-std 1.16.2 (MIT OR Apache-2.0), at `contracts/vendor/forge-std`. See `contracts/vendor/forge-std/PROVENANCE.txt`.

Do not edit vendored files in place.

## Security

These contracts are MIT-licensed and provided as-is. This repository does not include an audit report.

`DeSpellRouter` v1.1 (and later v1.2) closed findings from a 2026-09-11 review of router v1, as described in the contract comments. Router v1.3 is unaudited and undeployed. The fee hook is immutable at a frozen CREATE2 address; changing constructor arguments would change every Kernel account address derived from it.

See `contracts/README-fee-hook.md` for hook policy, deployment, and operational notes.

## License

MIT. Copyright (c) 2026 DeSpell.
