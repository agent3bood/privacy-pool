# Privacy Pool | Hookathon video pitch

*Before recording, start a fresh Anvil and run `python3 script/present.py` as described in the [README](README.md#run-locally). Wait for “All 23 transactions confirmed.” Scroll to the top so the reveal stays off screen. Read the paragraphs in your own voice and use the italic lines as silent screen cues. Allow about four minutes, including pauses.*

*Show “Meet the pool.”*

If you were following Alice’s wallet, could you copy her trade? I’m going to show you the transaction, the pool price, and her entire deposit. See if you can tell how much she spends before I get to checkout.

This is Privacy Pool, a Uniswap v4 hook. A public swap goes through Uniswap’s PoolManager and moves the pool price. Alice has another choice. She can commit to a trade now, keep its size private, and settle later against that same pool.

*Show “Alice and Bob open sessions,” then stop at Alice’s first commitment under “Watch what the chain sees.”*

Alice deposits 2,000 USDC. You can see her address and when she commits. Since she starts with only USDC, you can even infer which way her first valid trade goes. But did she spend a hundred dollars or the whole two thousand?

Look at the commitment hash. Alice’s wallet combines her order with a secret to produce that hash. The hook records it alongside the pool’s reserves. The quote here is 2,000 USDC per ETH. Her commit moves zero tokens, so the balances on screen give away no trade size.

*Scroll to the public swap and Alice’s second commitment. Pause there.*

Now someone else buys 10 ETH for 22,000 USDC in public. You can read both amounts. That swap moves the quote to 2,420. Alice commits again. Someone tracking her now has two timestamps and two prices. To copy her exact position from those transactions, they’re still missing the amounts.

*Show “Can the liquidity provider withdraw?”*

Here’s why the hook tracks liquidity too. Alice and Bob’s sessions together can draw up to nine ETH. This withdrawal would leave ninety. Nine out of ninety hits the pool’s ten percent limit, so the hook blocks the withdrawal.

*Show “Alice reveals both trades.” Point to the two fills, then her wallet balance.*

Now we can answer the opening question. Alice spent the whole 2,000 USDC on one ETH. Her second trade sold that ETH for 2,420. One checkout opens both commitments, and each trade uses its own recorded price. Waiting didn’t let Alice rewrite either order. A trade she couldn’t afford would stop settlement there and leave the earlier fills in place.

*Keep Alice’s 2,420 USDC payout on screen.*

That 420 USDC gain came from the pool. Why would a liquidity provider back these trades? In a production pool, traders who want to keep their sizes private could pay an extra fee, and the LPs supplying the funds could earn it. We set trading fees to zero for this demo so you can follow every dollar.

If you were watching Alice, you can reconstruct her trades now. While she was building the position, her wallet gave you no exact order size to copy. That window of privacy is what a trader would be paying for.
