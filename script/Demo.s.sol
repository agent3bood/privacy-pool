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
        _deploy();
        uint256 alice = _open(ALICE, 2_000 * U, 1 ether);
        uint256 bob = _open(BOB, 16_000 * U, 8 ether);
        PrivacyPool.Trade[] memory trades = new PrivacyPool.Trade[](2);
        // Reproducible local examples only. Real clients must generate a fresh secret random salt per trade.
        trades[0] = PrivacyPool.Trade(false, 2_000 * U, keccak256("demo buy"));
        trades[1] = PrivacyPool.Trade(true, 1 ether, keccak256("demo sell"));
        _commit(alice, 0, trades[0]);
        _expect("ETH reserve after private commitment (wei)", pool.reserveETH(), 110 ether);
        _expect("USDC reserve after private commitment (base units)", pool.reserveUSDC(), 220_000 * U);

        vm.startBroadcast(TRADER);
        token.approve(address(router), 22_000 * U);
        uint128 output = router.swapExactInput(pool.poolKey(), false, 22_000 * U, 10 ether);
        vm.stopBroadcast();
        _expect("Public swap ETH output (wei)", output, 10 ether);
        _commit(alice, 1, trades[1]);

        // With 9 ETH of open capacity this withdrawal would leave exactly 90 ETH.
        uint256 sharesToWithdraw = pool.totalShares() / 10;
        vm.broadcast(LP);
        lp.checkExitIsBlocked(sharesToWithdraw);
        _expect("ETH reserve after rejected LP exit (wei)", pool.reserveETH(), 100 ether);
        console2.log("LP exit rejected at exactly 10%");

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
        vm.broadcast(BOB);
        pool.reveal(bob, new PrivacyPool.Trade[](0));
        _expect("Remaining USDC escrow (base units)", token.balanceOf(address(pool)), 0);
        _expect("Remaining ETH capacity (wei)", pool.capacityETH(), 0);
        _expect("Remaining USDC capacity (base units)", pool.capacityUSDC(), 0);
        console2.log("PrivacyPool", address(pool));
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
        token.mint(ALICE, 2_000 * U);
        token.mint(BOB, 16_000 * U);
        token.mint(TRADER, 22_000 * U);
        vm.stopBroadcast();
    }

    function _open(address trader, uint128 deposit, uint128 ethCeiling) private returns (uint256 id) {
        vm.startBroadcast(trader);
        token.approve(address(pool), deposit);
        id = pool.openSession(deposit, ethCeiling, deposit);
        vm.stopBroadcast();
    }

    function _commit(uint256 session, uint256 index, PrivacyPool.Trade memory trade) private {
        bytes32 hash = pool.commitmentHash(session, index, trade);
        vm.broadcast(ALICE);
        pool.commit(session, hash);
    }

    function _expect(string memory label, uint256 actual, uint256 expected) private pure {
        console2.log(label);
        console2.log("  expected", expected);
        console2.log("  actual  ", actual);
        require(actual == expected, label);
    }
}
