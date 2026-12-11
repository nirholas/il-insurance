# ILInsurance

ILInsurance is a Uniswap v4 hook that pays a liquidity provider back part of their measured divergence loss when they withdraw, out of a fund that a slice of every swap in the pool fills. The loss is measured, not modelled: the hook records what a position put in and compares it with what came out, both valued at the pool's current price. Cover vests with time held, and a claim can never exceed what the fund holds. No owner. Unaudited.

- **Site:** https://il-insurance.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/ILInsuranceHook.sol`](src/hooks/ILInsuranceHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Premium | A hook fee of `premiumBps` hundredths of a bip (5000 = 0.5%, at most 100000 = 10%) of each swap's output, taken as ERC-6909 claims and booked to `fund0` or `fund1`. The swapper receives the output minus the premium. It is on top of the pool's own LP fee, which stays static. |
| Claim | When liquidity is removed: `(held value - position value) * coverageBps / 10000 * vested / 10000`, capped at `fund1`. Both values are in currency1 at the pool's spot price. Paid in currency1 tokens. |
| Callbacks | `afterInitialize`, `afterAddLiquidity`, `afterRemoveLiquidity`, `afterSwap`, `afterSwapReturnsDelta` (5 of 14). Mask `0x1544`. |
| Fee type | Static LP fee from the pool key, plus the hook fee above. |
| Where the funds sit | In the hook, as ERC-6909 claims on the `PoolManager`, counted by `fund0` and `fund1`. The only way out is a claim: the base contract's fee-sweep function is overridden to do nothing. |
| Pools served | One: the first pool initialized with the hook. A second `initialize` is rejected (`WrongPool()`). |
| Admin | None. No owner, pause, upgrade path or way to withdraw the fund. |

## How it works

Impermanent loss is the reason most people who try providing liquidity once do not do it twice. A provider who deposits into a pair that then moves has less than they would have had by holding, and the fees they earned may or may not have covered it. Existing cover comes from outside the pool: a protocol treasury, or an options market for the pair. This hook makes the pool underwrite itself.

Every swap pays a premium of `premiumBps` hundredths of a bip, taken from the swap's output and kept by the hook as ERC-6909 claims. `FundGrew` is emitted whenever the fund grows. `fund0` and `fund1` count what has been banked in each currency, and the traders pay for the cover through a slightly worse price.

When a provider adds liquidity, the hook records what actually went in, per position, along with the liquidity held and the time the position was opened. When liquidity is removed, it takes what actually came out and compares the two at the pool's current price: `heldValue = deposited0 * price + deposited1` against `positionValue = out0 * price + out1`, with `price` the pool's spot price of currency0 in currency1. If the position is worth less than the deposit would have been, the loss is the difference. A partial withdrawal is compared against the share of the deposit that the removed liquidity accounts for, not the whole deposit.

The claim is `loss * coverageBps / 10000`, scaled by how much of the cover has vested, and never more than `fund1`. Vesting is linear: a position held for `held` seconds is `held / fullCoverAfter` vested, reaching 100% at `fullCoverAfter` (a `fullCoverAfter` of zero means fully vested from the start). A position that has just arrived is covered for nothing. The claim is paid out as real currency1 tokens inside the withdrawal that earned it, and `LossMeasured` is emitted for every withdrawal whether or not it paid.

There is no closed-form impermanent loss formula in the contract. A v4 position is a range that may have been crossed repeatedly, so what went in and what came out are taken as the facts and the difference at one price as the loss.

## Prior art

Bancor v2.1 and v3 underwrote impermanent loss from protocol reserves and suspended it when they could not. Thorchain does the same with a vesting schedule this borrows from. Options-based cover exists where an options market for the pair does. Funding the cover from the pool's own trading flow, inside the pool, with a fund that can only pay what it holds, is the contribution here.

## Where it does not help

The fund is finite and claims are paid first-come. A pool that suffers a large correlated move after a quiet period pays early withdrawers in full and later ones partially or not at all. It is a fund, not the guarantee the word insurance implies. If `fund1` is empty, a claim is zero.

Cover is valued at the pool's spot price at the moment of withdrawal, so a provider withdrawing into a spike is measured against that spike, and a swap earlier in the same transaction can move that price. Only currency1 is ever paid out: premium taken in currency0 is booked to `fund0`, and nothing pays it out. Fees a provider collected in an earlier call (a zero-liquidity modification collects every fee a position has earned) are not counted against the loss measured at a later withdrawal, which makes the later claim larger. Liquidity added to an existing position vests from the age of its first deposit. Tests pin the `fund0`, fee, vesting and payout-address behaviours.

## Using it

Three terms are constructor arguments and cannot change afterwards. The hook binds to the first pool that initializes with it, and the pool's LP fee is whatever its key says.

```solidity
// Deployed to an address carrying the 0x1544 flag bits (see Deploy below).
ILInsuranceHook hook = new ILInsuranceHook{salt: salt}(
    poolManager,
    5_000,        // premiumBps: 0.5% of each swap's output funds the cover (hundredths of a bip)
    8_000,        // coverageBps: pay 80% of a measured loss
    30 days       // fullCoverAfter: cover is fully vested after 30 days
);

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});
poolManager.initialize(key, startingSqrtPriceX96);

// Add and remove liquidity as usual. Nothing needs claiming: a withdrawal that measures a loss pays it.
// What a position would be paid if it withdrew these amounts right now:
bytes32 position = hook.positionKey(owner, tickLower, tickUpper, salt);
(uint256 claim, uint256 heldValue, uint256 positionValue) = hook.quoteClaim(position, out0, out1);
```

`owner` in `positionKey` is the address that calls `modifyLiquidity` on the `PoolManager`, which is normally a router, not the provider behind it.

### Parameters

| Parameter | Type | Units | Limits |
| --- | --- | --- | --- |
| `premiumBps` (constructor) | `uint24` | hundredths of a bip (`5000` = 0.5%), despite the name | At most `100000` (10%), else `PremiumTooLarge()`. |
| `coverageBps` (constructor) | `uint32` | basis points (`8000` = 80%) | At most `10000`, else `CoverageTooLarge()`. |
| `fullCoverAfter` (constructor) | `uint32` | seconds | `0` means fully vested from the first second. |

## What it does not do

- It does not guarantee cover. A claim is capped at `fund1`, and early withdrawers drain it first.
- It does not pay currency0. `fund0` grows with premium taken in currency0 and no function spends it.
- It does not know the provider. A position belongs to the address that called `modifyLiquidity`, normally a router, and the claim is paid to that address. A router that does not hand on tokens it was not expecting leaves the claim stranded at the router, and two providers using the same router with the same range and salt share one record.
- It does not count fees collected in earlier calls against the loss. Only the fees collected in the withdrawal itself are in `out`. Collecting first with a zero-liquidity modification therefore raises the claim.
- It does not restart the vesting clock when liquidity is added to an open position. The clock restarts only after a position's liquidity has gone to zero.
- It does not defend against a moved price. The loss is measured at the pool's spot price at the moment of withdrawal.
- It does not serve a second pool. Whoever initializes first, with any key, binds the hook.
- It does not take a fee for the deployer or let anyone pull the fund out.
- It does not change the pool's LP fee. The premium is a separate hook fee on the swap's output.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `CoverageTooLarge()` | Coverage above 100% would pay a provider more than they lost. |
| `HookFeeTooLarge()` | Fee is higher than the maximum allowed fee. |
| `PremiumTooLarge()` | The premium must leave the swap worth doing. |
| `WrongPool()` | This hook serves one pool, bound at its first initialization. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 5 of the fourteen:

- `afterInitialize`
- `afterAddLiquidity`
- `afterRemoveLiquidity`
- `afterSwap`
- `afterSwapReturnsDelta`

Mask: `0x1544`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # ILInsurance
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # risk, impermanent-loss, lp-economics, insurance, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/il-insurance
cd il-insurance
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PREMIUM_BPS`, `COVERAGE_BPS` and `FULL_COVER_AFTER` (the pool's terms, fixed at deployment), `PRIVATE_KEY` in the environment (copy `.env.example`) and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** It extends OpenZeppelin's `BaseHookFee` hook base and is tested against a real `PoolManager` (23 Foundry tests, one of them fuzzed, and an invariant suite in `test/ILInsuranceInvariant.t.sol` that checks every claim, premium and fund balance against a model through random deposits, exits, swaps and time). No third party has reviewed it. Read "where it does not help" and "what it does not do" above before putting money behind it. Not affiliated with Uniswap Labs.

## FAQ

### What is ILInsurance?

A Uniswap v4 hook that pays liquidity providers back part of their impermanent loss when they withdraw. A premium taken from every swap fills a fund held by the hook, and a withdrawal that is worth less than the deposit would have been is paid a share of the difference from that fund.

### How is the cover paid for?

By the traders. The hook takes `premiumBps` hundredths of a bip of each swap's output as a hook fee (5000 is 0.5%) and keeps it as ERC-6909 claims. The swapper receives the output minus the premium, and the pool's LP fee is separate and unchanged. `fund0` and `fund1` count what has been banked, in each currency.

### How is a claim calculated?

At withdrawal the hook values the deposit it recorded (`deposited0 * price + deposited1`) and what came out (`out0 * price + out1`) at the pool's current price, in currency1. If the position is worth less, the claim is `loss * coverageBps / 10000`, multiplied by the vested share, and capped at `fund1`. For example, with `coverageBps` 8000, a deposit that would be worth 100 if held and a withdrawal worth 90 is a loss of 10 and a claim of 8 if fully vested, 4 if half vested, subject to the fund holding that much. `quoteClaim` returns the same numbers without withdrawing.

### What is vesting, and how long do I have to wait?

Cover vests linearly from the moment a position is opened to `fullCoverAfter` seconds later. A position withdrawn after half the term is covered for half of what it would be. A position that has just arrived is covered for nothing. The clock is set by the first deposit and only restarts after the position's liquidity has gone to zero.

### What happens if the fund is empty or too small?

The claim is cut to what `fund1` holds, down to zero, and the withdrawal itself still succeeds. Claims are paid in the order withdrawals happen, so a pool that suffers a large move after a quiet period pays the first withdrawers in full and later ones less.

### Who receives the payout?

The address that called `modifyLiquidity` on the `PoolManager`, which is normally a router rather than the provider. The hook pays currency1 tokens straight to it inside the withdrawal. A test pins this, and a router that does not forward unexpected tokens will keep the claim.

### Do fees count against the loss?

Only the fees collected in the withdrawal itself do, because they are part of what came out. A zero-liquidity modification collects a position's accrued fees without being measured, so doing that first and withdrawing afterwards sees principal only and claims more. A test (`test_feesCollectedBeforeTheExitDoNotOffsetTheLoss`) pins this.

### Can one deployment serve several pools?

No. The hook binds to the first pool that initializes with it and rejects any later one (`WrongPool()`). Anyone can initialize first, so initialize the intended pool straight after deploying.

### Is it audited, deployed, and how do I deploy it?

It is unaudited and nothing here is a deployment: `hook.json` lists no deployed addresses. Set `PREMIUM_BPS`, `COVERAGE_BPS`, `FULL_COVER_AFTER` and `PRIVATE_KEY` (see `.env.example`), then run `forge script script/Deploy.s.sol --rpc-url $RPC_URL` for a dry run and add `--broadcast --verify` to send it. The script finds the `PoolManager` from the chain id (`src/libraries/Chains.sol`) and mines the CREATE2 salt, and `test/DeployScript.t.sol` checks that the terms reach the constructor.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/il-insurance/issues) or [start a discussion](https://github.com/nirholas/il-insurance/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
