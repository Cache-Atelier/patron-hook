// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

contract PatronPoolHook is BaseHook, ReentrancyGuard {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    // ─── Events ───────────────────────────────────────────────────────
    event FeesRedirected(PoolId indexed poolId, Currency indexed currency, uint256 amount);
    event FeesCollected(Currency indexed currency, uint256 amount);

    // ─── Errors ───────────────────────────────────────────────────────
    error MustUseDynamicFee();
    error InvalidBeneficiary();
    error InvalidFee();
    error NoFeesToCollect();

    // ─── Constants ────────────────────────────────────────────────────
    uint24 public constant MAX_FEE = 10_000; // 1% (in hundredths of a bip, where 1_000_000 = 100%)

    // ─── Immutables ──────────────────────────────────────────────────
    address public immutable beneficiary;
    uint24 public immutable fee;

    // ─── State ────────────────────────────────────────────────────────
    mapping(Currency => uint256) public accruedFees;

    constructor(IPoolManager _poolManager, address _beneficiary, uint24 _fee) BaseHook(_poolManager) {
        if (_beneficiary == address(0)) revert InvalidBeneficiary();
        if (_fee == 0 || _fee > MAX_FEE) revert InvalidFee();
        beneficiary = _beneficiary;
        fee = _fee;
    }

    // ─── Hook permissions ─────────────────────────────────────────────
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ─── Hook callbacks ───────────────────────────────────────────────

    function _beforeInitialize(address, PoolKey calldata key, uint160)
        internal
        pure
        override
        returns (bytes4)
    {
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert MustUseDynamicFee();
        return BaseHook.beforeInitialize.selector;
    }

    function _beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        // Override LP fee to 0 — all fees go to beneficiary, not LPs
        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        // Determine the unspecified currency and amount based on swap direction
        bool exactInput = params.amountSpecified < 0;

        int128 unspecifiedAmount;
        Currency feeCurrency;

        if (exactInput) {
            // Exact input: fee on output (positive side of delta)
            if (params.zeroForOne) {
                unspecifiedAmount = delta.amount1();
                feeCurrency = key.currency1;
            } else {
                unspecifiedAmount = delta.amount0();
                feeCurrency = key.currency0;
            }
            // Output should be positive for the swapper
            if (unspecifiedAmount <= 0) return (BaseHook.afterSwap.selector, 0);
        } else {
            // Exact output: fee on input (negative/unspecified side of delta)
            if (params.zeroForOne) {
                unspecifiedAmount = delta.amount0();
                feeCurrency = key.currency0;
            } else {
                unspecifiedAmount = delta.amount1();
                feeCurrency = key.currency1;
            }
            // Input should be negative (swapper pays)
            if (unspecifiedAmount >= 0) return (BaseHook.afterSwap.selector, 0);
            unspecifiedAmount = -unspecifiedAmount;
        }

        // casting to uint128 is safe because unspecifiedAmount is guaranteed positive at this point
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 feeAmount = uint256(uint128(unspecifiedAmount)) * fee / 1_000_000;
        if (feeAmount == 0) return (BaseHook.afterSwap.selector, 0);

        // Take tokens from the pool to this hook contract
        poolManager.take(feeCurrency, address(this), feeAmount);

        // Accumulate for beneficiary
        accruedFees[feeCurrency] += feeAmount;

        emit FeesRedirected(key.toId(), feeCurrency, feeAmount);

        // casting to int128 is safe because feeAmount is a fraction (fee/1_000_000) of a uint128 value
        // with MAX_FEE = 10_000, feeAmount <= original_amount * 10_000 / 1_000_000 = original_amount / 100
        // forge-lint: disable-next-line(unsafe-typecast)
        return (BaseHook.afterSwap.selector, int128(uint128(feeAmount)));
    }

    // ─── Fee collection ───────────────────────────────────────────────

    function collectFees(Currency currency) external nonReentrant {
        uint256 owed = accruedFees[currency];
        if (owed == 0) revert NoFeesToCollect();

        // Handle fee-on-transfer tokens: transfer min(owed, actual balance)
        uint256 actualBalance = currency.balanceOfSelf();
        uint256 toTransfer = owed < actualBalance ? owed : actualBalance;

        accruedFees[currency] = owed - toTransfer;

        currency.transfer(beneficiary, toTransfer);

        emit FeesCollected(currency, toTransfer);
    }

    // ─── Receive ETH ──────────────────────────────────────────────────

    receive() external payable {}
}
