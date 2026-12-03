// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PrivacyPool} from "../src/PrivacyPool.sol";
import {PoolMarket} from "../src/PoolMarket.sol";
import {HookFactory, LocalSwapRouter, TestUSDC} from "./helpers/LocalFixtures.sol";

/// @dev Holds the demo LP shares so an expected rejection can be observed in a successful transaction.
contract DemoLP {
    PrivacyPool public immutable pool;
    address private immutable owner;

    constructor(PrivacyPool pool_) {
        pool = pool_;
        owner = msg.sender;
    }

    function seed(TestUSDC token, uint128 amount) external payable {
        require(msg.sender == owner);
        token.approve(address(pool), amount);
        pool.addLiquidity{value: msg.value}(uint128(msg.value), amount);
    }

    function checkExitIsBlocked(uint256 shares) external {
        require(msg.sender == owner);
        try pool.removeLiquidity(shares) {
            revert("LP exit unexpectedly succeeded");
        } catch (bytes memory reason) {
            require(bytes4(reason) == PoolMarket.PrivateCapacityExceeded.selector, "unexpected rejection");
        }
    }

    receive() external payable {}
}

contract Demo is Script {
    error UnexpectedDemoResult(string check, uint256 expected, uint256 actual);

    // Public, unlocked accounts from a fresh default Anvil node.
    address private constant LP = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
    address private constant ALICE = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address private constant BOB = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    address private constant TRADER = 0x90F79bf6EB2c4f870365E785982E1f101E93b906;
    uint128 private constant U = 1e6;
    PrivacyPool private pool;
    TestUSDC private token;
    LocalSwapRouter private router;
    DemoLP private lp;

    function run() external {
        require(block.chainid == 31337, "use a local Anvil chain");
        console2.log("Private trading on Uniswap v4");
        console2.log("Watch Alice's wallet through two trades. Can you tell how much she spent before she checks out?");

        _scene("Meet the pool");
        _deploy();
        _expect("Opening ETH reserves", pool.reserveETH(), 110 ether);
        _expect("Opening USDC reserves", pool.reserveUSDC(), 220_000 * U);
        console2.log("At those reserves, one ETH is worth 2,000 USDC.");
        console2.log("Public traders use Uniswap's PoolManager. Private traders commit through our hook.");
        console2.log(
            "Both use the same liquidity. For this demo only, public swaps and private fills pay zero trading fees."
        );

        _scene("Alice and Bob open sessions");
        uint256 alice = _open("Alice", ALICE, 2_000 * U, 1 ether);
        uint256 bob = _open("Bob", BOB, 16_000 * U, 8 ether);
        _expect("USDC held in escrow", token.balanceOf(address(pool)), 18_000 * U);
        _expect("Open ETH capacity", pool.capacityETH(), 9 ether);
        _expect("Open USDC capacity", pool.capacityUSDC(), 18_000 * U);
        console2.log("Anyone can see these deposits. Their 18,000 USDC stays in escrow, separate from the LP funds.");
        console2.log("Alice can draw up to 1 ETH from the pool and Bob up to 8. Remember that 9 ETH for later.");

        PrivacyPool.Trade[] memory trades = new PrivacyPool.Trade[](2);
        // Reproducible local examples only. Real clients must generate a fresh secret random salt per trade.
        trades[0] = PrivacyPool.Trade(false, 2_000 * U, keccak256("demo buy"));
        trades[1] = PrivacyPool.Trade(true, 1 ether, keccak256("demo sell"));

        _scene("Watch what the chain sees");
        bytes32 firstHash = _commit(alice, 0, trades[0]);
        _expectSnapshot(alice, 0, 110 ether, 220_000 * U);
        _expect("ETH reserve after private commitment (wei)", pool.reserveETH(), 110 ether);
        _expect("USDC reserve after private commitment (base units)", pool.reserveUSDC(), 220_000 * U);
        _tx("Alice", ALICE, "PrivacyPool.commit");
        console2.log("Alice sends her first trade as a salted hash. This is what the hook stored.");
        console2.log("Commitment hash", vm.toString(firstHash));
        console2.log("Anyone can see Alice's address, when she committed, and the quote of 2,000 USDC per ETH.");
        console2.log("She deposited only USDC, so her first valid trade buys ETH. How much did she choose to spend?");
        console2.log("The pool still holds 110 ETH and 220,000 USDC. Alice's commitment moved zero tokens.");

        vm.startBroadcast(TRADER);
        token.approve(address(router), 22_000 * U);
        _tx("Public trader", TRADER, "TestUSDC.approve");
        console2.log("The public trader approves the swap router to spend 22,000 USDC.");
        uint128 output = router.swapExactInput(pool.poolKey(), false, 22_000 * U, 10 ether);
        vm.stopBroadcast();
        _expect("Public swap ETH output (wei)", output, 10 ether);
        _tx("Public trader", TRADER, "LocalSwapRouter.swapExactInput");
        console2.log("The public trader spends that 22,000 USDC and receives 10 ETH. We can see both amounts.");
        console2.log("The pool now holds 100 ETH and 242,000 USDC. Its new quote is 2,420 USDC per ETH.");
        bytes32 secondHash = _commit(alice, 1, trades[1]);
        _expectSnapshot(alice, 1, 100 ether, 242_000 * U);
        _tx("Alice", ALICE, "PrivacyPool.commit");
        console2.log("Alice sends her second commitment. The hook records the new quote with this hash.");
        console2.log("Commitment hash", vm.toString(secondHash));
        console2.log("We have two prices and two hashes. We still haven't opened either trade.");

        _scene("Can the liquidity provider withdraw?");
        // With 9 ETH of open capacity this withdrawal would leave exactly 90 ETH.
        uint256 sharesToWithdraw = pool.totalShares() / 10;
        console2.log("I'll try to withdraw a tenth of the LP shares. That would take out 10 ETH and leave 90.");
        console2.log("Alice and Bob still have 9 ETH of capacity between them. Nine out of 90 is exactly 10%.");
        vm.broadcast(LP);
        lp.checkExitIsBlocked(sharesToWithdraw);
        _expect("ETH reserve after rejected LP exit (wei)", pool.reserveETH(), 100 ether);
        _expect("USDC reserve after rejected LP exit", pool.reserveUSDC(), 242_000 * U);
        _tx("LP", LP, "DemoLP.checkExitIsBlocked");
        console2.log("The LP's demo transaction succeeds because it catches the withdrawal rejection.");
        console2.log("The hook blocked the exit at exactly 10%. The LP received nothing.");
        console2.log("All 100 ETH and 242,000 USDC are still in the pool.");

        _scene("Alice reveals both trades");
        console2.log("Alice can commit for 24 hours. She can check out now or reveal later to claim her funds.");
        console2.log(
            "If a trade spends more than she has, replay stops there and she keeps the result of the earlier trades."
        );
        vm.broadcast(ALICE);
        (uint256 filled, uint128 ethOut, uint128 usdcOut) = pool.reveal(alice, trades);
        _expect("Alice's trades filled", filled, 2);
        _expect("Alice's ETH payout (wei)", ethOut, 0);
        _expect("Alice's USDC payout (base units)", usdcOut, 2_420 * U);
        _expect("Alice's USDC wallet balance (base units)", token.balanceOf(ALICE), 2_420 * U);
        _expect("LP ETH remaining (wei)", pool.reserveETH(), 100 ether);
        _expect("LP USDC remaining (base units)", pool.reserveUSDC(), 241_580 * U);
        _expect("Only Bob's ETH capacity remains (wei)", pool.capacityETH(), 8 ether);
        _expect("Only Bob's USDC capacity remains (base units)", pool.capacityUSDC(), 16_000 * U);
        _tx("Alice", ALICE, "PrivacyPool.reveal");
        console2.log("Alice submits both trades and their secrets in this single transaction.");
        console2.log("Now we can read her trades. First she spent 2,000 USDC to buy 1 ETH.");
        console2.log(
            "Then she sold that same ETH for 2,420 USDC. Each trade used the price recorded when she committed."
        );
        console2.log("The hook checked every opening and replayed the trades in order. Both filled in one checkout.");
        console2.log("Alice's wallet now holds 2,420 USDC. That's her original 2,000 plus 420 earned from the pool.");
        console2.log(
            "Only that 420 counts against her USDC ceiling. The pool still has 100 ETH, and its USDC fell to 241,580."
        );

        _scene("Close the last session");
        console2.log("Alice's capacity is released. Only Bob's 8 ETH and 16,000 USDC of capacity remain.");
        vm.broadcast(BOB);
        pool.reveal(bob, new PrivacyPool.Trade[](0));
        _expect("Bob's returned USDC", token.balanceOf(BOB), 16_000 * U);
        _expect("Remaining USDC escrow (base units)", token.balanceOf(address(pool)), 0);
        _expect("Remaining ETH capacity (wei)", pool.capacityETH(), 0);
        _expect("Remaining USDC capacity (base units)", pool.capacityUSDC(), 0);
        _tx("Bob", BOB, "PrivacyPool.reveal");
        console2.log("Bob reveals an empty list. He gets all 16,000 USDC back. Escrow and open capacity are both zero.");
        console2.log("A copy trader following Alice's wallet can finally read the exact sizes of her trades.");
        console2.log("By then, the pool has already recorded both of Alice's prices.");
        console2.log(
            "In a future version, traders could pay LPs an extra fee to keep their trade sizes private until checkout."
        );
    }

    function _deploy() private {
        vm.startBroadcast(LP);
        IPoolManager manager = new PoolManager(LP);
        token = new TestUSDC();
        HookFactory factory = new HookFactory();
        vm.stopBroadcast();
        (bytes32 salt,) = factory.findSalt(manager, address(token));
        vm.startBroadcast(LP);
        pool = factory.deployWithSalt(manager, address(token), salt);
        manager.initialize(pool.poolKey(), 1 << 96);
        router = new LocalSwapRouter(manager);
        lp = new DemoLP(pool);
        token.mint(address(lp), 220_000 * U);
        lp.seed{value: 110 ether}(token, 220_000 * U);
        _tx("LP", LP, "DemoLP.seed");
        console2.log("I fund the pool as its liquidity provider, putting in 110 ETH and 220,000 USDC.");
        token.mint(ALICE, 2_000 * U);
        token.mint(BOB, 16_000 * U);
        token.mint(TRADER, 22_000 * U);
        vm.stopBroadcast();
    }

    function _open(string memory name, address trader, uint128 deposit, uint128 ethCeiling)
        private
        returns (uint256 id)
    {
        vm.startBroadcast(trader);
        token.approve(address(pool), deposit);
        _tx(name, trader, "TestUSDC.approve");
        console2.log(string.concat(name, " gives the hook permission to spend ", vm.toString(deposit / U), " USDC."));
        console2.log("This is an allowance. The USDC is still in the wallet.");
        id = pool.openSession(deposit, ethCeiling, deposit);
        vm.stopBroadcast();
        _tx(name, trader, "PrivacyPool.openSession");
        console2.log(
            string.concat(
                name,
                " now deposits ",
                vm.toString(deposit / U),
                " USDC into escrow and opens session ",
                vm.toString(id),
                "."
            )
        );
    }

    function _commit(uint256 session, uint256 index, PrivacyPool.Trade memory trade) private returns (bytes32 hash) {
        hash = pool.commitmentHash(session, index, trade);
        vm.broadcast(ALICE);
        pool.commit(session, hash);
    }

    /// @dev The presenter pairs these labels with receipts after a successful broadcast.
    function _tx(string memory name, address sender, string memory method) private pure {
        console2.log(string.concat("TX | ", name, " | ", vm.toString(sender), " | ", method));
    }

    function _expectSnapshot(uint256 session, uint256 index, uint128 ethReserve, uint128 usdcReserve) private view {
        (, uint128 recordedETH, uint128 recordedUSDC) = pool.commitments(session, index);
        _expect("ETH in commitment snapshot", recordedETH, ethReserve);
        _expect("USDC in commitment snapshot", recordedUSDC, usdcReserve);
    }

    function _scene(string memory title) private pure {
        console2.log("");
        console2.log(string.concat("--- ", title, " ---"));
    }

    function _expect(string memory label, uint256 actual, uint256 expected) private pure {
        if (actual != expected) revert UnexpectedDemoResult(label, expected, actual);
    }
}
