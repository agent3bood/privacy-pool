// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PrivacyPool} from "../src/PrivacyPool.sol";
import {TestUSDC, LocalSwapRouter, HookFactory} from "../script/helpers/LocalFixtures.sol";

abstract contract PoolFixture is Test {
    uint128 internal constant USD = 1e6;
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);

    PoolManager internal manager;
    PrivacyPool internal hook;
    TestUSDC internal usdc;
    LocalSwapRouter internal router;
    PoolKey internal key;

    receive() external payable {}

    function setUp() public virtual {
        manager = new PoolManager(address(this));
        usdc = new TestUSDC();
        router = new LocalSwapRouter(manager);
        hook = new HookFactory().deploy(manager, address(usdc));
        key = hook.poolKey();
        manager.initialize(key, uint160(1 << 96));

        vm.deal(address(this), 500 ether);
        vm.deal(ALICE, 50 ether);
        vm.deal(BOB, 50 ether);
        usdc.mint(address(this), 1_000_000 * USD);
        usdc.mint(ALICE, 20_000 * USD);
        usdc.mint(BOB, 20_000 * USD);
        usdc.approve(address(hook), type(uint256).max);
        usdc.approve(address(router), type(uint256).max);
        vm.prank(ALICE);
        usdc.approve(address(hook), type(uint256).max);
        vm.prank(BOB);
        usdc.approve(address(hook), type(uint256).max);
        hook.addLiquidity{value: 110 ether}(110 ether, 220_000 * USD);
    }

    function open(address owner, uint128 deposit, uint128 ethCap, uint128 usdcCap) internal returns (uint256) {
        vm.prank(owner);
        return hook.openSession(deposit, ethCap, usdcCap);
    }

    function openAlice() internal returns (uint256) {
        return open(ALICE, 2_000 * USD, 1 ether, 2_000 * USD);
    }

    function trade(bool sellETH, uint128 amount, uint256 salt) internal pure returns (PrivacyPool.Trade memory) {
        return PrivacyPool.Trade(sellETH, amount, bytes32(salt));
    }

    function record(address owner, uint256 session, uint256 index, PrivacyPool.Trade memory order) internal {
        bytes32 digest = hook.commitmentHash(session, index, order);
        vm.prank(owner);
        hook.commit(session, digest);
    }

    function assertReserves(uint128 ethAmount, uint128 usdcAmount) internal view {
        assertEq(hook.reserveETH(), ethAmount, "ETH reserve");
        assertEq(hook.reserveUSDC(), usdcAmount, "USDC reserve");
        assertEq(manager.balanceOf(address(hook), 0), ethAmount, "pool-funded ETH claims");
        assertEq(
            manager.balanceOf(address(hook), uint256(uint160(address(usdc)))), usdcAmount, "pool-funded USDC claims"
        );
    }
}
