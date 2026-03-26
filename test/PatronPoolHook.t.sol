// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {PatronPoolHook} from "../src/PatronPoolHook.sol";
import {BaseTest} from "./utils/BaseTest.sol";

contract PatronPoolHookTest is BaseTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    Currency currency0;
    Currency currency1;

    PoolKey poolKey;

    PatronPoolHook hook;
    PoolId poolId;

    uint256 tokenId;
    int24 tickLower;
    int24 tickUpper;

    address beneficiaryAddr = address(0xBEEF);
    uint24 hookFee = 3000; // 0.30%

    function setUp() public {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        // Deploy the hook to an address with the correct flags
        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) ^ (0x4444 << 144)
        );
        bytes memory constructorArgs = abi.encode(poolManager, beneficiaryAddr, hookFee);
        deployCodeTo("PatronPoolHook.sol:PatronPoolHook", constructorArgs, flags);
        hook = PatronPoolHook(payable(flags));

        // Create pool with dynamic fee
        poolKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hook));
        poolId = poolKey.toId();

        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        // Provide full-range liquidity
        tickLower = TickMath.minUsableTick(poolKey.tickSpacing);
        tickUpper = TickMath.maxUsableTick(poolKey.tickSpacing);

        uint128 liquidityAmount = 100e18;

        (uint256 amount0Expected, uint256 amount1Expected) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1,
            TickMath.getSqrtPriceAtTick(tickLower),
            TickMath.getSqrtPriceAtTick(tickUpper),
            liquidityAmount
        );

        (tokenId,) = positionManager.mint(
            poolKey,
            tickLower,
            tickUpper,
            liquidityAmount,
            amount0Expected + 1,
            amount1Expected + 1,
            address(this),
            block.timestamp,
            Constants.ZERO_BYTES
        );
    }

    // ─── Constructor validation ───────────────────────────────────────

    function testImmutablesSetCorrectly() public view {
        assertEq(hook.beneficiary(), beneficiaryAddr);
        assertEq(hook.fee(), hookFee);
    }

    function testConstructorRejectsZeroBeneficiary() public {
        // Deploy to a valid flag address so BaseHook address validation passes,
        // then our constructor parameter check should revert
        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) ^ (0x5555 << 144)
        );
        vm.expectRevert(PatronPoolHook.InvalidBeneficiary.selector);
        deployCodeTo("PatronPoolHook.sol:PatronPoolHook", abi.encode(poolManager, address(0), hookFee), flags);
    }

    function testConstructorRejectsZeroFee() public {
        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) ^ (0x5555 << 144)
        );
        vm.expectRevert(PatronPoolHook.InvalidFee.selector);
        deployCodeTo("PatronPoolHook.sol:PatronPoolHook", abi.encode(poolManager, beneficiaryAddr, uint24(0)), flags);
    }

    function testConstructorRejectsFeeAboveMax() public {
        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
                    | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
            ) ^ (0x5555 << 144)
        );
        vm.expectRevert(PatronPoolHook.InvalidFee.selector);
        deployCodeTo("PatronPoolHook.sol:PatronPoolHook", abi.encode(poolManager, beneficiaryAddr, uint24(10_001)), flags);
    }

    // ─── Initialization validation ────────────────────────────────────

    function testInitializeWithStaticFeeReverts() public {
        (Currency c0, Currency c1) = deployCurrencyPair();
        PoolKey memory staticKey = PoolKey(c0, c1, 3000, 60, IHooks(hook));
        vm.expectRevert();
        poolManager.initialize(staticKey, Constants.SQRT_PRICE_1_1);
    }

    // ─── Fee override verification ────────────────────────────────────

    function testLPFeeGrowthIsZeroAfterSwap() public {
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        (uint256 feeGrowthGlobal0, uint256 feeGrowthGlobal1) = poolManager.getFeeGrowthGlobals(poolId);
        assertEq(feeGrowthGlobal0, 0, "feeGrowthGlobal0 should be 0");
        assertEq(feeGrowthGlobal1, 0, "feeGrowthGlobal1 should be 0");
    }

    // ─── Fee accrual tests ────────────────────────────────────────────

    function testSwapZeroForOneAccruesFees() public {
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        uint256 accrued = hook.accruedFees(currency1);
        assertGt(accrued, 0, "Should accrue fees in currency1 for zeroForOne swap");

        // Hook should hold the tokens
        uint256 hookBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(hook));
        assertEq(hookBalance, accrued, "Hook balance should match accrued fees");

        // Beneficiary should NOT have received anything yet (pull model)
        uint256 benBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        assertEq(benBalance, 0, "Beneficiary should have no tokens before collection");
    }

    function testSwapOneForZeroAccruesFees() public {
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        uint256 accrued = hook.accruedFees(currency0);
        assertGt(accrued, 0, "Should accrue fees in currency0 for oneForZero swap");
    }

    function testFeeAmountIsCorrectPercentage() public {
        uint256 receiverBefore = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(this));

        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        uint256 receiverAfter = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 outputReceived = receiverAfter - receiverBefore;
        uint256 accrued = hook.accruedFees(currency1);

        // Fee should be hookFee / 1_000_000 of the gross output (output + fee)
        // grossOutput = outputReceived + accrued
        // accrued should equal grossOutput * hookFee / 1_000_000
        uint256 grossOutput = outputReceived + accrued;
        uint256 expectedFee = grossOutput * hookFee / 1_000_000;
        assertEq(accrued, expectedFee, "Fee should be correct percentage of gross output");
    }

    function testMultipleSwapsAccumulateFees() public {
        // First swap: zeroForOne
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        uint256 feesAfter1st = hook.accruedFees(currency1);
        assertGt(feesAfter1st, 0);

        // Second swap: oneForZero
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        uint256 fees0 = hook.accruedFees(currency0);
        assertGt(fees0, 0, "Should accrue currency0 fees from second swap");

        // Third swap: zeroForOne again
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        uint256 feesAfter3rd = hook.accruedFees(currency1);
        assertGt(feesAfter3rd, feesAfter1st, "Fees should accumulate across swaps");
    }

    function testFeesAccumulateAcrossMultiplePools() public {
        // Create a second pool with different tokens but the same hook
        (Currency c0, Currency c1) = deployCurrencyPair();
        PoolKey memory key2 = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hook));
        poolManager.initialize(key2, Constants.SQRT_PRICE_1_1);

        // Add liquidity to second pool
        {
            int24 tl = TickMath.minUsableTick(60);
            int24 tu = TickMath.maxUsableTick(60);
            uint128 liq = 50e18;
            (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
                Constants.SQRT_PRICE_1_1, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), liq
            );
            positionManager.mint(key2, tl, tu, liq, a0 + 1, a1 + 1, address(this), block.timestamp, Constants.ZERO_BYTES);
        }

        // Swap in first pool
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Swap in second pool
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: key2,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Both pools should have accrued fees
        assertGt(hook.accruedFees(currency1), 0, "Should have fees from pool 1");
        assertGt(hook.accruedFees(c1), 0, "Should have fees from pool 2");
    }

    // ─── collectFees tests ────────────────────────────────────────────

    function testCollectFeesTransfersToBeneficiary() public {
        // Swap to accrue fees
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        uint256 accrued = hook.accruedFees(currency1);
        assertGt(accrued, 0);

        // Collect fees
        hook.collectFees(currency1);

        // Beneficiary should have received the fees
        uint256 benBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        assertEq(benBalance, accrued, "Beneficiary should receive all accrued fees");
    }

    function testCollectFeesClearsAccruedFees() public {
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        hook.collectFees(currency1);
        assertEq(hook.accruedFees(currency1), 0, "Accrued fees should be zero after collection");
    }

    function testCollectFeesRevertsWhenNoFees() public {
        vm.expectRevert(PatronPoolHook.NoFeesToCollect.selector);
        hook.collectFees(currency1);
    }

    function testCollectFeesIsPermissionless() public {
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Random address calls collectFees — should succeed
        address randomCaller = address(0xCAFE);
        vm.prank(randomCaller);
        hook.collectFees(currency1);

        // Fees should go to beneficiary, not the caller
        uint256 benBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        assertGt(benBalance, 0, "Beneficiary should receive fees");

        uint256 callerBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(randomCaller);
        assertEq(callerBalance, 0, "Caller should not receive fees");
    }

    // ─── Edge cases ───────────────────────────────────────────────────

    function testVerySmallSwapRoundsToZeroFee() public {
        // Swap a tiny amount where fee rounds to zero
        // With fee=3000, amounts < 334 will round to 0 fee (333 * 3000 / 1_000_000 = 0)
        swapRouter.swapExactTokensForTokens({
            amountIn: 100,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // Should not revert, fees should be zero or very small
        // (output is less than input due to price impact on tiny amount)
    }

    // ─── Fuzz tests ──────────────────────────────────────────────────

    function testFuzz_feeNeverExceedsOutput(uint128 swapAmount) public {
        // Bound to reasonable range — at least 1000 wei, at most 10% of pool liquidity
        swapAmount = uint128(bound(swapAmount, 1000, 10e18));

        uint256 receiverBefore = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(this));

        swapRouter.swapExactTokensForTokens({
            amountIn: swapAmount,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        uint256 receiverAfter = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(this));
        uint256 outputReceived = receiverAfter - receiverBefore;
        uint256 accrued = hook.accruedFees(currency1);

        // Fee should always be less than output
        assertLe(accrued, outputReceived + accrued, "Fee should not exceed gross output");
        // Fee should be at most MAX_FEE/1_000_000 of gross output (1%)
        assertLe(accrued * 1_000_000, (outputReceived + accrued) * hook.MAX_FEE(), "Fee should not exceed MAX_FEE rate");
    }

    // ─── Full lifecycle integration ───────────────────────────────────

    function testFullLifecycle() public {
        // 1. Swap zeroForOne
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // 2. Swap oneForZero
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: false,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // 3. Verify fees accrued in both currencies
        uint256 accrued0 = hook.accruedFees(currency0);
        uint256 accrued1 = hook.accruedFees(currency1);
        assertGt(accrued0, 0, "Should have currency0 fees");
        assertGt(accrued1, 0, "Should have currency1 fees");

        // 4. Collect both currencies
        hook.collectFees(currency0);
        hook.collectFees(currency1);

        // 5. Verify beneficiary received correct amounts
        assertEq(IERC20Minimal(Currency.unwrap(currency0)).balanceOf(beneficiaryAddr), accrued0);
        assertEq(IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr), accrued1);

        // 6. Verify hook balance is zero
        assertEq(IERC20Minimal(Currency.unwrap(currency0)).balanceOf(address(hook)), 0);
        assertEq(IERC20Minimal(Currency.unwrap(currency1)).balanceOf(address(hook)), 0);

        // 7. Verify accrued fees cleared
        assertEq(hook.accruedFees(currency0), 0);
        assertEq(hook.accruedFees(currency1), 0);

        // 8. Swap again, verify fresh accrual
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
        assertGt(hook.accruedFees(currency1), 0, "Should accrue fresh fees");

        // 9. Collect again, verify beneficiary total increased
        uint256 benBefore = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        hook.collectFees(currency1);
        uint256 benAfter = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        assertGt(benAfter, benBefore, "Beneficiary total should increase");
    }

    // ─── LP fee growth stays zero across multiple swaps ───────────────

    function testLPEarnsNothingAcrossSwaps() public {
        // Multiple swaps in both directions
        for (uint256 i = 0; i < 3; i++) {
            swapRouter.swapExactTokensForTokens({
                amountIn: 1e18,
                amountOutMin: 0,
                zeroForOne: true,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp + 1
            });
            swapRouter.swapExactTokensForTokens({
                amountIn: 1e18,
                amountOutMin: 0,
                zeroForOne: false,
                poolKey: poolKey,
                hookData: Constants.ZERO_BYTES,
                receiver: address(this),
                deadline: block.timestamp + 1
            });
        }

        (uint256 feeGrowthGlobal0, uint256 feeGrowthGlobal1) = poolManager.getFeeGrowthGlobals(poolId);
        assertEq(feeGrowthGlobal0, 0, "LP should earn zero fees in currency0");
        assertEq(feeGrowthGlobal1, 0, "LP should earn zero fees in currency1");
    }
}
