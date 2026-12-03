// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";

/// @notice One ETH/USDC v4 custom-accounting market. Reserves count LP-owned
/// ERC-6909 claims on the PoolManager. Trader escrow is held separately on this hook.
abstract contract PoolMarket is IUnlockCallback {
    IPoolManager public immutable manager;
    address public immutable usdc;
    uint128 public constant MAX_RESERVE = uint128(type(int128).max);
    uint160 public constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;

    uint128 public reserveETH;
    uint128 public reserveUSDC;
    uint128 public capacityETH;
    uint128 public capacityUSDC;
    uint256 public totalShares;
    mapping(address => uint256) public sharesOf;
    bool public initialized;
    bool private entered;

    error WrongPool();
    error OnlyPoolManager();
    error NativeLiquidityDisabled();
    error InvalidLiquidity();
    error InvalidSwap();
    error PriceLimitExceeded();
    error PrivateCapacityExceeded();
    error ReserveOverflow();
    error MarketTransferFailed();
    error Reentered();

    event LiquidityAdded(address indexed provider, uint128 ethIn, uint128 usdcIn, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint128 ethOut, uint128 usdcOut, uint256 shares);
    event PublicSwap(address indexed router, bool ethIn, uint128 amountIn, uint128 amountOut);

    constructor(IPoolManager manager_, address usdc_) {
        if (address(manager_).code.length == 0 || usdc_.code.length == 0) revert WrongPool();
        if ((uint160(address(this)) & Hooks.ALL_HOOK_MASK) != HOOK_FLAGS) {
            revert Hooks.HookAddressNotValid(address(this));
        }
        manager = manager_;
        usdc = usdc_;
    }

    modifier onlyManager() {
        if (msg.sender != address(manager)) revert OnlyPoolManager();
        _;
    }

    modifier nonReentrant() {
        if (entered) revert Reentered();
        entered = true;
        _;
        entered = false;
    }

    receive() external payable onlyManager {}

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(Currency.wrap(address(0)), Currency.wrap(usdc), 0, 1, IHooks(address(this)));
    }

    function beforeInitialize(address, PoolKey calldata key, uint160) external onlyManager returns (bytes4) {
        if (
            initialized || Currency.unwrap(key.currency0) != address(0) || Currency.unwrap(key.currency1) != usdc
                || key.fee != 0 || key.tickSpacing != 1 || address(key.hooks) != address(this)
        ) revert WrongPool();
        initialized = true;
        return IHooks.beforeInitialize.selector;
    }

    function beforeAddLiquidity(address, PoolKey calldata, IPoolManager.ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyManager
        returns (bytes4)
    {
        revert NativeLiquidityDisabled();
    }

    /// @notice After bootstrap, deposit ETH and its proportional USDC value, rounded up to one USDC base unit.
    function addLiquidity(uint128 ethIn, uint128 usdcIn) external payable nonReentrant returns (uint256 shares) {
        if (!initialized || msg.value != ethIn || ethIn == 0 || usdcIn == 0) revert InvalidLiquidity();
        if (totalShares == 0) {
            shares = ethIn;
        } else {
            if (usdcIn != FullMath.mulDivRoundingUp(ethIn, reserveUSDC, reserveETH)) revert InvalidLiquidity();
            shares = FullMath.mulDiv(ethIn, totalShares, reserveETH);
            if (shares == 0) revert InvalidLiquidity();
        }
        _setReserves(uint256(reserveETH) + ethIn, uint256(reserveUSDC) + usdcIn);
        sharesOf[msg.sender] += shares;
        totalShares += shares;
        if (!IERC20Minimal(usdc).transferFrom(msg.sender, address(this), usdcIn)) revert MarketTransferFailed();
        _exchangeClaims(int256(uint256(ethIn)), int256(uint256(usdcIn)));
        emit LiquidityAdded(msg.sender, ethIn, usdcIn, shares);
    }

    function removeLiquidity(uint256 shares) external nonReentrant returns (uint128 ethOut, uint128 usdcOut) {
        if (shares == 0 || shares > sharesOf[msg.sender]) revert InvalidLiquidity();
        ethOut = uint128(FullMath.mulDiv(shares, reserveETH, totalShares));
        usdcOut = uint128(FullMath.mulDiv(shares, reserveUSDC, totalShares));
        if (ethOut == 0 && usdcOut == 0) revert InvalidLiquidity();
        _setReserves(reserveETH - ethOut, reserveUSDC - usdcOut);
        totalShares -= shares;
        sharesOf[msg.sender] -= shares;
        _exchangeClaims(-int256(uint256(ethOut)), -int256(uint256(usdcOut)));
        _pay(msg.sender, ethOut, usdcOut);
        emit LiquidityRemoved(msg.sender, ethOut, usdcOut, shares);
    }

    /// @notice The hook supplies the entire fill. v4 matches its returned delta against the router's delta.
    function beforeSwap(address sender, PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata)
        external
        onlyManager
        nonReentrant
        returns (bytes4, BeforeSwapDelta delta, uint24)
    {
        bool ethIn = params.zeroForOne;
        bool exactInput = params.amountSpecified < 0;
        (uint128 amountIn, uint128 amountOut) = _swapAmounts(ethIn, params.amountSpecified);
        if (ethIn) {
            _setReserves(uint256(reserveETH) + amountIn, reserveUSDC - amountOut);
        } else {
            _setReserves(reserveETH - amountOut, uint256(reserveUSDC) + amountIn);
        }
        _checkPriceLimit(ethIn, params.sqrtPriceLimitX96);
        Currency input = ethIn ? key.currency0 : key.currency1;
        Currency output = ethIn ? key.currency1 : key.currency0;
        manager.mint(address(this), input.toId(), amountIn);
        manager.burn(address(this), output.toId(), amountOut);
        delta = exactInput
            ? toBeforeSwapDelta(int128(amountIn), -int128(amountOut))
            : toBeforeSwapDelta(-int128(amountOut), int128(amountIn));
        emit PublicSwap(sender, ethIn, amountIn, amountOut);
        return (IHooks.beforeSwap.selector, delta, 0);
    }

    function _swapAmounts(bool ethIn, int256 specified) private view returns (uint128, uint128) {
        if (specified == 0 || specified < -int256(uint256(MAX_RESERVE)) || specified > int256(uint256(MAX_RESERVE))) {
            revert InvalidSwap();
        }
        (uint256 reserveIn, uint256 reserveOut) = ethIn ? (reserveETH, reserveUSDC) : (reserveUSDC, reserveETH);
        if (reserveIn == 0 || reserveOut == 0) revert InvalidSwap();
        uint256 input;
        uint256 output;
        if (specified < 0) {
            input = uint256(-specified);
            output = (input * reserveOut) / (reserveIn + input);
        } else {
            output = uint256(specified);
            if (output >= reserveOut) revert InvalidSwap();
            input = FullMath.mulDivRoundingUp(reserveIn, output, reserveOut - output);
        }
        if (input > MAX_RESERVE || output == 0) revert InvalidSwap();
        return (uint128(input), uint128(output));
    }

    /// @dev Compare new USDC/ETH to limit² / 2^192 without losing precision at the boundary.
    function _checkPriceLimit(bool ethIn, uint160 limit) private view {
        if (limit == 0) revert InvalidSwap();
        uint256 scaledUSDC = uint256(reserveUSDC) << 128;
        uint256 spot = scaledUSDC / reserveETH;
        uint256 bound = FullMath.mulDiv(limit, limit, 1 << 64);
        if (spot == bound) {
            // The integral Q128 parts match. Compare the fractional remainders exactly.
            spot = (scaledUSDC % reserveETH) << 64;
            bound = mulmod(limit, limit, 1 << 64) * uint256(reserveETH);
        }
        if ((ethIn && spot < bound) || (!ethIn && spot > bound)) revert PriceLimitExceeded();
    }

    function _checkCapacity(uint256 ethReserve, uint256 usdcReserve, uint256 ethCap, uint256 usdcCap) internal pure {
        if ((ethCap != 0 && ethCap * 10 >= ethReserve) || (usdcCap != 0 && usdcCap * 10 >= usdcReserve)) {
            revert PrivateCapacityExceeded();
        }
    }

    function _setReserves(uint256 ethReserve, uint256 usdcReserve) private {
        if (ethReserve > MAX_RESERVE || usdcReserve > MAX_RESERVE) revert ReserveOverflow();
        _checkCapacity(ethReserve, usdcReserve, capacityETH, capacityUSDC);
        reserveETH = uint128(ethReserve);
        reserveUSDC = uint128(usdcReserve);
    }

    /// @dev Called after verifying all openings, replaying the valid prefix and releasing this session's ceilings.
    function _settleSession(
        address recipient,
        uint128 depositETH,
        uint128 depositUSDC,
        uint128 finalETH,
        uint128 finalUSDC
    ) internal {
        _setReserves(uint256(reserveETH) + depositETH - finalETH, uint256(reserveUSDC) + depositUSDC - finalUSDC);
        _exchangeClaims(
            int256(uint256(depositETH)) - int256(uint256(finalETH)),
            int256(uint256(depositUSDC)) - int256(uint256(finalUSDC))
        );
        _pay(recipient, finalETH, finalUSDC);
    }

    function _exchangeClaims(int256 ethChange, int256 usdcChange) private {
        if (ethChange != 0 || usdcChange != 0) manager.unlock(abi.encode(ethChange, usdcChange));
    }

    /// @dev Positive changes deposit the hook's tokens for claims. Negative changes redeem its own claims.
    function unlockCallback(bytes calldata data) external onlyManager returns (bytes memory) {
        (int256 ethChange, int256 usdcChange) = abi.decode(data, (int256, int256));
        _changeClaim(Currency.wrap(address(0)), ethChange);
        _changeClaim(Currency.wrap(usdc), usdcChange);
        return "";
    }

    function _changeClaim(Currency currency, int256 change) private {
        if (change == 0) return;
        if (change < 0) {
            uint256 amount = uint256(-change);
            manager.burn(address(this), currency.toId(), amount);
            manager.take(currency, address(this), amount);
            return;
        }
        uint256 deposit = uint256(change);
        manager.sync(currency);
        if (currency.isAddressZero()) {
            manager.settle{value: deposit}();
        } else {
            if (!IERC20Minimal(usdc).transfer(address(manager), deposit)) revert MarketTransferFailed();
            manager.settle();
        }
        manager.mint(address(this), currency.toId(), deposit);
    }

    function _pay(address recipient, uint128 ethAmount, uint128 usdcAmount) private {
        if (usdcAmount != 0 && !IERC20Minimal(usdc).transfer(recipient, usdcAmount)) revert MarketTransferFailed();
        if (ethAmount != 0) {
            (bool paid,) = recipient.call{value: ethAmount}("");
            if (!paid) revert MarketTransferFailed();
        }
    }
}
