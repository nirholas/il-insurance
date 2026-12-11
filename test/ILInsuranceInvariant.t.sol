// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTestNoChecks} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTestNoChecks.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ILInsuranceHook} from "src/hooks/ILInsuranceHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/**
 * @title ILInsuranceHandler
 * @notice Drives one insured pool through random deposits, top-ups, partial and full exits, re-entries, swaps in both
 * directions and both modes, and the passage of time, and keeps its own record of every position and every premium.
 *
 * @dev Positions belong to three routers, because a position belongs to whoever called `modifyLiquidity` and the claim
 * is paid to that address. The handler pays every deposit and receives every withdrawal, so a router's token balance
 * moves only when the hook pays it a claim. That separation is what lets the handler observe each claim directly
 * instead of reading it back from the hook. They are v4-core's unchecked routers, because the checked one refuses a
 * top-up whose collected fees outweigh one side's principal, which is that router's rule and not the hook's.
 *
 * The record of each position is built from what the handler actually paid in and took out, never from the hook's own
 * storage, and each exit's claim is predicted from that record with the rule the hook documents: the removed share of
 * the deposit valued at spot, less what came out valued at spot, times coverage, times the vested fraction, capped at
 * the fund.
 */
contract ILInsuranceHandler is CommonBase, StdCheats, StdUtils {
    using StateLibrary for IPoolManager;

    uint256 internal constant BPS = 10_000;

    struct Position {
        uint8 router;
        int24 lower;
        int24 upper;
        bytes32 salt;
        uint128 liquidity;
        uint128 deposited0;
        uint128 deposited1;
        uint64 openedAt;
    }

    /// @dev What one exit is measured against, gathered before the call so the prediction cannot see its result.
    struct Exit {
        uint256 index;
        uint128 removed;
        uint256 priceX96;
        uint256 fundBefore;
        uint256 handler0;
        uint256 handler1;
        uint256 router1;
    }

    ILInsuranceHook public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable swapRouter;
    IERC20 public immutable token0;
    IERC20 public immutable token1;
    PoolKey internal poolKey;
    PoolId public immutable poolId;

    PoolModifyLiquidityTestNoChecks[3] public routers;

    /// @notice Every position the handler ever opened, closed ones included with zero liquidity.
    Position[] internal positions;

    uint256 public premiums0;
    uint256 public premiums1;
    uint256 public claimsPaid;

    /// @notice Violations, each recorded the moment the hook disagreed with the model.
    bool public depositRefused;
    bool public withdrawalRefused;
    bool public claimWrong;
    bool public claimExceededLoss;
    bool public premiumWrong;
    bool public premiumInBothCurrencies;

    /// @notice Coverage, so a run that never reached a path fails loudly instead of passing vacuously.
    uint256 public calls;
    uint256 public deposits;
    uint256 public topUps;
    uint256 public reentries;
    uint256 public partialExits;
    uint256 public fullExits;
    uint256 public exitsWithoutLoss;
    uint256 public claims;
    uint256 public partlyVestedClaims;
    uint256 public claimsCappedByTheFund;
    uint256 public swapsExactIn;
    uint256 public swapsExactOut;

    constructor(ILInsuranceHook hook_, IPoolManager manager_, PoolSwapTest swapRouter_, PoolKey memory key_) {
        hook = hook_;
        manager = manager_;
        swapRouter = swapRouter_;
        poolKey = key_;
        poolId = key_.toId();
        token0 = IERC20(Currency.unwrap(key_.currency0));
        token1 = IERC20(Currency.unwrap(key_.currency1));

        deal(address(token0), address(this), 1e36);
        deal(address(token1), address(this), 1e36);
        token0.approve(address(swapRouter_), type(uint256).max);
        token1.approve(address(swapRouter_), type(uint256).max);
        for (uint256 i = 0; i < 3; i++) {
            routers[i] = new PoolModifyLiquidityTestNoChecks(manager_);
            token0.approve(address(routers[i]), type(uint256).max);
            token1.approve(address(routers[i]), type(uint256).max);
        }
    }

    modifier counted() {
        calls++;
        _;
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    function positionAt(uint256 i) external view returns (Position memory) {
        return positions[i];
    }

    function keyOf(uint256 i) public view returns (bytes32) {
        Position memory pos = positions[i];
        return hook.positionKey(address(routers[pos.router]), pos.lower, pos.upper, pos.salt);
    }

    // --- providing ------------------------------------------------------------

    function deposit(uint256 routerSeed, int256 lowerSeed, uint256 spanSeed, uint256 liquiditySeed) external counted {
        _open(routerSeed, lowerSeed, spanSeed, liquiditySeed);
    }

    /**
     * @dev The short-lived provider: opens a position, a trade moves the price through it, and they leave in full before
     * their cover has vested, so the claim is cut by the vesting schedule and, when the fund is thin, by the fund.
     */
    function moveAndLeaveEarly(uint256 positionSeed, bool zeroForOne, uint256 amountSeed, uint256 waitSeed)
        external
        counted
    {
        // Centred on the price, so the trade moves it through the position and the position loses to it.
        (, int24 tick,,) = manager.getSlot0(poolId);
        int24 halfSpan = int24(int256(bound(positionSeed >> 8, 1, 25))) * 60;
        int24 floor = (tick < 0 ? tick - 59 : tick) / 60 * 60;
        if (!_openAt(positionSeed, floor - halfSpan + 60, floor + halfSpan + 60, positionSeed >> 16)) return;
        uint256 i = positions.length - 1;
        _swap(zeroForOne, true, bound(amountSeed, 1e17, 5e18));
        vm.warp(block.timestamp + bound(waitSeed, 1 hours, hook.fullCoverAfter() - 1));
        _exit(i, positions[i].liquidity);
    }

    /**
     * @dev The provider far bigger than the fund: a concentrated position the size of a whale's, a trade that runs the
     * price right through it, cover left to vest in full, then a full exit. The loss it claims dwarfs the premiums the
     * fund has gathered, so the claim is cut to what the fund holds. The trade's unspecified side is always currency1,
     * so its own premium lands in `fund1` and the fund is never empty when the claim arrives. The price is then taken
     * back to where it started, so the rest of the run keeps trading across the band.
     */
    function whaleRidesAMoveAndLeaves(uint256 positionSeed, bool zeroForOne, uint256 amountSeed) external counted {
        (uint160 startPrice, int24 tick,,) = manager.getSlot0(poolId);
        int24 halfSpan = int24(int256(bound(positionSeed >> 8, 1, 3))) * 60;
        int24 floor = (tick < 0 ? tick - 59 : tick) / 60 * 60;
        positions.push(
            Position({
                router: uint8(positionSeed % 3),
                lower: floor - halfSpan + 60,
                upper: floor + halfSpan + 60,
                salt: bytes32(positions.length + 1),
                liquidity: 0,
                deposited0: 0,
                deposited1: 0,
                openedAt: 0
            })
        );
        uint256 i = positions.length - 1;
        if (!_add(i, uint128(bound(positionSeed >> 16, 1e21, 1e22)))) return;
        deposits++;
        _swap(zeroForOne, zeroForOne, bound(amountSeed, 3e20, 6e20));
        vm.warp(block.timestamp + hook.fullCoverAfter());
        _exit(i, positions[i].liquidity);
        _swapTo(!zeroForOne, true, 1e30, startPrice);
    }

    function _open(uint256 routerSeed, int256 lowerSeed, uint256 spanSeed, uint256 liquiditySeed)
        internal
        returns (bool opened)
    {
        int24 lower = int24(bound(lowerSeed, -50, 49)) * 60;
        return _openAt(routerSeed, lower, lower + int24(int256(bound(spanSeed, 1, 50))) * 60, liquiditySeed);
    }

    function _openAt(uint256 routerSeed, int24 lower, int24 upper, uint256 liquiditySeed)
        internal
        returns (bool opened)
    {
        positions.push(
            Position({
                router: uint8(routerSeed % 3),
                lower: lower,
                upper: upper,
                salt: bytes32(positions.length + 1),
                liquidity: 0,
                deposited0: 0,
                deposited1: 0,
                openedAt: 0
            })
        );
        opened = _add(positions.length - 1, uint128(bound(liquiditySeed, 1e16, 1e20)));
        if (opened) deposits++;
    }

    /// @dev More liquidity into a position that is still open. The whole position keeps the age of its first deposit.
    function topUp(uint256 indexSeed, uint256 liquiditySeed) external counted {
        (bool found, uint256 i) = _pick(indexSeed, true);
        if (!found) return;
        // Anything from a sliver, where the fees collected on the way in can outweigh one side's principal, to triple,
        // or to twice the sliver for a position a partial exit left smaller than that.
        uint256 most = uint256(positions[i].liquidity) * 3;
        uint128 amount = uint128(bound(liquiditySeed, 1e15, most > 2e15 ? most : 2e15));
        if (_add(i, amount)) topUps++;
    }

    /// @dev The same position key opened again after a full exit, which must start its vesting clock afresh.
    function reenter(uint256 indexSeed, uint256 liquiditySeed) external counted {
        (bool found, uint256 i) = _pick(indexSeed, false);
        if (!found) return;
        if (_add(i, uint128(bound(liquiditySeed, 1e16, 1e20)))) reentries++;
    }

    function _add(uint256 i, uint128 amount) internal returns (bool) {
        Position storage pos = positions[i];
        uint256 before0 = token0.balanceOf(address(this));
        uint256 before1 = token1.balanceOf(address(this));

        try routers[pos.router].modifyLiquidity(
            poolKey, ModifyLiquidityParams(pos.lower, pos.upper, int256(uint256(amount)), pos.salt), ""
        ) {
            if (pos.liquidity == 0) pos.openedAt = uint64(block.timestamp);
            pos.liquidity += amount;
            // What the handler paid in is the deposit. Fees collected on a top-up can outweigh one side's principal,
            // in which case the handler was paid on that side and nothing is deposited there.
            uint256 after0 = token0.balanceOf(address(this));
            uint256 after1 = token1.balanceOf(address(this));
            if (after0 < before0) pos.deposited0 += uint128(before0 - after0);
            if (after1 < before1) pos.deposited1 += uint128(before1 - after1);
            return true;
        } catch {
            depositRefused = true;
            return false;
        }
    }

    // --- leaving ------------------------------------------------------------

    function exit(uint256 indexSeed, uint256 fractionSeed) external counted {
        (bool found, uint256 i) = _pick(indexSeed, true);
        if (!found) return;
        uint128 held = positions[i].liquidity;
        // A third of exits take everything; the rest take between one and ninety-nine percent.
        uint128 removed =
            fractionSeed % 3 == 0 ? held : uint128(FullMath.mulDiv(held, bound(fractionSeed, 100, 9_900), BPS));
        if (removed < 1e15) removed = held;
        _exit(i, removed);
    }

    function _exit(uint256 i, uint128 removed) internal {
        Position memory pos = positions[i];
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        Exit memory e = Exit({
            index: i,
            removed: removed,
            priceX96: FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1 << 96),
            fundBefore: hook.fund1(),
            handler0: token0.balanceOf(address(this)),
            handler1: token1.balanceOf(address(this)),
            router1: token1.balanceOf(address(routers[pos.router]))
        });

        try routers[pos.router].modifyLiquidity(
            poolKey, ModifyLiquidityParams(pos.lower, pos.upper, -int256(uint256(removed)), pos.salt), ""
        ) {
            _checkExit(e);
        } catch {
            withdrawalRefused = true;
        }
    }

    function _checkExit(Exit memory e) internal {
        Position storage pos = positions[e.index];
        uint256 out0 = token0.balanceOf(address(this)) - e.handler0;
        uint256 out1 = token1.balanceOf(address(this)) - e.handler1;
        uint256 paid = token1.balanceOf(address(routers[pos.router])) - e.router1;

        bool full = e.removed >= pos.liquidity;
        uint256 share0 = full ? pos.deposited0 : FullMath.mulDiv(pos.deposited0, e.removed, pos.liquidity);
        uint256 share1 = full ? pos.deposited1 : FullMath.mulDiv(pos.deposited1, e.removed, pos.liquidity);
        uint256 heldValue = FullMath.mulDiv(share0, e.priceX96, 1 << 96) + share1;
        uint256 positionValue = FullMath.mulDiv(out0, e.priceX96, 1 << 96) + out1;

        uint256 expected;
        if (positionValue < heldValue) {
            uint256 loss = heldValue - positionValue;
            uint256 age = block.timestamp - pos.openedAt;
            uint256 vested = age >= hook.fullCoverAfter() ? BPS : age * BPS / hook.fullCoverAfter();
            expected = (loss * hook.coverageBps() / BPS) * vested / BPS;
            if (expected > e.fundBefore) {
                expected = e.fundBefore;
                if (expected > 0) claimsCappedByTheFund++;
            }
            if (paid > loss) claimExceededLoss = true;
            if (expected > 0 && vested < BPS) partlyVestedClaims++;
        } else {
            exitsWithoutLoss++;
        }

        if (paid != expected) claimWrong = true;
        if (hook.fund1() != e.fundBefore - paid) claimWrong = true;
        if (paid > 0) claims++;
        claimsPaid += paid;

        if (full) {
            pos.liquidity = 0;
            pos.deposited0 = 0;
            pos.deposited1 = 0;
            pos.openedAt = 0;
            fullExits++;
        } else {
            pos.deposited0 -= uint128(share0);
            pos.deposited1 -= uint128(share1);
            pos.liquidity -= e.removed;
            partialExits++;
        }
    }

    // --- trading ------------------------------------------------------------

    function swap(bool zeroForOne, bool exactIn, uint256 amountSeed) external counted {
        _swap(zeroForOne, exactIn, bound(amountSeed, 1e15, 5e18));
    }

    function _swap(bool zeroForOne, bool exactIn, uint256 amount) internal {
        // A price limit keeps the pool inside the band the positions cover, so a swap never runs the pool dry.
        _swapTo(zeroForOne, exactIn, amount, TickMath.getSqrtPriceAtTick(zeroForOne ? int24(-4800) : int24(4800)));
    }

    function _swapTo(bool zeroForOne, bool exactIn, uint256 amount, uint160 limit) internal {
        (uint160 price,,,) = manager.getSlot0(poolId);
        if (zeroForOne ? limit >= price : limit <= price) return;
        uint256 fund0Before = hook.fund0();
        uint256 fund1Before = hook.fund1();
        try swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactIn ? -int256(amount) : int256(amount),
                sqrtPriceLimitX96: limit
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) returns (
            BalanceDelta delta
        ) {
            _checkPremium(zeroForOne, exactIn, delta, hook.fund0() - fund0Before, hook.fund1() - fund1Before);
        } catch {}
    }

    /**
     * @dev The premium is `premiumBps` hundredths of a bip of the swap's unspecified side, rounded down, taken in that
     * currency and only that one. The router reports what the swapper actually paid or received, which is the
     * unspecified amount after the premium: less received on an exact input, more paid on an exact output.
     */
    function _checkPremium(bool zeroForOne, bool exactIn, BalanceDelta delta, uint256 gained0, uint256 gained1)
        internal
    {
        bool unspecifiedIsOne = exactIn == zeroForOne;
        int128 unspecified = unspecifiedIsOne ? delta.amount1() : delta.amount0();
        uint256 seen = uint256(uint128(unspecified < 0 ? -unspecified : unspecified));
        uint256 fee = unspecifiedIsOne ? gained1 : gained0;
        if ((unspecifiedIsOne ? gained0 : gained1) != 0) premiumInBothCurrencies = true;

        uint256 before = exactIn ? seen + fee : seen - fee;
        if (fee != FullMath.mulDiv(before, hook.premiumBps(), 1e6)) premiumWrong = true;

        premiums0 += gained0;
        premiums1 += gained1;
        if (exactIn) swapsExactIn++;
        else swapsExactOut++;
    }

    function warp(uint256 secondsSeed) external counted {
        // Mostly steps shorter than the vesting period, so claims land part-vested, with the odd long one so they vest.
        uint256 step =
            secondsSeed % 8 == 0 ? bound(secondsSeed, 1 days, 12 days) : bound(secondsSeed, 1 minutes, 6 hours);
        vm.warp(block.timestamp + step);
    }

    /// @dev A random open position when `open`, otherwise a random closed one. Scans from a random start.
    function _pick(uint256 seed, bool open) internal view returns (bool found, uint256 index) {
        uint256 n = positions.length;
        if (n == 0) return (false, 0);
        uint256 start = seed % n;
        for (uint256 k = 0; k < n; k++) {
            uint256 i = (start + k) % n;
            if ((positions[i].liquidity > 0) == open) return (true, i);
        }
        return (false, 0);
    }

    /// @notice Used by the liveness check: take every open position out in full.
    function exitEverything() external {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].liquidity > 0) _exit(i, positions[i].liquidity);
        }
    }
}

/**
 * @title ILInsuranceInvariantTest
 * @notice Invariants for ILInsuranceHook.
 *
 * 1. The fund is exactly backed: `fund0` and `fund1` are the ERC-6909 claims the hook holds, and the hook holds no
 *    loose tokens.
 * 2. The fund's ledger closes: `fund0` is every currency0 premium ever taken, `fund1` is every currency1 premium less
 *    every claim, `paidOut1` is every claim, and every claim reached the router that held the position, in currency1.
 * 3. The cover book matches a record built from what was actually paid in and taken out: deposit, liquidity and the age
 *    a position vests from, with every fully exited position cleared.
 * 4. The rules hold on every call: each premium is the configured slice of the unspecified side and nothing else, each
 *    claim is exactly the documented measure capped at the fund and never more than the loss, and no deposit or
 *    withdrawal is ever refused.
 * 5. Every provider can always leave: at the end of every run, on a snapshot, every open position exits in full, the
 *    cover book empties and the fund still balances.
 *
 * forge-config: default.invariant.depth = 500
 */
contract ILInsuranceInvariantTest is ForgeTest {
    using StateLibrary for IPoolManager;

    ILInsuranceHook internal hook;
    ILInsuranceHandler internal handler;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);

        hook = ILInsuranceHook(
            deployHookToNamespace(
                "src/hooks/ILInsuranceHook.sol:ILInsuranceHook",
                FLAGS,
                abi.encode(address(manager), uint24(50), uint32(8_000), uint32(7 days)),
                0x5A5A
            )
        );
        poolKey = PoolKey(currency0, currency1, 500, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // A standing position over the whole band the swaps are limited to, owned by the test, so the pool always has
        // depth and the handler's positions are what come and go around it.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-6000, 6000, 1e19, bytes32("anchor")), ZERO_BYTES
        );

        handler = new ILInsuranceHandler(hook, manager, swapRouter, poolKey);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = handler.deposit.selector;
        selectors[1] = handler.topUp.selector;
        selectors[2] = handler.reenter.selector;
        selectors[3] = handler.exit.selector;
        selectors[4] = handler.swap.selector;
        selectors[5] = handler.warp.selector;
        selectors[6] = handler.moveAndLeaveEarly.selector;
        selectors[7] = handler.whaleRidesAMoveAndLeaves.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_theFundIsExactlyBacked() public view {
        assertEq(manager.balanceOf(address(hook), currency0.toId()), hook.fund0(), "fund0 is the claims the hook holds");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), hook.fund1(), "fund1 is the claims the hook holds");
        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(hook)), 0, "and no loose currency0");
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(hook)), 0, "and no loose currency1");
    }

    function invariant_theFundsLedgerCloses() public view {
        assertEq(hook.fund0(), handler.premiums0(), "fund0 is every currency0 premium, and nothing pays it out");
        assertEq(hook.fund1(), handler.premiums1() - handler.claimsPaid(), "fund1 is premiums less claims");
        assertEq(hook.paidOut1(), handler.claimsPaid(), "paidOut1 is every claim");

        uint256 received;
        for (uint256 i = 0; i < 3; i++) {
            address router = address(handler.routers(i));
            received += IERC20(Currency.unwrap(currency1)).balanceOf(router);
            assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(router), 0, "no claim is ever paid in currency0");
        }
        assertEq(received, hook.paidOut1(), "every claim reached the address that held the position");
    }

    function invariant_theCoverBookMatchesWhatWasPaidIn() public view {
        uint256 n = handler.positionCount();
        for (uint256 i = 0; i < n; i++) {
            ILInsuranceHandler.Position memory expected = handler.positionAt(i);
            (uint128 deposited0, uint128 deposited1, uint128 liquidity, uint64 openedAt) =
                hook.coverOf(handler.keyOf(i));
            assertEq(deposited0, expected.deposited0, "currency0 deposit is what was paid in, less shares taken out");
            assertEq(deposited1, expected.deposited1, "currency1 deposit is what was paid in, less shares taken out");
            assertEq(liquidity, expected.liquidity, "liquidity is what the position holds");
            assertEq(openedAt, expected.openedAt, "and it vests from its first deposit since it was last empty");
        }
    }

    function invariant_theRulesWereNeverBroken() public view {
        assertFalse(handler.depositRefused(), "a deposit was refused");
        assertFalse(handler.withdrawalRefused(), "a withdrawal was refused");
        assertFalse(handler.claimWrong(), "a claim differed from the documented measure");
        assertFalse(handler.claimExceededLoss(), "a claim paid more than the loss");
        assertFalse(handler.premiumWrong(), "a premium was not the configured slice of the unspecified side");
        assertFalse(handler.premiumInBothCurrencies(), "a premium was taken from the specified side");
    }

    /// @dev Run once per sequence, from afterInvariant: exiting every position ever opened after every call is quadratic.
    function _everyProviderCanLeave() internal {
        uint256 snapshot = vm.snapshotState();
        handler.exitEverything();

        assertFalse(handler.withdrawalRefused(), "an exit was refused");
        assertFalse(handler.claimWrong(), "an exit was paid the wrong claim");
        uint256 n = handler.positionCount();
        for (uint256 i = 0; i < n; i++) {
            (uint128 deposited0, uint128 deposited1, uint128 liquidity, uint64 openedAt) =
                hook.coverOf(handler.keyOf(i));
            assertEq(deposited0 | deposited1 | liquidity | openedAt, 0, "every exited position is cleared");
        }
        assertEq(manager.balanceOf(address(hook), currency1.toId()), hook.fund1(), "and the fund still balances");

        vm.revertToState(snapshot);
    }

    function afterInvariant() public {
        _everyProviderCanLeave();
        if (handler.calls() < 100) return;
        assertGt(handler.deposits(), 0, "nobody deposited");
        assertGt(handler.topUps(), 0, "nobody topped up");
        assertGt(handler.reentries(), 0, "nobody re-entered a position they had left");
        assertGt(handler.partialExits(), 0, "nobody left partly");
        assertGt(handler.fullExits(), 0, "nobody left in full");
        assertGt(handler.exitsWithoutLoss(), 0, "no exit came out ahead");
        assertGt(handler.claims(), 0, "no claim was ever paid");
        assertGt(handler.partlyVestedClaims(), 0, "no claim was ever cut by vesting");
        assertGt(handler.claimsCappedByTheFund(), 0, "no claim was ever capped by the fund");
        assertGt(handler.swapsExactIn(), 0, "no exact-input swap");
        assertGt(handler.swapsExactOut(), 0, "no exact-output swap");
        assertGt(hook.fund0(), 0, "no currency0 premium");
    }
}
