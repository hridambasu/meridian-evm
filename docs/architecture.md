# Architecture

This document describes how Meridian works in enough detail to review the contracts against it. Notation:

- Rates, fees and LTVs are WAD numbers (`1e18` = 100%). Interest rates are **per second**.
- Oracle prices are the value of one base unit of collateral in base units of the loan token, scaled by `1e36`.
- `⌊x⌋` and `⌈x⌉` mark rounding down and up.

## Contents

1. [Markets](#1-markets)
2. [Share accounting](#2-share-accounting)
3. [Interest and protocol fees](#3-interest-and-protocol-fees)
4. [Health and liquidation](#4-health-and-liquidation)
5. [Interest rate models](#5-interest-rate-models)
6. [Oracles](#6-oracles)
7. [Curator vault](#7-curator-vault)
8. [Flash liquidation](#8-flash-liquidation)
9. [Off-chain bots](#9-off-chain-bots)
10. [Tested properties](#10-tested-properties)

## 1. Markets

A market is identified by the hash of its parameters:

```solidity
struct MarketParams { address loanToken; address collateralToken; address oracle; address irm; uint256 lltv; }
Id id = keccak256(abi.encode(params));
```

Anyone can create a market, provided the owner has whitelisted its interest rate model (`enableIrm`) and liquidation
LTV (`enableLltv`, which must be below 100%). Parameters can never change after creation, and whitelisted IRMs and
LLTVs can never be removed, so existing markets cannot be altered by governance. The owner's only per-market lever is
the protocol fee, capped at 25% of interest.

All markets live in one contract and share its token balances. Accounting keeps them separate: each market's
`totalSupplyAssets`, `totalBorrowAssets` and positions only change through that market's own entry points.

Entry points that depend on balances accrue interest first. Every entry point then updates state, emits its event,
runs the optional callback and moves tokens last.

## 2. Share accounting

Supply and debt are both tracked in shares. Conversions add a virtual offset of `1e6` shares and `1` asset:

```
toShares(a) = a · (totalShares + 1e6) / (totalAssets + 1)
toAssets(s) = s · (totalAssets + 1) / (totalShares + 1e6)
```

The offset makes the first-depositor inflation attack uneconomical. For a victim's deposit `a` to round down to zero
shares in an empty market, an attacker would have to donate more than `a · 1e6`.

Every conversion rounds against the caller:

| Action | Given assets | Given shares |
|---|---|---|
| `supply` | shares = ⌊toShares⌋ | assets = ⌈toAssets⌉ |
| `withdraw` | shares = ⌈toShares⌉ | assets = ⌊toAssets⌋ |
| `borrow` | shares = ⌈toShares⌉ | assets = ⌊toAssets⌋ |
| `repay` | shares = ⌊toShares⌋ | assets = ⌈toAssets⌉ |

Because the asset value of a debt grows every second, `repay` by shares is the only way to close a position exactly.
Rounding up on repayment can exceed the market total by one wei, so `totalBorrowAssets` is floored at zero.

`withdraw` and `borrow` revert if they would leave `totalBorrowAssets > totalSupplyAssets`.

## 3. Interest and protocol fees

On each interaction, for elapsed time `t` and per-second borrow rate `r` returned by the IRM:

```
interest          = totalBorrowAssets · (rt + (rt)²/2 + (rt)³/6)      // third-order Taylor expansion of e^(rt) − 1
totalBorrowAssets += interest
totalSupplyAssets += interest
```

If the market has a fee `f`, the fee recipient is minted supply shares worth `f · interest` after the interest is
added:

```
feeShares = ⌊ f·interest · (totalSupplyShares + 1e6) / (totalSupplyAssets − f·interest + 1) ⌋
```

`setFee` accrues interest before changing the fee, so a new fee never applies to past interest.
`expectedMarketBalances` performs the same computation as a view, which is what vaults, the keeper and the dashboard
read. `test_expectedBalances_matchAccrual` checks the two agree exactly.

## 4. Health and liquidation

A position is healthy when its borrowing power covers its debt:

```
maxBorrow = ⌊ collateral · price / 1e36 · lltv ⌋
debt      = ⌈ toAssets(borrowShares) ⌉
healthy  ⇔ maxBorrow ≥ debt
healthFactor = maxBorrow / debt            // view helper, WAD
```

Borrowing and withdrawing collateral require the position to be healthy afterwards.

### Liquidation incentive

Anyone may liquidate an unhealthy position. The liquidator repays debt and receives collateral worth
`LIF × repaid`, where

```
LIF = min(1.15, 1 / (1 − 0.3 · (1 − lltv)))
```

| LLTV | LIF |
|---:|---:|
| 50% | 1.150 (capped; 1.176 uncapped) |
| 77% | 1.074 |
| 86% | 1.044 |
| 91.5% | 1.026 |

The bonus shrinks as LLTV rises because a position liquidated at a high LLTV has little margin left. A large bonus
there would make the liquidation itself push the borrower underwater.

### Amounts

The liquidator specifies either the collateral to seize or the debt shares to repay:

```
given seized:   repaidShares = ⌈ toShares( ⌈seized · price / 1e36⌉ / LIF ) ⌉
given shares:   seized       = ⌊ ⌊toAssets(repaidShares)⌋ · LIF · 1e36 / price ⌋
repaidAssets = ⌈ toAssets(repaidShares) ⌉
```

### Bad debt

If the borrower's collateral reaches zero while borrow shares remain, the rest of the debt is written off in the same
transaction:

```
badDebtAssets = min(totalBorrowAssets, ⌈toAssets(remainingShares)⌉)
totalBorrowAssets −= badDebtAssets
totalSupplyAssets −= badDebtAssets     // suppliers of this market absorb the loss pro rata
totalBorrowShares −= remainingShares
```

Recognising the loss immediately means no market carries debt that can never be repaid, and the loss stays inside the
market where it happened.

### Ordering

`liquidate` finishes every state change, transfers the collateral, calls `onMeridianLiquidate` if `data` is non-empty,
and only then pulls the repayment with `transferFrom`. The callback sees final state, so re-entering cannot exploit a
half-updated position, and the liquidator can fund the repayment from the collateral it just received.

## 5. Interest rate models

### Adaptive curve (`AdaptiveCurveIrm`)

The model has two parts: a fixed-shape curve around a target utilisation, and a level (`rateAtTarget`) that drifts
while utilisation stays away from target.

```
u   = totalBorrowAssets / totalSupplyAssets
err = (u − 0.9) / 0.9      if u ≤ 0.9        // err ∈ [−1, 0]
err = (u − 0.9) / 0.1      if u > 0.9        // err ∈ (0, 1]

rate(u) = rateAtTarget · (1 + 0.75·err)   for err < 0    // 0.25× rateAtTarget at u = 0
rate(u) = rateAtTarget · (1 + 3·err)      for err ≥ 0    // 4× rateAtTarget at u = 1
```

Between interactions, `rateAtTarget` evolves as

```
rateAtTarget(t) = rateAtTarget(0) · exp(50/year · err · t),   clamped to [0.1%, 200%] APR
```

At full utilisation (`err = 1`) the level doubles about every five days, and at zero utilisation (`err = −1`) it
halves at the same pace. New markets start at 4% APR at target.

The rate charged for the elapsed period is the curve evaluated at the average `rateAtTarget`, computed with the
trapezoid rule over two sub-intervals: `(start + 2·mid + end) / 4`. Only Meridian may call the state-changing
`borrowRate`; `borrowRateView` is the read-only twin.

`exp` is implemented in `ExpLib.wExp` by range reduction (`e^x = 2^q · e^r`, `|r| ≤ ln 2 / 2`) and a fifth-order
polynomial, with relative error below `3e-6` over the range the model uses.

### Fixed rate (`FixedRateIrm`)

One deployment per rate tier. The constructor converts an APR to a per-second rate (capped at 100% APR) and the
contract returns it unchanged. Because the IRM address is part of `MarketParams`, the rate is part of the market's
identity and can never change. Continuous compounding gives an effective annual rate of `e^APR − 1` (6% APR → 6.18%).

## 6. Oracles

### `ChainlinkOracleAdapter`

Combines a base/USD feed with an optional quote/USD feed:

```
SCALE = 10^(36 + quoteTokenDecimals + quoteFeedDecimals − baseTokenDecimals − baseFeedDecimals)
price = SCALE · baseAnswer / quoteAnswer           // quoteAnswer = 1 if no quote feed
```

It reverts on a non-positive answer or an answer older than `MAX_STALENESS`. For a lending market a reverting oracle,
which pauses borrows and liquidations, is safer than a wrong price.

### `NavOracle`

For tokenised funds whose price is published by an issuer or administrator rather than discovered on an exchange:

```
price = nav · 10^(18 + loanDecimals − rwaDecimals) · (1 − haircut)
```

- **Heartbeat.** `price()` reverts if the NAV is older than `MAX_STALENESS`.
- **Deviation bound.** One update cannot move the NAV by more than `MAX_DEVIATION_BPS`, so a compromised updater key
  cannot reprice collateral at once.
- **Haircut.** Prices collateral below NAV to cover redemption delays and liquidity risk. Owner-controlled and always
  below 100%.

## 7. Curator vault

`CuratorVault` is an ERC-4626 vault over a single asset that supplies to Meridian markets with the same loan token.

### Roles

| Role | Can do | Also held by |
|---|---|---|
| Owner | Set curator, guardian, allocators, fee, fee recipient; change the timelock | — |
| Curator | Submit caps; veto pending caps | Owner |
| Allocator | Set the supply queue, prune the withdraw queue, `reallocate` | Curator, owner |
| Guardian | Veto pending caps and pending timelock reductions | Owner |

### Timelocked changes

| Change | Path |
|---|---|
| Raise a cap, including enabling a new market | `submitCap` → wait `timelock` → `acceptCap` (callable by anyone) |
| Lower a cap | Immediate |
| Lengthen the timelock | Immediate |
| Shorten the timelock | `submitTimelock` → wait the *current* timelock → `acceptTimelock` |
| Veto | `revokePendingCap` (guardian, curator, owner); `revokePendingTimelock` (guardian, owner) |

The timelock is bounded to `[1 day, 14 days]`, the performance fee to 50%, and each queue to 30 markets.

### Moving funds

- **Deposits** fill markets in supply-queue order up to each cap. Anything left over stays idle in the vault.
- **Withdrawals** use idle funds first, then pull from markets in withdraw-queue order, each limited by that market's
  free liquidity (`supply − borrow`). If the total falls short, the call reverts with `NotEnoughLiquidity`.
- **`maxWithdraw` / `maxRedeem`** return the smaller of the owner's balance and `idle + Σ min(vaultSupplyᵢ, liquidityᵢ)`,
  so integrators see what can actually be withdrawn right now.
- **`reallocate`** takes a list of target allocations, processed in order. A target below the current supply
  withdraws; a target above it supplies, subject to the cap. `type(uint256).max` means "everything withdrawn so far
  that has not been re-supplied", which lets an allocator move funds without computing exact amounts.
- **Removing a market** from the withdraw queue requires a zero cap, no pending cap and zero vault supply in it, so
  funds can never be stranded.

### Accounting

`totalAssets = idle balance + Σ expectedSupplyAssets(market)`, which includes interest not yet accrued on-chain.

Performance fees are charged on growth since the last accrual, tracked in `lastTotalAssets`. At each deposit, mint,
withdraw, redeem or fee change:

```
interest  = max(0, totalAssets − lastTotalAssets)
feeAssets = interest · fee
feeShares = feeAssets · (totalSupply + 10^offset) / (totalAssets − feeAssets + 1)
```

The fee recipient is minted `feeShares` and `lastTotalAssets` is reset to the current total (then adjusted by the
deposit or withdrawal itself). Share conversions and previews include pending fee shares, so previews match what a
transaction will actually do. A period in which `totalAssets` falls produces no fee.

The vault uses a decimals offset of `18 − assetDecimals` (12 for USDC): shares have 18 decimals, and the virtual shares
this creates make a donation-based inflation attack unprofitable (`test_inflationAttack_isUnprofitable`).

## 8. Flash liquidation

`FlashLiquidator` lets a keeper liquidate without holding the loan token:

```
keeper ──liquidate(params, borrower, seized, swapper, minProfit)──▶ FlashLiquidator
FlashLiquidator ──liquidate(params, borrower, seized, 0, data)──▶ Meridian
    Meridian: update state, send `seized` collateral to FlashLiquidator
    Meridian ──onMeridianLiquidate(repaid, data)──▶ FlashLiquidator
        swap collateral → loan token, require out ≥ repaid + minProfit
        approve Meridian for `repaid`
    Meridian: transferFrom(FlashLiquidator, repaid)
FlashLiquidator: send the remaining loan token (profit) to its owner
```

`ISwapper` is a minimal interface, so any DEX or aggregator adapter can be plugged in. Only the owner can trigger a
liquidation, and only Meridian can call the callback.

## 9. Off-chain bots

### Liquidation keeper (`keeper/src/liquidator.ts`)

1. Index borrowers per market from `Borrow` events, scanning incrementally from `START_BLOCK`.
2. Each tick, read every known borrower's health factor in parallel.
3. For each position below 1.0, choose the collateral to seize so the post-liquidation health factor lands at a
   target `T = 1.10`. With collateral `C`, debt `D` and price `P`:

   ```
   HF' = (C − s)·P·lltv / (D − s·P/LIF) = T
   ⇒ s = (T·D − C·P·lltv) / (P · (T/LIF − lltv))
   ```

   capped at `C` (which realises bad debt when the position is underwater).
4. Simulate the `FlashLiquidator` call, which filters out unprofitable or already-liquidated positions for free, then
   send it.

### Vault allocator (`keeper/src/allocator.ts`)

Runs one policy per tick and makes at most one atomic `reallocate`:

1. **Liquidity guard.** If a market the vault supplies exceeds 92% utilisation, move liquidity into it from the market
   with the most withdrawable funds, so depositors can still exit and the rate model is not pinned at its maximum.
2. **Yield.** Otherwise, if the best supply APR beats the worst by more than 50 bps, move funds from worst to best,
   respecting caps and keeping the source market below 92% utilisation.

Each move is capped at 5% of vault assets per tick, because moving liquidity changes utilisation and therefore the
rates being compared. Every transaction is simulated before it is sent.

## 10. Tested properties

The invariant suite drives random sequences of supply, withdraw, collateral, borrow, repay, liquidation, price moves
and time warps across four actors, and checks after every step that:

- `totalBorrowAssets ≤ totalSupplyAssets`;
- the contract's loan-token balance covers `totalSupplyAssets − totalBorrowAssets`, and its collateral balance equals
  the sum of all positions' collateral;
- borrow shares across users sum to `totalBorrowShares`;
- supply shares across users and the fee recipient sum to `totalSupplyShares`.

Fuzz tests check that borrowing is allowed exactly up to the LLTV and that a supply/withdraw round trip never returns
more than was deposited. `script/e2e.sh` exercises the deploy scripts, both bots and the full liquidation path against
a real node.
