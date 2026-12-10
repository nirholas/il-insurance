# Integrating ILInsurance

## From Solidity

```solidity
import {ILInsuranceHook} from "il-insurance/src/hooks/ILInsuranceHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

// Deployed to an address carrying the 0x1544 flag bits (see deploying.md). The three terms are fixed here.
ILInsuranceHook hook = new ILInsuranceHook{salt: salt}(
    poolManager,
    5_000,    // premiumBps: hundredths of a bip, so 0.5% of each swap's output funds the cover
    8_000,    // coverageBps: basis points, so 80% of a measured loss
    30 days   // fullCoverAfter: seconds until cover is fully vested
);

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

poolManager.initialize(key, startingSqrtPriceX96);

// What a position would be paid if it withdrew these amounts right now.
bytes32 position = hook.positionKey(owner, tickLower, tickUpper, salt);
(uint256 claim, uint256 heldValue, uint256 positionValue) = hook.quoteClaim(position, out0, out1);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("il-insurance");
const address = hookAddress("il-insurance", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "ILInsurance"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **The hook serves the first pool that initializes with it.** Any later `initialize` is rejected with `WrongPool()`, and anyone can initialize first, so initialize the pool you intend straight after deploying.
- **Positions belong to whoever called `modifyLiquidity`.** That is normally a router, and `positionKey(owner, ...)` takes that address. The claim is paid to it, in currency1, inside the withdrawal. A router that does not forward tokens it was not expecting keeps it.
- **`premiumBps` is in hundredths of a bip.** `5000` is 0.5%, not 50%. The cap is `100000` (10%).
- **Claims are only ever paid in currency1.** Premium taken in currency0 sits in `fund0` and nothing spends it.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://il-insurance.pages.dev.
