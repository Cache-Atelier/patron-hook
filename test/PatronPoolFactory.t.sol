// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {PatronPoolHook} from "../src/PatronPoolHook.sol";
import {PatronPoolFactory} from "../src/PatronPoolFactory.sol";
import {BaseTest} from "./utils/BaseTest.sol";

contract PatronPoolFactoryTest is BaseTest {
    using EasyPosm for IPositionManager;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    PatronPoolFactory factory;

    address beneficiaryAddr = address(0xBEEF);
    uint24 hookFee = 3000;

    uint160 constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    function setUp() public {
        deployArtifactsAndLabel();
        factory = new PatronPoolFactory(poolManager);
    }

    function _mineSalt(address _beneficiary, uint24 _fee) internal view returns (address hookAddr, bytes32 salt) {
        bytes memory constructorArgs = abi.encode(poolManager, _beneficiary, _fee);
        (hookAddr, salt) =
            HookMiner.find(address(factory), HOOK_FLAGS, type(PatronPoolHook).creationCode, constructorArgs);
    }

    // ─── Deployment tests ─────────────────────────────────────────────

    function testDeployCreatesHook() public {
        (address expectedAddr, bytes32 salt) = _mineSalt(beneficiaryAddr, hookFee);

        address hook = factory.deploy(beneficiaryAddr, hookFee, salt);

        assertEq(hook, expectedAddr, "Hook should be at predicted address");
        assertGt(hook.code.length, 0, "Hook should have code");

        // Verify registry
        (address regBeneficiary, uint24 regFee) = factory.hooks(hook);
        assertEq(regBeneficiary, beneficiaryAddr, "Registry should store beneficiary");
        assertEq(regFee, hookFee, "Registry should store fee");
    }

    function testDeployEmitsEvent() public {
        (, bytes32 salt) = _mineSalt(beneficiaryAddr, hookFee);

        vm.expectEmit(true, true, false, true);
        // We don't know the exact address yet for the first indexed param,
        // so we just check the event is emitted with correct beneficiary and fee
        emit PatronPoolFactory.HookDeployed(factory.computeAddress(beneficiaryAddr, hookFee, salt), beneficiaryAddr, hookFee);

        factory.deploy(beneficiaryAddr, hookFee, salt);
    }

    function testComputeAddressMatchesDeploy() public {
        (, bytes32 salt) = _mineSalt(beneficiaryAddr, hookFee);

        address predicted = factory.computeAddress(beneficiaryAddr, hookFee, salt);
        address actual = factory.deploy(beneficiaryAddr, hookFee, salt);

        assertEq(predicted, actual, "computeAddress should match deployed address");
    }

    function testDeployWithInvalidSaltReverts() public {
        // Use a salt of 0, which almost certainly won't have correct flag bits
        vm.expectRevert();
        factory.deploy(beneficiaryAddr, hookFee, bytes32(0));
    }

    function testIsPatronHook() public {
        (, bytes32 salt) = _mineSalt(beneficiaryAddr, hookFee);
        address hook = factory.deploy(beneficiaryAddr, hookFee, salt);

        assertTrue(factory.isPatronHook(hook), "Deployed hook should be recognized");
        assertFalse(factory.isPatronHook(address(0xDEAD)), "Random address should not be recognized");
    }

    // ─── End-to-end test ──────────────────────────────────────────────

    function testDeployedHookWorksEndToEnd() public {
        // 1. Deploy hook via factory
        (, bytes32 salt) = _mineSalt(beneficiaryAddr, hookFee);
        address hookAddr = factory.deploy(beneficiaryAddr, hookFee, salt);
        PatronPoolHook hook = PatronPoolHook(payable(hookAddr));

        // 2. Deploy tokens and create pool
        (Currency currency0, Currency currency1) = deployCurrencyPair();
        PoolKey memory poolKey = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hook));
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        // 3. Add liquidity
        int24 tl = TickMath.minUsableTick(60);
        int24 tu = TickMath.maxUsableTick(60);
        uint128 liq = 100e18;
        (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
            Constants.SQRT_PRICE_1_1, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), liq
        );
        positionManager.mint(poolKey, tl, tu, liq, a0 + 1, a1 + 1, address(this), block.timestamp, Constants.ZERO_BYTES);

        // 4. Swap
        swapRouter.swapExactTokensForTokens({
            amountIn: 1e18,
            amountOutMin: 0,
            zeroForOne: true,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });

        // 5. Verify fees accrued
        uint256 accrued = hook.accruedFees(currency1);
        assertGt(accrued, 0, "Fees should accrue");

        // 6. Collect fees
        hook.collectFees(currency1);

        // 7. Verify beneficiary received fees
        uint256 benBalance = IERC20Minimal(Currency.unwrap(currency1)).balanceOf(beneficiaryAddr);
        assertEq(benBalance, accrued, "Beneficiary should receive all fees");
    }
}
