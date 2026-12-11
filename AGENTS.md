# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

ILInsurance is a Uniswap v4 hook that pays liquidity providers back part of their measured impermanent loss when they withdraw, out of a fund filled by a premium taken from every swap. Cover vests with time held and a claim never exceeds the fund. No owner. Unaudited.

- Homepage: https://il-insurance.pages.dev
- Source: https://github.com/nirholas/il-insurance
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/ILInsuranceHook.sol`: the hook. Extends OpenZeppelin's `BaseHookFee` (via `uniswap-hooks`) and `src/base/ForgeMetadata.sol` (on-chain identity).
- `src/interfaces/IHookMetadata.sol`: the on-chain identity interface. `src/libraries/Chains.sol`: PoolManager addresses by chain id. `src/base/ForgePayout.sol` is a family base that this hook no longer uses.
- `test/ILInsuranceHook.t.sol` (11 tests, one fuzzed), `test/ILInsuranceClaims.t.sol` (11 tests pinning partial exits, payout, fund0, vesting and the premium unit), `test/DeployScript.t.sol` (the deploy script's terms reach the constructor), `test/ILInsuranceInvariant.t.sol` (a handler-driven invariant suite: the fund is exactly backed, its ledger closes, the cover book matches what was paid in, every claim matches the documented rule, and every provider can always leave). `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol`: mines the CREATE2 salt and deploys; reads `PREMIUM_BPS`, `COVERAGE_BPS` and `FULL_COVER_AFTER` from the environment (`.env.example`).
- `hook.json`: the manifest `specURI()` points at. `web/`: the static site (`web/src/`, `node web/build.mjs` writes the gitignored `web/dist/`). `docs/`: deploying and integrating notes.
- `lib/`: git submodules (`git clone --recurse-submodules`). Do not edit them.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/il-insurance
cd il-insurance
```

There is no npm install step. `package.json` only has script wrappers.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (tests here ran on Foundry 1.10.1, Solidity 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |
| dry-run deploy | `forge script script/Deploy.s.sol --rpc-url $RPC_URL` (needs `PREMIUM_BPS`, `COVERAGE_BPS`, `FULL_COVER_AFTER`) |

## Rules specific to this repo

- The hook's flags are `afterInitialize | afterAddLiquidity | afterRemoveLiquidity | afterSwap | afterSwapReturnsDelta` (mask `0x1544`). Tests, the deploy script and the README must agree.
- Constructor arguments are the PoolManager, `premiumBps`, `coverageBps` and `fullCoverAfter`: changing the constructor means changing `script/Deploy.s.sol`, `.env.example` and `test/DeployScript.t.sol` together. `premiumBps` is in hundredths of a bip, not basis points.
- A claim is paid from inside the withdrawal, which the `PoolManager` has already unlocked: the hook burns its claim and takes the token directly. Never call `unlock` from a hook callback (it reverts with `AlreadyUnlocked`).
- Fees collected before an exit, the router-as-owner payout and the single-pool binding are behaviours pinned by tests in `test/ILInsuranceClaims.t.sol`. If you change them, change the README, `hook.json` and the site in the same commit.
- Never write "deployed" or "production": `hook.json` lists no deployments and the hook is unaudited.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/il-insurance/issues
- Questions and ideas: https://github.com/nirholas/il-insurance/discussions
- Security issues: report privately at https://github.com/nirholas/il-insurance/security/advisories/new, never in a public issue.
