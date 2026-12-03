// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IERC20Minimal} from "@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol";
import {PoolMarket} from "./PoolMarket.sol";

/// @notice Commit hidden spot trades against the one market served by this hook.
/// @dev A future pause could gate openSession and commit. Reveals must remain available
/// so traders can withdraw and release their sessions' outstanding capacity.
contract PrivacyPool is PoolMarket {
    uint256 public constant TRADING_WINDOW = 24 hours;
    uint256 public constant MAX_COMMITS = 64;

    struct Trade {
        bool sellETH;
        uint128 amountIn;
        bytes32 salt;
    }

    struct Session {
        address owner;
        uint64 openedAt;
        bool closed;
        uint128 depositETH;
        uint128 depositUSDC;
        uint128 ceilingETH;
        uint128 ceilingUSDC;
    }

    struct Commitment {
        bytes32 hash;
        uint128 reserveETH;
        uint128 reserveUSDC;
    }

    struct Balances {
        uint128 eth;
        uint128 usdc;
    }

    uint256 public sessionCount;
    mapping(uint256 id => Session) public sessions;
    mapping(uint256 id => Commitment[]) public commitments;

    error InvalidDeposit();
    error InvalidCeiling();
    error NoPoolQuote();
    error UnauthorizedSession();
    error SessionClosed();
    error CommitWindowClosed();
    error CommitLimitReached();
    error InvalidReveal();

    event SessionOpened(
        uint256 indexed id,
        address indexed owner,
        uint128 depositETH,
        uint128 depositUSDC,
        uint128 ceilingETH,
        uint128 ceilingUSDC
    );
    event TradeCommitted(
        uint256 indexed id, uint256 indexed index, bytes32 hash, uint128 reserveETH, uint128 reserveUSDC
    );
    event SessionSettled(uint256 indexed id, uint256 filled, uint128 payoutETH, uint128 payoutUSDC);

    constructor(IPoolManager manager_, address usdc_) PoolMarket(manager_, usdc_) {}

    /// @param ceilingETH Maximum running ETH draw above the session's original ETH deposit.
    /// @param ceilingUSDC Maximum running USDC draw above the session's original USDC deposit.
    function openSession(uint128 depositUSDC, uint128 ceilingETH, uint128 ceilingUSDC)
        external
        payable
        nonReentrant
        returns (uint256 id)
    {
        if (msg.value > type(uint128).max || (msg.value == 0 && depositUSDC == 0)) revert InvalidDeposit();
        uint128 depositETH = uint128(msg.value);
        uint256 ethReserve = reserveETH;
        uint256 usdcReserve = reserveUSDC;
        if (ethReserve == 0 || usdcReserve == 0) revert NoPoolQuote();

        // Reserve ratios already account for the difference between wei and USDC base units.
        if (
            ceilingETH > uint256(depositETH) + uint256(depositUSDC) * ethReserve / usdcReserve
                || ceilingUSDC > uint256(depositUSDC) + uint256(depositETH) * usdcReserve / ethReserve
                || uint256(depositETH) + ceilingETH > type(uint128).max
                || uint256(depositUSDC) + ceilingUSDC > type(uint128).max
        ) revert InvalidCeiling();

        uint256 newEthCapacity = uint256(capacityETH) + ceilingETH;
        uint256 newUsdcCapacity = uint256(capacityUSDC) + ceilingUSDC;
        _checkCapacity(ethReserve, usdcReserve, newEthCapacity, newUsdcCapacity);
        capacityETH = uint128(newEthCapacity);
        capacityUSDC = uint128(newUsdcCapacity);

        if (depositUSDC != 0 && !IERC20Minimal(usdc).transferFrom(msg.sender, address(this), depositUSDC)) {
            revert InvalidDeposit();
        }
        id = ++sessionCount;
        sessions[id] = Session({
            owner: msg.sender,
            openedAt: uint64(block.timestamp),
            closed: false,
            depositETH: depositETH,
            depositUSDC: depositUSDC,
            ceilingETH: ceilingETH,
            ceilingUSDC: ceilingUSDC
        });
        emit SessionOpened(id, msg.sender, depositETH, depositUSDC, ceilingETH, ceilingUSDC);
    }

    function commitCount(uint256 id) external view returns (uint256) {
        return commitments[id].length;
    }

    /// @notice Encode this locally before broadcasting only its hash in a commit.
    function commitmentHash(uint256 id, uint256 index, Trade memory trade) public view returns (bytes32) {
        return keccak256(
            abi.encode(
                block.chainid, address(this), sessions[id].owner, id, index, trade.sellETH, trade.amountIn, trade.salt
            )
        );
    }

    function commit(uint256 id, bytes32 hash) external nonReentrant {
        Session storage session = _ownedOpenSession(id);
        if (block.timestamp >= uint256(session.openedAt) + TRADING_WINDOW) revert CommitWindowClosed();
        uint256 index = commitments[id].length;
        if (index >= MAX_COMMITS) revert CommitLimitReached();
        uint128 ethReserve = reserveETH;
        uint128 usdcReserve = reserveUSDC;
        if (ethReserve == 0 || usdcReserve == 0) revert NoPoolQuote();
        commitments[id].push(Commitment({hash: hash, reserveETH: ethReserve, reserveUSDC: usdcReserve}));
        emit TradeCommitted(id, index, hash, ethReserve, usdcReserve);
    }

    /// @notice A malformed opening anywhere leaves the session locked. An unfillable
    ///         economic trade stops the replay and pays everything earned up to that point.
    function reveal(uint256 id, Trade[] calldata trades)
        external
        nonReentrant
        returns (uint256 filled, uint128 payoutETH, uint128 payoutUSDC)
    {
        Session storage session = _ownedOpenSession(id);
        Commitment[] storage log = commitments[id];
        if (trades.length != log.length) revert InvalidReveal();
        for (uint256 i; i < trades.length; ++i) {
            if (commitmentHash(id, i, trades[i]) != log[i].hash) revert InvalidReveal();
        }

        Balances memory balance = Balances({eth: session.depositETH, usdc: session.depositUSDC});
        for (; filled < trades.length; ++filled) {
            if (!_applyTrade(session, balance, trades[filled], log[filled])) break;
        }

        session.closed = true;
        capacityETH -= session.ceilingETH;
        capacityUSDC -= session.ceilingUSDC;
        _settleSession(session.owner, session.depositETH, session.depositUSDC, balance.eth, balance.usdc);
        emit SessionSettled(id, filled, balance.eth, balance.usdc);
        return (filled, balance.eth, balance.usdc);
    }

    function _ownedOpenSession(uint256 id) private view returns (Session storage session) {
        session = sessions[id];
        if (session.owner != msg.sender) revert UnauthorizedSession();
        if (session.closed) revert SessionClosed();
    }

    function _applyTrade(
        Session storage session,
        Balances memory balance,
        Trade calldata trade,
        Commitment storage quote
    ) private view returns (bool) {
        uint256 input = trade.amountIn;
        if (input == 0) return false;
        uint256 ethBalance = balance.eth;
        uint256 usdcBalance = balance.usdc;
        uint256 output;
        if (trade.sellETH) {
            if (input > ethBalance) return false;
            output = input * quote.reserveUSDC / quote.reserveETH;
            ethBalance -= input;
            usdcBalance += output;
        } else {
            if (input > usdcBalance) return false;
            output = input * quote.reserveETH / quote.reserveUSDC;
            usdcBalance -= input;
            ethBalance += output;
        }
        if (output == 0) return false;

        // The trader's balance minus their initial escrow is precisely the pool's net outflow.
        // Adding opening escrow to each bound avoids signed arithmetic and carries prior fills
        // forward when checking both the historical snapshot and the current pool inventory.
        if (!_canSettleAsset(ethBalance, session.depositETH, session.ceilingETH, quote.reserveETH, reserveETH)) {
            return false;
        }
        if (!_canSettleAsset(usdcBalance, session.depositUSDC, session.ceilingUSDC, quote.reserveUSDC, reserveUSDC)) {
            return false;
        }

        // Admission ensures that opening escrow plus the approved ceiling fits in 128 bits.
        balance.eth = uint128(ethBalance);
        balance.usdc = uint128(usdcBalance);
        return true;
    }

    function _canSettleAsset(
        uint256 resultingBalance,
        uint256 deposit,
        uint256 ceiling,
        uint256 historical,
        uint256 live
    ) private pure returns (bool) {
        return resultingBalance <= deposit + ceiling && resultingBalance <= deposit + historical
            && resultingBalance <= deposit + live && deposit + live - resultingBalance <= MAX_RESERVE;
    }
}
