// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolFixture} from "./PoolFixture.sol";
import {PrivacyPool} from "../src/PrivacyPool.sol";

/// Build the history in setUp, ahead of the separately metered checkout call.
contract CheckoutGasTest is PoolFixture {
    enum History {
        Buys,
        Alternating,
        Sells
    }

    uint256 internal buySession;
    uint256 internal mixedSession;
    uint256 internal sellSession;
    uint256 internal count;
    uint256 internal constant CHECKOUT_BUDGET = 3_000_000;

    function setUp() public override {
        super.setUp();
        buySession = openAlice();
        mixedSession = openAlice();
        vm.startPrank(BOB);
        usdc.transfer(address(this), usdc.balanceOf(BOB));
        sellSession = hook.openSession{value: 1 ether}(0, 1 ether, 2_000 * USD);
        vm.stopPrank();
        count = hook.MAX_COMMITS();
        for (uint256 i; i < count; ++i) {
            record(ALICE, buySession, i, gasOrder(i, History.Buys));
            record(ALICE, mixedSession, i, gasOrder(i, History.Alternating));
            record(BOB, sellSession, i, gasOrder(i, History.Sells));
            // The following iteration must snapshot a different pool state.
            router.swapExactInput(key, false, USD, 0);
        }
    }

    function gasOrder(uint256 i, History history) internal pure returns (PrivacyPool.Trade memory order) {
        bool sellETH = history == History.Sells || (history == History.Alternating && i % 2 == 1);
        order = PrivacyPool.Trade({
            sellETH: sellETH,
            amountIn: sellETH ? uint128(0.0001 ether) : USD,
            salt: keccak256(abi.encode("checkout-benchmark", i))
        });
    }

    function revealHistory(uint256 id, History history) internal {
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](count);
        for (uint256 i; i < count; ++i) {
            orders[i] = gasOrder(i, history);
        }
        uint256 calldataSize = abi.encodeCall(hook.reveal, (id, orders)).length;
        vm.prank(history == History.Sells ? BOB : ALICE);
        uint256 startGas = gasleft();
        (uint256 fills, uint128 ethOut, uint128 usdcOut) = hook.reveal(id, orders);
        uint256 executionGas = startGas - gasleft();
        // Charge every calldata byte at the Cancun nonzero-byte price for a conservative bound.
        // Include the transaction base cost and ignore any storage refunds.
        uint256 grossGas = executionGas + 21_000 + 16 * calldataSize;
        emit log_named_uint("all-fill checkout execution gas", executionGas);
        emit log_named_uint("checkout calldata bytes", calldataSize);
        emit log_named_uint("gross transaction gas upper bound", grossGas);
        assertEq(fills, count);
        assertGt(ethOut, 0);
        assertGt(usdcOut, 0);
        assertLt(grossGas, CHECKOUT_BUDGET);
    }

    function testFullBuyHistoryFitsCheckoutBudget() public {
        revealHistory(buySession, History.Buys);
    }

    function testFullAlternatingHistoryFitsCheckoutBudget() public {
        revealHistory(mixedSession, History.Alternating);
    }

    function testFullSellHistoryCreatesRecipientUSDCBalanceWithinBudget() public {
        revealHistory(sellSession, History.Sells);
    }

    function testExtraCommitIsDeclinedAndFullSessionStillReveals() public {
        vm.expectRevert(PrivacyPool.CommitLimitReached.selector);
        vm.prank(ALICE);
        hook.commit(buySession, keccak256("one too many"));
        assertEq(hook.commitCount(buySession), count);
        revealHistory(buySession, History.Buys);
    }

    function testBadLastOpeningAtMaximumCanBeCorrected() public {
        PrivacyPool.Trade[] memory orders = new PrivacyPool.Trade[](count);
        for (uint256 i; i < count; ++i) {
            orders[i] = gasOrder(i, History.Alternating);
        }
        orders[count - 1].salt = keccak256("wrong");
        uint128 reserved = hook.capacityUSDC();
        vm.expectRevert(PrivacyPool.InvalidReveal.selector);
        vm.prank(ALICE);
        hook.reveal(mixedSession, orders);
        assertEq(hook.capacityUSDC(), reserved);
        revealHistory(mixedSession, History.Alternating);
    }
}
