# Uniswap v4 privacy pool

A privacy trader can use this pool to keep trade sizes private until checkout.

Someone following the trader’s wallet can see the deposit and when each commitment lands without giving them exact amount to copy while the session is open. 

At checkout, the trader reveals the orders together, and the hook settles each valid trade at the pool price recorded when the trader committed. 

Public swaps and private payouts use the same LP funds.

**Zero trading fees are for the demo only.** Both public swaps and private fills charge zero so viewers can follow the balances. In a production version, the pool could charge traders who choose private execution an extra fee and pay it to the liquidity providers backing those trades. That fee is a proposed source of LP revenue.

## Partner integrations

This submission uses Uniswap v4 core. The hook handles public swaps through the PoolManager and uses its accounting to settle private payouts. There are no additional hookathon partner integrations.

## Protocol rules

1. **Fund the session first.** The trader deposits ETH, USDC, or both into escrow and chooses a public ceiling for each token. Each ceiling can be at most the opening value of the entire deposit in that token. At a price of 2,000 USDC per ETH, a 2,000 USDC deposit can support ceilings of up to 1 ETH and 2,000 USDC.
2. **Keep the combined ceilings below 10% of LP reserves.** The hook checks ETH and USDC separately and excludes trader escrow. Opening a session, making a public swap, or withdrawing liquidity must leave enough reserves to back all open ceilings. With 9 ETH of open capacity, a withdrawal that leaves 95 ETH passes the ETH check. One that leaves 90 ETH fails at exactly 10%. [Pool capacity tests](test/PoolMarket.t.sol)
3. **Fix each order and its price at commit time.** The trader submits a salted hash of the direction and amount. The hook records the order’s place in the session and this pool’s reserves. Their ratio sets the price for that order if it fills. The commitment moves no tokens. Observers see the wallet, timing, and quote while the exact size stays private until reveal.
4. **Check the balance after every fill.** A trader can spend only what the session holds at that step. Each token’s ceiling limits how far its running balance can rise above its original deposit. Buying ETH uses ETH capacity and selling it back frees that capacity for another trade. Repeated round trips can therefore exceed the ceiling in total volume while staying within it at every step.
5. **Reveal everything, then settle in order.** Only the owner can check out. Every order and salt must match its commitment before the hook pays anything. A missing or incorrect opening leaves the session locked for retry. Once all openings match, the hook stops before the first trade that exceeds the trader’s balance, their ceiling, or the pool’s available liquidity at commitment or checkout. It pays the balance from the earlier fills once and releases the session’s capacity. Appending an unaffordable trade cannot erase an earlier loss.
6. **Expiry ends trading. Checkout releases the funds.** A session accepts up to 64 commitments before its 24-hour deadline, so the full history fits in one bounded checkout transaction. The owner can reveal early or after the deadline. Waiting never refunds the deposit. Losing the secrets can leave both escrow and capacity locked indefinitely. [Checkout gas tests](test/CheckoutGas.t.sol)

**What happens if Alice overspends?** Alice starts with 2,000 USDC. Her first order spends 1,000 USDC for 0.5 ETH. Her next order tries to sell 0.6 ETH, and her last order tries to sell 0.5 ETH. If she reveals all three correctly, only the first fills. She receives **1,000 USDC and 0.5 ETH**. Even though she could afford the last order, the hook stops at the first one she could not fund. [Session settlement tests](test/PrivateSessions.t.sol)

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
