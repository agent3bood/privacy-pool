// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolFixture} from "./PoolFixture.sol";
import {PoolMarket} from "../src/PoolMarket.sol";
import {PrivacyPool} from "../src/PrivacyPool.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

contract PoolMarketTest is PoolFixture {
    function expectHookFailure(bytes4 callback, bytes4 reason) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                callback,
                abi.encodeWithSelector(reason),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }

    function testExactOutputRoundsInputUpAndStandardRouterClearsDeltas() public {
        PoolSwapTest officialRouter = new PoolSwapTest(manager);
        usdc.approve(address(officialRouter), type(uint256).max);
        uint128 wanted = 1 ether;
        uint128 cost = uint128((uint256(220_000 * USD) * wanted + (109 ether - 1)) / 109 ether);
        BalanceDelta delta = officialRouter.swap(
            key,
            IPoolManager.SwapParams(false, int256(uint256(wanted)), TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        assertEq(delta.amount0(), int128(wanted));
        assertEq(delta.amount1(), -int128(cost));
        assertReserves(109 ether, 220_000 * USD + cost);
    }

    function testPublicSwapHonorsCallerPriceLimit() public {
        PoolSwapTest officialRouter = new PoolSwapTest(manager);
        usdc.approve(address(officialRouter), type(uint256).max);
        expectHookFailure(IHooks.beforeSwap.selector, PoolMarket.PriceLimitExceeded.selector);
        officialRouter.swap(
            key,
            IPoolManager.SwapParams(false, -int256(uint256(USD)), TickMath.MIN_SQRT_PRICE + 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        assertReserves(110 ether, 220_000 * USD);
    }

    function testNativeLPAndSecondPoolKeyAreRejected() public {
        PoolModifyLiquidityTest modifierRouter = new PoolModifyLiquidityTest(manager);
        expectHookFailure(IHooks.beforeAddLiquidity.selector, PoolMarket.NativeLiquidityDisabled.selector);
        modifierRouter.modifyLiquidity(key, IPoolManager.ModifyLiquidityParams(-1, 1, 100, bytes32(0)), "");
        PoolKey memory anotherPool = key;
        anotherPool.fee = 1;
        expectHookFailure(IHooks.beforeInitialize.selector, PoolMarket.WrongPool.selector);
        manager.initialize(anotherPool, uint160(1 << 96));
        assertReserves(110 ether, 220_000 * USD);
    }

    function testPublicSwapsUseSharedPoolAndChargeNoFee() public {
        assertReserves(110 ether, 220_000 * USD);
        uint256 ethBefore = address(this).balance;
        uint256 usdcBefore = usdc.balanceOf(address(this));
        assertEq(router.swapExactInput(key, false, 22_000 * USD, 10 ether), 10 ether);
        assertReserves(100 ether, 242_000 * USD);
        assertEq(address(this).balance, ethBefore + 10 ether);
        assertEq(usdc.balanceOf(address(this)), usdcBefore - 22_000 * USD);

        assertEq(router.swapExactInput{value: 10 ether}(key, true, 10 ether, 22_000 * USD), 22_000 * USD);
        assertReserves(110 ether, 220_000 * USD);
        assertEq(address(this).balance, ethBefore);
        assertEq(usdc.balanceOf(address(this)), usdcBefore);
    }

    function testTwoSessionsBlockExactTenPercentETHExit() public {
        open(ALICE, 2_000 * USD, 1 ether, 0);
        open(BOB, 16_000 * USD, 8 ether, 0);
        assertEq(hook.capacityETH(), 9 ether);
        assertEq(hook.capacityUSDC(), 0);

        uint256 sharesBefore = hook.sharesOf(address(this));
        vm.expectRevert(PoolMarket.PrivateCapacityExceeded.selector);
        hook.removeLiquidity(sharesBefore * 20 / 110);
        assertEq(hook.sharesOf(address(this)), sharesBefore);
        assertReserves(110 ether, 220_000 * USD);

        (uint128 ethOut, uint128 usdcOut) = hook.removeLiquidity(sharesBefore * 15 / 110);
        assertEq(ethOut, 15 ether);
        assertEq(usdcOut, 30_000 * USD);
        assertReserves(95 ether, 190_000 * USD);
    }

    function testTwoSessionsBlockExactTenPercentUSDCExit() public {
        open(ALICE, 2_000 * USD, 0, 2_000 * USD);
        open(BOB, 16_000 * USD, 0, 16_000 * USD);
        uint256 shares = hook.sharesOf(address(this));
        vm.expectRevert(PoolMarket.PrivateCapacityExceeded.selector);
        hook.removeLiquidity(shares * 20 / 110);
        assertReserves(110 ether, 220_000 * USD);
    }

    function testAdmissionUsesPoolReservesExcludingEscrow() public {
        open(ALICE, 20_000 * USD, 0, 20_000 * USD);
        uint256 balance = usdc.balanceOf(BOB);
        vm.expectRevert(PoolMarket.PrivateCapacityExceeded.selector);
        vm.prank(BOB);
        hook.openSession(2_000 * USD, 0, 2_000 * USD);
        assertEq(usdc.balanceOf(BOB), balance);
        assertEq(hook.capacityUSDC(), 20_000 * USD);
        assertReserves(110 ether, 220_000 * USD);
        open(BOB, 2_000 * USD, 0, 2_000 * USD - 1);
        assertEq(hook.capacityUSDC(), 22_000 * USD - 1);
    }

    function testPublicSwapRejectsCapBoundaryAndRetainsReserves() public {
        open(BOB, 20_000 * USD, 10 ether, 0);
        uint256 balance = usdc.balanceOf(address(this));
        expectHookFailure(IHooks.beforeSwap.selector, PoolMarket.PrivateCapacityExceeded.selector);
        router.swapExactInput(key, false, 22_000 * USD, 0);
        assertReserves(110 ether, 220_000 * USD);
        assertEq(usdc.balanceOf(address(this)), balance);
    }

    function testPublicSaleRejectsUSDCBoundary() public {
        open(BOB, 20_000 * USD, 0, 20_000 * USD);
        expectHookFailure(IHooks.beforeSwap.selector, PoolMarket.PrivateCapacityExceeded.selector);
        router.swapExactInput{value: 11 ether}(key, true, 11 ether, 0);
        assertReserves(110 ether, 220_000 * USD);
        assertEq(hook.capacityUSDC(), 20_000 * USD);
    }

    function testSingleSessionReleasesCapacityAndLastLPCanExit() public {
        uint256 id = openAlice();
        uint256 shares = hook.sharesOf(address(this));
        vm.expectRevert(PoolMarket.PrivateCapacityExceeded.selector);
        hook.removeLiquidity(shares);
        vm.prank(ALICE);
        hook.reveal(id, new PrivacyPool.Trade[](0));
        assertEq(hook.capacityETH(), 0);
        assertEq(hook.capacityUSDC(), 0);
        (uint128 ethOut, uint128 usdcOut) = hook.removeLiquidity(shares);
        assertEq(ethOut, 110 ether);
        assertEq(usdcOut, 220_000 * USD);
        assertReserves(0, 0);
    }

    function testDepositsBoundEachTokenCeilingAtOpeningPrice() public {
        vm.expectRevert(PrivacyPool.InvalidCeiling.selector);
        vm.prank(ALICE);
        hook.openSession(2_000 * USD, 1 ether + 1, 0);
        vm.expectRevert(PrivacyPool.InvalidCeiling.selector);
        vm.prank(ALICE);
        hook.openSession(2_000 * USD, 0, 2_000 * USD + 1);

        vm.prank(ALICE);
        hook.openSession{value: 1 ether}(2_000 * USD, 2 ether, 4_000 * USD);
        assertEq(hook.capacityETH(), 2 ether);
        assertEq(hook.capacityUSDC(), 4_000 * USD);
    }

    function testSmallestUSDCUnitBoundsETHCapacityInWei() public {
        uint128 maxETH = 500_000_000; // One micro-USDC at 2,000 USDC per ETH.
        vm.expectRevert(PrivacyPool.InvalidCeiling.selector);
        vm.prank(ALICE);
        hook.openSession(1, maxETH + 1, 1);
        open(ALICE, 1, maxETH, 1);
        assertEq(hook.capacityETH(), maxETH);
    }
}
