# Meridian

[![CI](https://github.com/hridambasu/meridian-evm/actions/workflows/ci.yml/badge.svg)](https://github.com/hridambasu/meridian-evm/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Solidity 0.8.27](https://img.shields.io/badge/solidity-0.8.27-363636.svg)](foundry.toml)
[![Built with Foundry](https://img.shields.io/badge/built%20with-Foundry-f2a33a.svg)](https://getfoundry.sh)

Meridian is an EVM lending protocol made of two layers:

1. **Isolated markets.** One singleton contract holds any number of permissionless markets, each defined by a loan
   token, a collateral token, an oracle, an interest rate model and a liquidation LTV. Bad debt in one market cannot
   spread to another.
2. **Curated vaults.** ERC-4626 vaults take deposits in one asset and spread them across markets under supply caps set
   by a curator. Any change that adds risk waits behind a timelock, so depositors can leave first.

This is the same family of designs as Morpho Blue with MetaMorpho vaults, Euler v2, and Aave v4's hub-and-spoke model.
The repository covers the whole stack: contracts, a capital-free flash liquidator, TypeScript keeper and allocator bots,
a React dashboard for curators, and a one-command local demo.

```
                ┌────────────────────────────────────────────┐
 depositors ──▶ │  CuratorVault (ERC-4626)  "USDC Prime"     │
                │  caps · timelock · supply/withdraw queues  │◀── curator / allocator bot
                └──────┬───────────────┬──────────────┬──────┘
                       ▼               ▼              ▼
                ┌────────────┐  ┌────────────┐  ┌──────────────────┐
                │ WETH/USDC  │  │ WBTC/USDC  │  │ tBILL/USDC (RWA) │   isolated markets
                │ adaptive   │  │ adaptive   │  │ fixed 5% APR     │   in one singleton
                │ IRM, 86%   │  │ IRM, 86%   │  │ NAV oracle, 91.5%│   contract (Meridian)
                └─────┬──────┘  └─────┬──────┘  └────────┬─────────┘
                      └──── borrowers · liquidations ────┘◀── FlashLiquidator ◀── keeper bot
```

![Curator dashboard on a local devnet after a 4% price drop](docs/assets/dashboard.png)

## Features

- **Lending core** (`Meridian.sol`): supply, withdraw, borrow, repay and collateral management in every market, with
  share-based accounting, continuous interest accrual, a protocol fee, delegated authorisation, optional callbacks
  and fee-free flash loans.
- **Liquidations with bad-debt realisation.** The liquidation bonus scales with the market's LLTV. When a position's
  collateral runs out, its remaining debt is written off against that market's suppliers in the same transaction.
- **Two rate models.** An adaptive curve that moves its own rate toward a 90% utilisation target, and a fixed-rate
  model for credit lines that need rate certainty.
- **Oracles.** A Chainlink adapter with staleness and sign checks, and a NAV oracle for tokenised real-world assets with
  a heartbeat, a per-update deviation bound and a lending haircut.
- **Curator vault** (`CuratorVault.sol`): owner, curator, allocator and guardian roles; per-market caps; timelocked cap
  raises and timelock reductions with a guardian veto; supply and withdraw queues; atomic reallocation; a performance
  fee on interest earned; liquidity-aware `maxWithdraw`; protection against share-inflation attacks.
- **Flash liquidator** (`FlashLiquidator.sol`): seizes collateral, swaps it inside the callback and repays, so a keeper
  needs no inventory. A minimum-profit check guards against slippage and MEV.
- **Off-chain tooling** (`keeper/`, `dashboard/`): a liquidation keeper, a vault allocator, a price-shock script, and a
  dashboard showing allocation, market rates and the positions closest to liquidation.

## Repository layout

| Path | Contents |
|---|---|
| [`src/Meridian.sol`](src/Meridian.sol) | Singleton holding every isolated market |
| [`src/interfaces/IMeridian.sol`](src/interfaces/IMeridian.sol) | Market types, oracle/IRM/callback interfaces, `IMeridian` |
| [`src/libraries/MathLib.sol`](src/libraries/MathLib.sol) | WAD math, share conversions with virtual offsets, signed `exp` |
| [`src/irm/`](src/irm) | `AdaptiveCurveIrm` and `FixedRateIrm` |
| [`src/oracles/`](src/oracles) | `ChainlinkOracleAdapter` and `NavOracle` |
| [`src/vault/CuratorVault.sol`](src/vault/CuratorVault.sol) | ERC-4626 vault allocating across markets |
| [`src/periphery/FlashLiquidator.sol`](src/periphery/FlashLiquidator.sol) | Capital-free liquidation contract |
| [`src/mocks/`](src/mocks) | Tokens, oracles and a swapper for tests and the local demo |
| [`test/`](test) | Unit, fuzz and invariant tests |
| [`script/`](script) | Deployment and seeding scripts, plus the end-to-end demo script |
| [`keeper/`](keeper) | viem bots: `liquidator`, `allocator`, `crash`, `status` |
| [`dashboard/`](dashboard) | React + Vite curator dashboard |
| [`docs/architecture.md`](docs/architecture.md) | Formulas, state machines and design rationale |

## Getting started

Requirements: [Foundry](https://book.getfoundry.sh/getting-started/installation), Node.js 20 or later, and `make`.

```bash
git clone --recursive https://github.com/hridambasu/meridian-evm.git
cd meridian-evm
make install     # submodules + npm packages
make test        # 70 unit, fuzz and invariant tests
```

Run `make` with no target to list every command. Useful ones:

| Command | What it does |
|---|---|
| `make test-ci` | Tests with 4,096 fuzz runs and deeper invariant campaigns |
| `make cov` | Coverage summary for `src/` |
| `make gas` | Gas report |
| `make fmt` / `make lint` | Format and lint the Solidity sources |
| `make e2e` | Full local demo on a throwaway anvil node, with assertions |

## Local demo

Each command runs in its own terminal.

```bash
make anvil          # 1. local devnet with 2-second blocks
make demo           # 2. deploy, accept caps after the timelock, open positions, print status
make ui             # 3. dashboard at http://localhost:5173
make keeper         # 4. liquidation bot
make allocator      # 5. vault allocator bot
make crash PCT=8    # 6. drop ETH and BTC by 8% and watch the keeper act
```

`make demo` deploys three USDC markets (WETH and WBTC on the adaptive model, tBILL at a fixed 5%), a vault with a
one-day timelock, and borrowers at different health factors. After an 8% price drop the keeper restores both unhealthy
positions to a health factor of 1.10 without holding any USDC:

```
[liq] WETH/USDC 86% 0x90F7…b906 HF=0.9494 debt=750,000 -> seizing 211.1096 of 300 WETH
[liq] ✔ liquidated 0x90F7…b906 in WETH/USDC 86%: profit 22,723.84 USDC, gas 235590
[liq] WBTC/USDC 86% 0x90F7…b906 HF=0.9688 debt=980,000 -> seizing 12.0175 of 20 WBTC
[liq] ✔ liquidated 0x90F7…b906 in WBTC/USDC 86%: profit 25,871.21 USDC, gas 221862
```

`make e2e` runs the same sequence non-interactively and fails if an unhealthy position survives. CI runs it on every
push.

## Design notes

**Isolation over pooling.** A broken oracle or collateral token can only create bad debt in its own market.
`test_badDebtInOneMarket_isContained` crashes BTC by 66% and shows the vault's WETH allocation untouched. Bad debt is
recognised at liquidation time and charged only to that market's suppliers.

**Risk lives in the vault, not the market.** Markets are immutable and permissionless. The curator chooses exposure
through caps. Adding a market, raising a cap or shortening the timelock waits for the timelock; anything that reduces
risk applies immediately, and the guardian can cancel pending changes.

**Liquidation incentive tied to LLTV.** `LIF = min(1.15, 1 / (1 − 0.3 · (1 − LLTV)))`. Riskier, lower-LLTV markets pay
liquidators more. High-LLTV markets pay less, so that a liquidation does not itself push a position into insolvency.

**Rounding favours the protocol.** Debt rounds up and claims round down. Virtual shares and assets make the
first-depositor inflation attack unprofitable, which `testFuzz_supplyWithdrawRoundTripNeverProfits` and
`test_inflationAttack_isUnprofitable` check.

**State first, then callbacks, then the pull.** A liquidation updates all state, sends the collateral, calls the
liquidator back and only then pulls the repayment. That ordering enables zero-capital liquidations without reentrancy
risk, because nothing an external call can observe is left half-updated.

**Real-world-asset collateral.** The tBILL market combines a NAV oracle (heartbeat, deviation bound, haircut) with a
fixed-rate model, which is how T-bill-backed stablecoin credit lines are usually structured on-chain.

The full derivations, including share math, rate adaptation, liquidation sizing and vault fee accrual, are in
[`docs/architecture.md`](docs/architecture.md).

## Testing

| Suite | Tests | Focus |
|---|---:|---|
| `Meridian.t.sol` | 29 | Market lifecycle, interest, fees, liquidation, bad debt, callbacks, flash loans, access control |
| `CuratorVault.t.sol` | 20 | Caps and timelocks, queues, reallocation, fees, inflation attack, isolation |
| `Oracles.t.sol` | 8 | Decimal scaling, staleness, NAV deviation and haircut |
| `Irm.t.sol` | 5 | `exp` accuracy, rate adaptation in both directions, bounds |
| `FlashLiquidator.t.sol` | 4 | Profitable zero-capital liquidation, slippage guard, access control |
| `invariant/MeridianInvariant.t.sol` | 4 | Stateful fuzzing of every user action plus price moves and time |

The invariants are: borrows never exceed supply; the contract always holds enough tokens for idle liquidity and every
collateral balance; per-user borrow shares sum to the total; per-user supply shares plus fee shares sum to the total.

Line coverage of `src/` is about 94% (`make cov`).

## Security

This code has **not been audited** and is not ready for mainnet funds. Known gaps:

- The demo uses mock oracles. A production deployment would use the Chainlink adapter or an equivalent, with
  sequencer-uptime checks on L2s.
- The vault has no forced-removal path for a market that becomes illiquid, and supports one pending cap per market.
- The keeper scans logs from a fixed block on start-up. A production keeper would persist its cursor and submit through
  a private mempool.
- Gas has not been optimised beyond the compiler; `via_ir` is required for the liquidation path.

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## Acknowledgements

The market and vault design follows the architecture popularised by
[Morpho Blue](https://github.com/morpho-org/morpho-blue) and
[MetaMorpho](https://github.com/morpho-org/metamorpho), and the adaptive rate model is based on Morpho's published
adaptive curve IRM. Built with [Foundry](https://github.com/foundry-rs/foundry),
[OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) and [viem](https://viem.sh).

## License

[MIT](LICENSE) © Hridam Basu
