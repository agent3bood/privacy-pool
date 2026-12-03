// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolFixture} from "./PoolFixture.sol";
import {PrivacyPool} from "../src/PrivacyPool.sol";

contract PrivateSessionsTest is PoolFixture {
    function testHistoricalRoundTripAndIndependentEscrow() public {
        uint256 id = openAlice();
        uint256 bob = open(BOB, 1_000 * USD, 0.5 ether, 1_000 * USD);
        uint256 bobUSDC = usdc.balanceOf(BOB);
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](2);
        orders[0] = trade(false, 2_000 * USD, 11);
        orders[1] = trade(true, 1 ether, 22);
        record(ALICE, id, 0, orders[0]);
        assertReserves(110 ether, 220_000 * USD);
        router.swapExactInput(key, false, 22_000 * USD, 10 ether);
        record(ALICE, id, 1, orders[1]);
        assertReserves(100 ether, 242_000 * USD);
        (bytes32 hash, uint128 ethAtCommit, uint128 usdcAtCommit) = hook.commitments(id, 0);
        assertEq(hash, hook.commitmentHash(id, 0, orders[0]));
        assertEq(ethAtCommit, 110 ether);
        assertEq(usdcAtCommit, 220_000 * USD);
        (, ethAtCommit, usdcAtCommit) = hook.commitments(id, 1);
        assertEq(ethAtCommit, 100 ether);
        assertEq(usdcAtCommit, 242_000 * USD);

        uint256 aliceUSDC = usdc.balanceOf(ALICE);
        vm.prank(ALICE);
        (uint256 fills, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(fills, 2);
        assertEq(ethOut, 0);
        assertEq(usdcOut, 2_420 * USD);
        assertEq(usdc.balanceOf(ALICE), aliceUSDC + 2_420 * USD);
        assertReserves(100 ether, 241_580 * USD);
        assertEq(hook.capacityETH(), 0.5 ether);
        assertEq(hook.capacityUSDC(), 1_000 * USD);

        vm.expectRevert(PrivacyPool.SessionClosed.selector);
        vm.prank(ALICE);
        hook.reveal(id, orders);
        vm.prank(BOB);
        hook.reveal(bob, new PrivacyPool.Trade[](0));
        assertEq(usdc.balanceOf(BOB), bobUSDC + 1_000 * USD);
        assertEq(hook.capacityETH(), 0);
        assertEq(hook.capacityUSDC(), 0);

        // The next public swap prices from the reserves left after paying Alice's gain.
        uint128 expected = uint128(uint256(USD) * 100 ether / (241_580 * USD + USD));
        assertEq(router.swapExactInput(key, false, USD, expected), expected);
        assertReserves(100 ether - expected, 241_581 * USD);
    }

    function testRepeatedRoundTripsReuseCapacityWithoutVolumeAccounting() public {
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](12);
        for (uint256 i; i < orders.length; ++i) {
            bool sellETH = i % 2 == 1;
            orders[i] = trade(sellETH, sellETH ? uint128(1 ether) : 2_000 * USD, i + 1);
            record(ALICE, id, i, orders[i]);
        }
        vm.prank(ALICE);
        (uint256 filled, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(filled, 12);
        assertEq(ethOut, 0);
        assertEq(usdcOut, 2_000 * USD);
        assertReserves(110 ether, 220_000 * USD);
    }

    function testDustThatRoundsToZeroStopsWithoutConsumingInput() public {
        vm.prank(ALICE);
        uint256 id = hook.openSession{value: 1 ether}(0, 1 ether, 2_000 * USD);
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](1);
        orders[0] = trade(true, 1, 1);
        record(ALICE, id, 0, orders[0]);
        vm.prank(ALICE);
        (uint256 filled, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(filled, 0);
        assertEq(ethOut, 1 ether);
        assertEq(usdcOut, 0);
        assertReserves(110 ether, 220_000 * USD);
    }

    function testFirstOverspendTruncatesWithoutPartialFillOrLaterTrades() public {
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](3);
        orders[0] = trade(false, 1_000 * USD, 1);
        orders[1] = trade(true, 0.6 ether, 2);
        orders[2] = trade(true, 0.5 ether, 3);
        for (uint256 i; i < orders.length; ++i) {
            record(ALICE, id, i, orders[i]);
        }

        uint256 ethBefore = ALICE.balance;
        vm.prank(ALICE);
        (uint256 filled, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(filled, 1);
        assertEq(ethOut, 0.5 ether);
        assertEq(usdcOut, 1_000 * USD);
        assertEq(ALICE.balance, ethBefore + 0.5 ether);
        assertReserves(109.5 ether, 221_000 * USD);
    }

    function testWrongFinalOpeningLeavesWholeSessionLockedEvenAfterOverspend() public {
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](3);
        orders[0] = trade(false, 1_000 * USD, 1);
        orders[1] = trade(true, 0.6 ether, 2);
        orders[2] = trade(false, USD, 3);
        for (uint256 i; i < orders.length; ++i) {
            record(ALICE, id, i, orders[i]);
        }
        orders[2].salt = bytes32(uint256(4));

        vm.expectRevert(PrivacyPool.InvalidReveal.selector);
        vm.prank(ALICE);
        hook.reveal(id, orders);
        assertReserves(110 ether, 220_000 * USD);
        assertEq(hook.capacityUSDC(), 2_000 * USD);
        assertEq(hook.commitCount(id), 3);
        orders[2].salt = bytes32(uint256(3));
        vm.prank(ALICE);
        (uint256 filled,,) = hook.reveal(id, orders);
        assertEq(filled, 1);
    }

    function testLaterTradeCannotRescueNetDrawBreach() public {
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](3);
        orders[0] = trade(false, 1_000 * USD, 1); // +0.5 ETH.
        record(ALICE, id, 0, orders[0]);
        router.swapExactInput{value: 110 ether}(key, true, 110 ether, 110_000 * USD);
        orders[1] = trade(false, 500 * USD, 2); // Could afford another 1 ETH at 500, but would exceed the 1 ETH ceiling.
        orders[2] = trade(true, 1 ether, 3);
        record(ALICE, id, 1, orders[1]);
        record(ALICE, id, 2, orders[2]);
        vm.prank(ALICE);
        (uint256 filled, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(filled, 1);
        assertEq(ethOut, 0.5 ether);
        assertEq(usdcOut, 1_000 * USD);
        assertReserves(219.5 ether, 111_000 * USD);
    }

    function testCommitDeadlineAndLateReveal() public {
        uint256 start = block.timestamp;
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](1);
        orders[0] = trade(false, 1_000 * USD, 1);
        vm.warp(start + 24 hours - 1);
        record(ALICE, id, 0, orders[0]);
        vm.warp(start + 24 hours);
        vm.expectRevert(PrivacyPool.CommitWindowClosed.selector);
        vm.prank(ALICE);
        hook.commit(id, keccak256("late"));
        vm.warp(start + 90 days);
        assertEq(hook.capacityETH(), 1 ether);
        vm.prank(ALICE);
        (uint256 filled, uint128 ethOut,) = hook.reveal(id, orders);
        assertEq(filled, 1);
        assertEq(ethOut, 0.5 ether);
        assertEq(hook.capacityETH(), 0);
    }

    function testOwnerSessionAndIndexBindTheOrderedReveal() public {
        uint256 id = openAlice();
        uint256 other = open(ALICE, 1_000 * USD, 0.5 ether, 1_000 * USD);
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](2);
        orders[0] = trade(false, USD, 12);
        orders[1] = trade(false, 2 * USD, 13);
        assertNotEq(hook.commitmentHash(id, 0, orders[0]), hook.commitmentHash(other, 0, orders[0]));
        assertNotEq(hook.commitmentHash(id, 0, orders[0]), hook.commitmentHash(id, 1, orders[0]));
        vm.expectRevert(PrivacyPool.UnauthorizedSession.selector);
        vm.prank(BOB);
        hook.commit(id, bytes32(uint256(1)));
        record(ALICE, id, 0, orders[0]);
        record(ALICE, id, 1, orders[1]);
        vm.expectRevert(PrivacyPool.UnauthorizedSession.selector);
        vm.prank(BOB);
        hook.reveal(id, orders);
        vm.expectRevert(PrivacyPool.InvalidReveal.selector);
        vm.prank(ALICE);
        hook.reveal(id, new PrivacyPool.Trade[](0));
        (orders[0], orders[1]) = (orders[1], orders[0]);
        vm.expectRevert(PrivacyPool.InvalidReveal.selector);
        vm.prank(ALICE);
        hook.reveal(id, orders);
    }

    function testFuzz_OpeningQuoteAndConservation(uint64 rawAmount) public {
        uint128 amount = uint128(bound(rawAmount, 1, 2_000 * USD));
        uint256 id = openAlice();
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](1);
        orders[0] = trade(false, amount, 33);
        record(ALICE, id, 0, orders[0]);
        vm.prank(ALICE);
        (, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        assertEq(ethOut, uint256(amount) * 1 ether / (2_000 * USD));
        assertEq(usdcOut + amount, 2_000 * USD);
        assertReserves(110 ether - ethOut, 220_000 * USD + amount);
    }
}
