// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "solmate/src/tokens/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PrivacyPool} from "../../src/PrivacyPool.sol";

/// @dev Local test currency. Anyone may mint it.
contract TestUSDC is ERC20("Test USDC", "tUSDC", 6) {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev A v4 hook address advertises its callbacks in its low 14 bits.
contract HookFactory {
    uint160 private constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

    function findSalt(IPoolManager manager, address usdc) public view returns (bytes32 salt, address predicted) {
        bytes32 codeHash = keccak256(abi.encodePacked(type(PrivacyPool).creationCode, abi.encode(manager, usdc)));
        for (uint256 i = 0;; i++) {
            salt = bytes32(i);
            predicted =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, codeHash)))));
            if (uint160(predicted) & Hooks.ALL_HOOK_MASK == FLAGS && predicted.code.length == 0) {
                return (salt, predicted);
            }
        }
    }

    function deployWithSalt(IPoolManager manager, address usdc, bytes32 salt) public returns (PrivacyPool) {
        return new PrivacyPool{salt: salt}(manager, usdc);
    }

    function deploy(IPoolManager manager, address usdc) external returns (PrivacyPool) {
        (bytes32 salt,) = findSalt(manager, usdc);
        return deployWithSalt(manager, usdc, salt);
    }
}

/// @dev Minimal exact-input router used by the demo and integration tests.
contract LocalSwapRouter is IUnlockCallback {
    IPoolManager public immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function swapExactInput(PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut)
        external
        payable
        returns (uint128 amountOut)
    {
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        require(amountIn > 0 && msg.value == (Currency.unwrap(input) == address(0) ? amountIn : 0), "invalid input");
        amountOut = abi.decode(manager.unlock(abi.encode(msg.sender, key, zeroForOne, amountIn, minOut)), (uint128));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(manager), "only manager");
        (address payer, PoolKey memory key, bool zeroForOne, uint128 amountIn, uint128 minOut) =
            abi.decode(data, (address, PoolKey, bool, uint128, uint128));
        BalanceDelta delta = manager.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(uint256(amountIn)),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        int128 inDelta = zeroForOne ? delta.amount0() : delta.amount1();
        int128 outDelta = zeroForOne ? delta.amount1() : delta.amount0();
        require(
            int256(inDelta) == -int256(uint256(amountIn)) && outDelta > 0 && uint128(outDelta) >= minOut, "bad fill"
        );
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        if (Currency.unwrap(input) == address(0)) {
            manager.settle{value: amountIn}();
        } else {
            manager.sync(input);
            require(
                IERC20Minimal(Currency.unwrap(input)).transferFrom(payer, address(manager), amountIn), "transfer failed"
            );
            manager.settle();
        }
        manager.take(zeroForOne ? key.currency1 : key.currency0, payer, uint128(outDelta));
        return abi.encode(uint128(outDelta));
    }
}
