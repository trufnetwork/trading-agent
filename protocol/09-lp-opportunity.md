# The LP reward opportunity, measured 2026-09-18

A snapshot analysis, not a standing claim. Every figure is reproducible from the
node with the queries in [sql/volume.sql](../sql/volume.sql) and the invariants
in [06-signal-architecture.md](06-signal-architecture.md). Re-measure before
acting: this market is small enough that a single participant changes it.

The scoring rules were corrected on 2026-12-17 against the node code. The
figures are still the ones measured on 2026-09-18.

## How the chain scores liquidity

**Sampling.** Every unsettled book is sampled [every 50 blocks](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/042-lp-rewards-config.sql#L42-L45),
and [once more at settlement](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/033-order-book-settlement.sql#L397-L399). An order that is not resting at a
sampled block earns nothing for it.

**Midpoint.** The [average of the best YES bid and the lowest YES ask](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L124-L152),
from any wallet, rounded down to a whole cent. A book missing either one is not
scored. NO orders do not count toward it.

**Spread window.** How far from the midpoint an order may rest
[depends on the midpoint](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L159-L170):

| Midpoint | Window |
|----------|--------|
| 36c to 64c | 5c |
| 21c to 35c, or 65c to 79c | 4c |
| 11c to 20c, or 80c to 89c | 3c |
| 10c or below, or 90c or above | nothing is scored |

**Pairs.** An order counts only as one leg of a pair. Both legs belong to the
same wallet, have [exactly equal share amounts and prices that sum to 100c](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L221-L227),
and rest [strictly inside the window](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L228-L240). There are two kinds:

- **Sells YES:** a YES ask at `p` with a NO bid at `100 - p`.
- **Sells NO:** a NO ask at `q` with a YES bid at `100 - q`.

**Both kinds are needed.** A pair scores `shares x ((window - d) / window)^2`,
where `d` is its distance from the midpoint. A wallet's score is
[the smaller of its two totals](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L189-L220), so a wallet with only one kind
scores zero.

**Payout.** Each winning share still held at settlement pays a 2c fee, and
[75% of the fees](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/033-order-book-settlement.prod.sql#L126-L129) go to liquidity providers. A wallet's share is
its percentage of the total score in each sample,
[averaged over the samples where at least one wallet scored](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/033-order-book-settlement.prod.sql#L247-L271).

**Example.** The midpoint is 50c and you quote 10 shares, 1c away from it:

| Order | Pair |
|-------|------|
| Sell 10 YES at 51c | Sells YES |
| Buy 10 NO at 49c | Sells YES |
| Sell 10 NO at 51c | Sells NO |
| Buy 10 YES at 49c | Sells NO |

Each pair scores `10 x ((5 - 1) / 5)^2 = 6.4`, so the wallet scores 6.4. Drop
any one of the four orders and it scores 0.

## The finding

**LP rewards are going almost entirely unclaimed**, and not because they are
hard to earn. Eligibility is being missed on a mechanical requirement.

```
25 settlements in 24h  ->  0 LPs paid, $0.00 distributed
main.ob_rewards        ->  0 rows
```

Across all live markets, counting a pair of either kind:

```
pairs summing to exactly 100c :  45
also equal in size            :   2   (1 participant, 2 markets)
```

Forty-five pairs reach 100c and only two match on size. That count did not check
the spread window or require both kinds of pair, so 2 is an upper bound. The
pool is not contested, it is simply not being collected.

## Pool size, an upper bound

The pair invariant gives the most the pool can be. Shares exist only by
minting a YES+NO pair for $1, so YES outstanding always equals NO outstanding
(verified 130 of 130 markets) and one side of each pair wins.

Two things make the real pool smaller:

- **Pairs burned before settlement pay no fee.** Only shares still held when the
  book settles count.
- **A v2 market can end INVALID.** Then [every share pays 50c and no fee is
  taken](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/063-outcome-attestation-actions.sql#L645-L661), so liquidity providers get nothing from it.

```
pairs outstanding, all live markets   4,116
settlement fee = pairs x $1 x 2%     $82.32
LP share       = fee x 75%           $61.74     <- the entire prize
```

Roughly **$0.47 per market**. There is no minimum order size to meet. The node
stores `min_order_size` for each market, but neither order placement nor
[reward scoring](https://github.com/trufnetwork/node/blob/d83cc5ac16147ca9d814f39a3704fe13098a1eb7/internal/migrations/034-order-book-rewards.sql#L221-L240) checks it.

Split by settlement horizon:

| Settling | Markets | Pairs | LP pool |
|----------|---------|-------|---------|
| 0-7 days | 85 | 3,264 | $24.48 |
| 8-30 days | 30 | 3,788 | $28.41 |
| 30+ days | 15 | 1,180 | $8.85 |

The near-term bucket gives the cycle rate: **$24.48/week, so ~$1,273/year** at
current open interest. That is the ceiling on this entire activity.

## Capital and return

Posting N shares on both sides ties up roughly **$2 per share** near a 50c
midpoint. A split mints the pair for $1, which covers the two asks, and the two
bids lock about another $1. Capital recycles as markets settle, so APY is weekly
yield times 52 rather than a year of lockup.

The table below was worked out at $1 per share, which covers only one kind of
pair. The same orders need about twice the capital, so **halve the APY column**.

| Approach | Capital | Weekly capture | APY | Annual |
|----------|---------|----------------|-----|--------|
| Match existing liquidity, ~50% | $3,264 | $12.24 | ~19% | ~$637 |
| Modest size, low competition, ~75% | $1,500 | $18.36 | ~64% | ~$955 |
| Sole eligible LP, ~100% | $1,500 | $24.48 | ~85% | ~$1,273 |

The high end is plausible **only** because nobody currently qualifies. You do
not need to outspend anyone, only to form the orders correctly.

## Why the APY is misleading

1. **It is not yield, it is compensation for risk.** Paired orders fill. When
   they do you hold directional exposure in a market you meant to be neutral in,
   and one bad settlement erases many weeks of rewards.
2. **The absolute number is ~$1,273/year at 100% capture.** An 85% APY on $1,500
   is about $100/month. That is not an income stream.
3. **It dilutes on contact.** Rewards are pro-rata and the strategy is open
   source. A second competent LP roughly halves it.
4. **Distance from the midpoint counts more than size.** The weight is squared,
   so with a 5c window a share 1c away scores 0.64 and a share 4c away scores
   0.04.
5. **The market is tiny.** See below.

## Market reality, so the numbers are not read as bigger than they are

```
wallets ever seen in order events        11
traders per question                    2-3
true trading volume, per question       $600-1,000  (whole market life)
mint/burn to trade ratio                ~49:1
volume, all 167 live markets            $66,719     (floor: 21d event retention)
```

Fill risk is **low**, which is good for an LP. On one market, $278 of direct
fills across its entire life. Quotes rest largely untouched, so liquidity-hours
accrue without much inventory accumulating.

Note that volume and the fee pool are decoupled. The fee is charged on winning
shares at settlement, so heavy churn does not enlarge the pool, and low trading
does not shrink it.

## What this is actually good for

Not income. **Validation.**

It is the right shape for a first live trade: small enough that total loss is
irrelevant, real enough to exercise the whole stack end to end, and it tests a
specific falsifiable claim. If we post both kinds of pair at equal size, inside
the spread window, and `main.ob_rewards`
starts showing our participant with a non-zero `reward_percent`, we have
verified the entire chain from local SQL through MAA execution to on-chain
reward capture.

Size it at **$100-200**, and do not scale until a settlement has actually paid.
