# Uniswap v4 privacy pool

A trader can use this Uniswap v4 ETH/USDC pool to keep trade sizes private until checkout. Someone following the trader’s wallet can see the deposit and when each commitment lands. The commitment gives them no exact amount to copy while the session is open. At checkout, the trader reveals the orders together, and the hook settles each valid trade at the pool price recorded when the trader committed. Public swaps and private payouts use the same LP funds.

**Zero trading fees are for the demo only.** Both public swaps and private fills charge zero so viewers can follow the balances. In a production version, the pool could charge traders who choose private execution an extra fee and pay it to the liquidity providers backing those trades. That fee is a proposed source of LP revenue.

## Partner integrations

This submission uses Uniswap v4 core. The hook handles public swaps through the PoolManager and uses its accounting to settle private payouts. There are no additional hookathon partner integrations.

## Run locally

The verified toolchain is Foundry v1.5.1, Solidity 0.8.26 and the Cancun EVM. The repository pins Uniswap v4-core v4.0.0 and forge-std v1.10.0 as Git submodules. From the project directory:

```sh
git submodule update --init --recursive
forge build
forge test
```

Start a fresh local chain with the default funded Anvil accounts:

```sh
anvil --host 127.0.0.1 --port 8545 --chain-id 31337 --hardfork cancun
```

In a second terminal, run the presenter from the project directory with Python 3.

```sh
python3 script/present.py
```

Once Anvil confirms the broadcast, read the walkthrough straight from the console. Each user action shows who signed it, which contract method they called, the block and the full transaction hash. The sentence underneath explains what the audience just saw. Alice’s commit lines also show the commitment hash the hook stored. Her trade directions, amounts and payout appear together at reveal.

The LP withdrawal scene shows a successful transaction from the LP. Inside it, the hook rejects the withdrawal at the 10% limit and the demo contract verifies that rejection. The script also checks the quoted reserves, payouts and wallet balances. It uses a freely mintable test token, public local accounts and reproducible demo salts. For a different local port, pass `--rpc-url http://127.0.0.1:PORT` to the presenter.

| Demo action | Expected outcome |
| --- | --- |
| An LP supplies 110 ETH and 220,000 USDC. Alice deposits 2,000 USDC. | The opening quote is 2,000 USDC per ETH. Alice’s deposit stays in escrow. |
| Alice commits to buying 1 ETH. A public trader buys 10 ETH with 22,000 USDC. | The commitment moves no reserves. The public swap leaves 100 ETH and 242,000 USDC in the pool. |
| Alice commits to selling 1 ETH. Alice and Bob together hold 9 ETH of private capacity. | An LP exit that would leave 90 ETH fails at exactly 10%. |
| Alice reveals both trades. | Alice receives 2,420 USDC. LP reserves are 100 ETH and 241,580 USDC. Only Bob’s capacity remains. |
| Bob reveals an empty session. | His deposit is returned and all session capacity is released. |

## How settlement works

Download the [interactive architecture diagram](docs/architecture/private-capacity.html) and open it in a browser to see how the hook enforces the shared 10% limit.

- **Market.** [PoolMarket.sol](src/PoolMarket.sol) registers a single pool key with native ETH as currency zero and test USDC as currency one. Public swaps enter through the v4 `beforeSwap` callback. LP funds are backed by the hook’s ERC-6909 claims on the PoolManager. The hook’s reserves supply the quote for its custom curve. Each settlement clears its transient v4 balances within the transaction.
- **Capacity.** A funded session requests fixed ETH and USDC ceilings, each at most the value of its deposit in that token at admission. For either token with positive outstanding capacity, `10 × sum of open ceilings < LP reserves` must hold after admission, withdrawals and swaps. The denominator excludes trader escrow.
- **Commit.** [PrivacyPool.sol](src/PrivacyPool.sol) stores the salted hash and both reserves in order. The reserve pair encodes the price without an intermediate rounding step. Wallets should compute the commitment locally with a fresh, secret 32-byte salt using the exact `commitmentHash` encoding. The commitment binds the trade to its owner, chain, hook, session and index.
- **Reveal.** The owner opens the complete log in one transaction. Every hash must match, including entries after an unfillable trade. Bad openings leave the session locked for retry. Economic replay stops before the first unfunded or out-of-limit trade, then pays once and releases capacity. At each step the per-token draw is `max(0, resulting balance − original deposit in that token)`. Historical capacity and live LP reserves also account for earlier fills in the session. Outputs round down to the receiving token’s smallest unit.
- **Expiry.** At 24 hours the hook stops accepting commitments. The owner may still reveal at any later time. Lost openings can lock the deposit and constrain LP exits indefinitely. Reveals publish the trade details in transaction calldata, even if a submitted reveal fails.

## Checkout gas

Sessions accept up to **64 commitments**. The benchmark creates distinct price snapshots, exercises complete histories in both directions and checks a 3,000,000 gas local budget. It includes 21,000 base transaction gas and conservatively charges all 6,244 calldata bytes at 16 gas each, without deducting storage refunds. The measured estimates cover these local fixtures and EOA payouts.

| 64-fill checkout | Gross gas estimate |
| --- | ---: |
| All buys | 763,065 |
| Alternating buys and sells | 762,489 |
| All sells, creating the recipient’s first USDC balance | 776,080 |

The largest measured estimate leaves 2,223,920 gas (74%) of headroom against the local budget.

```sh
forge test --match-contract CheckoutGasTest -vv
```

## Scope

This is a local prototype. Its spot quote follows this pool’s reserves and can move with public trades. The tests do not establish price integrity for real funds. Pausing private trading is documented as a possible future change in the hook; there is no pause control.

## Considerations

The hook is the on-chain core of a larger trading system. In production, users should always have a way to recover the trade details and secret salts they need to settle a session and claim the balance owed from escrow, even if they lose their device.

Operators should track how often sessions settle successfully, how much liquidity open sessions tie up, and what liquidity providers earn. They should use those measurements, together with market volatility and available liquidity, to adjust each pool’s trading fees and private trading caps.
