// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {ILInsuranceHook} from "src/hooks/ILInsuranceHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @notice Pins how claims are measured: partial exits, who is paid, which fund pays, what vests, and the premium unit.
contract ILInsuranceClaimsTest is ForgeTest {
    ILInsuranceHook internal hook;
    PoolKey internal poolKey;

    uint160 internal constant FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
            | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );
    uint24 internal constant PREMIUM = 5_000;
    uint32 internal constant COVERAGE = 8_000;
    uint32 internal constant VESTING = 30 days;

    int24 internal constant LOWER = -60000;
    int24 internal constant UPPER = 60000;

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);

        hook = ILInsuranceHook(
            deployHookToNamespace(
                "src/hooks/ILInsuranceHook.sol:ILInsuranceHook",
                FLAGS,
                abi.encode(address(manager), PREMIUM, COVERAGE, VESTING),
                0x5A5A
            )
        );

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));
        manager.initialize(poolKey, SQRT_PRICE_1_1);
    }

    function _modify(int256 liquidity) private {
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(LOWER, UPPER, liquidity, bytes32(0)), ZERO_BYTES
        );
    }

    function _position() private view returns (bytes32) {
        return hook.positionKey(address(modifyLiquidityRouter), LOWER, UPPER, bytes32(0));
    }

    /// @dev Trades back and forth in equal sizes so the fund fills while the price stays close to where it started.
    function _fillFundWithoutMovingPrice() private {
        for (uint256 i = 0; i < 6; i++) {
            swap(poolKey, i % 2 == 0, -5e17, ZERO_BYTES);
        }
        assertGt(hook.fund1(), 0, "the fund should hold something to be drained");
    }

    function test_aWithdrawalAtARealLossCompletesAndPaysTheClaim() public {
        _modify(1e19);
        for (uint256 i = 0; i < 4; i++) {
            swap(poolKey, true, -2e18, ZERO_BYTES);
        }
        vm.warp(block.timestamp + VESTING);
        uint256 fundBefore = hook.fund1();
        assertGt(fundBefore, 0);

        // The claim is paid from inside the withdrawal, which the pool manager has already unlocked.
        _modify(-1e19);

        assertGt(hook.paidOut1(), 0, "a measured loss must be paid, not revert the withdrawal");
        assertEq(hook.fund1() + hook.paidOut1(), fundBefore, "and what was paid left the fund");
    }

    function test_aPartialExitAtAnUnchangedPriceIsNotAClaim() public {
        _modify(1e19);
        _fillFundWithoutMovingPrice();
        vm.warp(block.timestamp + VESTING);

        // Take out a tenth of the position. The price is where it was and the provider earned fees, so nothing was lost.
        _modify(-1e18);

        assertEq(hook.paidOut1(), 0, "withdrawing part of a position that has not lost anything pays nothing");
    }

    function test_withdrawingInSliversDoesNotDrainTheFund() public {
        _modify(1e19);
        _fillFundWithoutMovingPrice();
        vm.warp(block.timestamp + VESTING);
        uint256 fundBefore = hook.fund1();

        for (uint256 i = 0; i < 10; i++) {
            _modify(-1e17);
        }

        // The price ended a hair away from where it started, so the later slivers measure a real but tiny loss. Judging a
        // sliver against the whole deposit paid out the entire fund on the first one.
        assertLt(hook.paidOut1() * 100, fundBefore, "slivers pay only the loss they measure, under 1% of the fund here");
    }

    function test_aPartialExitLeavesTheRemainingDepositInProportion() public {
        _modify(1e19);
        (uint128 d0, uint128 d1,,) = hook.coverOf(_position());

        _modify(-25e17);

        (uint128 left0, uint128 left1, uint128 liquidity,) = hook.coverOf(_position());
        assertEq(liquidity, 75e17, "a quarter of the liquidity left");
        assertApproxEqRel(left0, (uint256(d0) * 3) / 4, 1e15, "and three quarters of the recorded deposit stayed");
        assertApproxEqRel(left1, (uint256(d1) * 3) / 4, 1e15);
    }

    function test_feesCollectedBeforeTheExitDoNotOffsetTheLoss() public {
        _modify(1e19);
        // Enough two-way trading that the position earns real fees and the fund can pay the whole loss.
        for (uint256 i = 0; i < 60; i++) {
            swap(poolKey, i % 2 == 0, -1e18, ZERO_BYTES);
        }
        swap(poolKey, true, -2e18, ZERO_BYTES);
        vm.warp(block.timestamp + VESTING);
        uint256 fundBefore = hook.fund1();

        uint256 snapshot = vm.snapshotState();
        _modify(-1e19);
        uint256 exitingDirectly = hook.paidOut1();
        assertGt(exitingDirectly, 0, "a real loss is paid");
        assertLt(exitingDirectly, fundBefore, "and the fund was not the limit, so the two paths are comparable");
        vm.revertToState(snapshot);

        // A zero-liquidity modification collects every fee the position has earned and is not a withdrawal, so the
        // hook never measures it. The exit that follows sees principal only.
        _modify(0);
        assertEq(hook.paidOut1(), 0, "collecting fees pays nothing");
        _modify(-1e19);

        assertGt(
            hook.paidOut1(),
            exitingDirectly,
            "the fees the provider already took are not counted against the loss, so the claim is larger"
        );
    }

    function test_aClaimIsPaidToTheAddressThatCalledModifyLiquidity() public {
        _modify(1e19);
        for (uint256 i = 0; i < 4; i++) {
            swap(poolKey, true, -2e18, ZERO_BYTES);
        }
        vm.warp(block.timestamp + VESTING);

        uint256 routerBefore = IERC20(Currency.unwrap(currency1)).balanceOf(address(modifyLiquidityRouter));
        uint256 testBefore = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        _modify(-1e19);
        uint256 paid = hook.paidOut1();

        assertGt(paid, 0, "there was a loss to pay");
        assertEq(
            IERC20(Currency.unwrap(currency1)).balanceOf(address(modifyLiquidityRouter)) - routerBefore,
            paid,
            "the hook pays the position owner it knows, which is the router that called the pool manager"
        );
        assertGt(IERC20(Currency.unwrap(currency1)).balanceOf(address(this)) - testBefore, 0, "principal still went to the caller");
    }

    function test_claimsAreOnlyEverPaidFromTheCurrency1Fund() public {
        _modify(1e19);
        // Selling currency1 into the pool makes currency0 the output, so the premium is taken in currency0.
        swap(poolKey, false, -1e18, ZERO_BYTES);
        assertGt(hook.fund0(), 0, "premium taken in currency0 is booked to fund0");
        uint256 fund0Before = hook.fund0();

        for (uint256 i = 0; i < 3; i++) {
            swap(poolKey, true, -2e18, ZERO_BYTES);
        }
        vm.warp(block.timestamp + VESTING);
        _modify(-1e19);

        assertGt(hook.paidOut1(), 0);
        assertGe(hook.fund0(), fund0Before, "fund0 is never paid out");
    }

    function test_theWholePositionInheritsTheAgeOfItsFirstDeposit() public {
        _modify(1e18);
        vm.warp(block.timestamp + VESTING);
        assertEq(hook.vestedBps(_position()), 10_000);

        // Adding a far larger amount later does not restart the clock: the whole position counts as old.
        _modify(1e19);
        assertEq(hook.vestedBps(_position()), 10_000, "money added today is covered as if it had waited the full term");
    }

    function test_theSlicePerSwapIsInHundredthsOfABip() public {
        _modify(1e19);
        BalanceDelta delta = swap(poolKey, true, -1e17, ZERO_BYTES);

        // The swapper receives the output after the premium, so the gross output is what they got plus the premium.
        uint256 net = uint256(uint128(delta.amount1()));
        uint256 fund = hook.fund1();
        assertEq(fund, FullMath.mulDiv(net + fund, PREMIUM, 1_000_000), "5000 means 0.5% of the unspecified amount");
        assertEq(hook.fund0(), 0, "and a swap that outputs currency1 books nothing to fund0");
    }

    function test_theHookServesTheFirstPoolThatInitializesItAndNoOther() public {
        PoolKey memory other = PoolKey(currency0, currency1, 500, 10, IHooks(address(hook)));
        vm.expectPartialRevert(CustomRevert.WrappedError.selector);
        manager.initialize(other, SQRT_PRICE_1_1);
    }

    function test_theConstructorStoresWhatItWasGiven() public view {
        assertEq(hook.premiumBps(), PREMIUM);
        assertEq(hook.coverageBps(), COVERAGE);
        assertEq(hook.fullCoverAfter(), VESTING);
    }
}
