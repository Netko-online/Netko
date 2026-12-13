# Netko — Test Report

**Date:** 2026-12-12 (phases 1–2)
**Status: unaudited, not deployed anywhere, testnet first.** Passing tests
are evidence, not a security guarantee. No independent audit has been
performed.

## Result

Default suite (offline):

```
Ran 8 test suites: 124 tests passed, 0 failed, 1 skipped (125 total tests)
```

The 1 skipped entry is the fork suite's setup skip (no RPC configured).
Fork suite run separately against Robinhood Chain mainnet — **4 passed,
0 failed** (evidence below). Total distinct tests: **128**.

Stable across two fuzz seeds (default and `--fuzz-seed 0xC157A`). Fuzz tests
run 512 iterations each.

| Suite | Tests | Covers |
|---|---|---|
| `MarketClock.t.sol` | 16 | Bell boundaries (EST + EDT), near-bucket edges, weekend fee steps, all 10 NYSE 2026 holidays, early closes (Thanksgiving Fri, Christmas Eve, Jul 3 2028), DST spring/fall 2026, observed holidays 2027, no-New-Year-observance 2028, out-of-range fail-safe, exhaustive noon-ET sweep of all 365 days of 2026, fee-schedule fuzz |
| `BasketVault.t.sol` | 40 | Constructor validation (8 cases), exact mint/redeem amounts at all four fee buckets, events, `maxFeeBps` protection, minimum shares, previews match actuals, ERC-8056 multiplier changes (up and down), donations/surplus, share ERC-20 behavior |
| `BasketVaultAttack.t.sol` | 16 | Reentrancy on mint and redeem (caught and propagating), fee-on-transfer component, false-return component, no-return component, missing allowance/balance, partial-deposit rollback, no-admin-function surface, fee recipient has no special power, plain ETH rejected, overflow mint reverts, fee-recipient-is-vault edge case |
| `BasketVaultFuzz.t.sol` | 5 × 512 runs | Roundtrip never gains components and loss ≤ fees + dust; backing invariant + share conservation after every step of random 24-operation sequences across 3 actors and random clock states; fee never exceeds cap at any timestamp; previews exactly match actuals; multiplier invariance |
| `NetkoLock.t.sol` | 31 | Constructor immutables, weight math (52w/26w/1w), duration bounds, top-up priced on remaining duration, extension weight (incl. equivalence with a long initial lock), withdraw timing boundary, exact pro-rata fee split, late locker gets no retroactive fees, claim after withdraw, settle preservation across top-up/extend, sync with no lockers, interleaved sync/claim, vote pass/quorum-boundary/fail paths, vote change and re-cast after top-up, vote gates, basket validation, full deploy-sequence integration with the real BasketVault (predicted vault address, bootstrap lock, mint fee → sync → claim → redeem fee shares) |
| `NetkoLockAttack.t.sol` | 12 | Reentrancy via hostile gov token (createLock, withdraw) and fee token (claim), caught and propagating; fee-on-transfer gov token reverts; flash-lock cannot exit or vote cheaply (min duration, duration-priced weight, fresh min-lock cannot vote on fresh proposal); fee-sniping bound and denial by early sync; donations (fee distributed, gov stranded); no-admin surface; plain ETH rejected; tally stands after voter withdraws post-vote |
| `NetkoLockFuzz.t.sol` | 4 × 512 runs | Fee conservation (`balance + claimedTotal == fees sent`), solvency (`sum(pending) ≤ balance`), gov conservation and weight accounting after every step of random 32-operation sequences (lock/top-up/extend/withdraw/fee-arrival/sync/claim/time-warp, 3 actors); pro-rata fairness within accumulator dust bound; additive weight formula; tranche splits across a weight change |
| `Fork.t.sol` | 4 (opt-in) | Canonical stock tokens on a Robinhood Chain mainnet fork: symbols/decimals/supply/`uiMultiplier()` for all 7, real transfer/allowance/over-balance revert, documented deploy sequence + mint → fee sync/claim → redeem with exact raw amounts and backing invariant on real balances, multiplier-invariance of raw amounts |

Clock test vectors were generated independently with Python `zoneinfo`
(America/New_York) from the official NYSE 2026–2028 holiday/early-close
calendar — not derived from the Solidity implementation. The 2026 noon
sweep checks the contract against an independently written day-of-year
holiday list.

## Fork evidence (2026-12-12)

Command:

```bash
NETKO_FORK_RPC=https://rpc.mainnet.chain.robinhood.com \
  forge test --match-contract ForkTest -vv
# Ran 1 test suite: 4 tests passed, 0 failed, 0 skipped
```

Fallback RPC `https://robinhood-rpc.publicnode.com` also verified reachable
(chain 4663) and passed the canonical-token behavior test.

Observed canonical token state at fork time (multipliers are live,
time-dependent values; several are not 1.0 because dividends are folded in):

| Symbol | totalSupply (raw) | uiMultiplier |
|---|---|---|
| NVDA | 147,302,736,065,570,000,000,000 | 1.001881931119260730 |
| AAPL | 9,680,962,818,780,000,000,000 | 1.001090616965388660 |
| MSFT | 3,831,428,521,710,000,000,000 | 1.001737154378546732 |
| AMZN | 8,775,079,830,000,000,000,000 | 1.000000000000000000 |
| GOOGL | 28,671,664,337,200,000,000,000 | 1.000728137619101666 |
| META | 9,039,824,937,120,000,000,000 | 1.000541459879451635 |
| TSLA | 12,580,684,950,000,000,000,000 | 1.000000000000000000 |

All seven: symbol matches, decimals 18, plain ERC-20 transfer/allowance
behavior, `deal`-funded mint/redeem against the vault with exact raw
amounts despite non-1.0 multipliers. This proves the design's core
assumption about the real tokens. It does not prove anything about future
issuer changes to those contracts.

## Compilation

Clean compile, no errors or warnings, solc 0.8.28, optimizer 200 runs,
EVM cancun (Foundry and solc-js agree):

- `BasketVault` deployed size: **7,495 bytes** (limit 24,576)
- `NetkoLock` deployed size: **7,894 bytes** (limit 24,576)
- `MarketClock` is an internal library, inlined into `BasketVault`

`package.json` pins `solc` to exactly `0.8.28` (a caret range resolved to a
newer compiler that rejects the exact pragma; pinned for reproducibility).

## Bugs found by the tests during development

Phase 1:

1. **Roundtrip loss bound (test bug).** The first loss bound was half the
   true two-fee cost; corrected after computing the exact expected loss.
   Contract behavior was correct.
2. **Propagating reentrancy surfaces as `TransferFailed`.** When a hostile
   component token lets the reentrancy-guard revert bubble up, the token
   call itself fails, so the vault reports `TransferFailed` rather than
   `Reentrancy`. The operation still reverts atomically with no state
   change; documented in `design.md` §7.
3. **Minimum-shares interaction (test design).** Minting exactly
   `MIN_SHARES` at the cap fee yields net shares below `MIN_SHARES`, so an
   immediate full redeem reverts `BelowMinShares`. This is intended;
   fuzz bounds were adjusted to cover the redeemable range, and the
   boundary itself is covered by unit tests.

Phase 2:

4. **Sync delta underflow (caught in review before first test run).** The
   first draft computed the unsynced fee delta as
   `balance - accountedFees + claimedTotal`, which underflows once claims
   exceed the remaining balance. Corrected to
   `balance + claimedTotal - accountedFees`; interleaved sync/claim tests
   and the conservation fuzz cover the path.
5. **Accumulator dust bound (test bug, twice).** Pro-rata assertions first
   allowed only 2–4 wei of dust; the true bound is `weight / 1e18` wei per
   sync (the `accPerWeight` floor), up to ~1e-9 token at full-supply lock.
   Assertions corrected to the derived bound; contract behavior was
   correct and the bound is documented in `design.md` §9.3.
6. **AMZN address checksum casing.** The canonical AMZN address recorded in
   phase 1 had invalid EIP-55 casing (same address, wrong case pattern);
   the Solidity compiler rejected it in the fork test. Corrected in
   `test/Fork.t.sol` and `design.md` §1.

## What is NOT tested / not proven

- No deployment anywhere, testnet included. Fork tests prove behavior
  against current mainnet token state; they are not a deployment and do
  not prove the deploy sequence under real nonce/gas conditions beyond
  address prediction.
- No formal verification. Invariants are fuzz-tested, not proven.
- The project governance token does not exist yet; lock tests use a mock
  plain ERC-20. If the launched token deviates from plain ERC-20 behavior,
  lock deposits revert by design (balance-delta check), but that path is
  only mock-proven.
- Gas costs are test-measured only; no gas optimization pass has been done.
- The market clock's holiday table ends after 2028; the fail-safe (cap fee,
  closed) is tested, but extending the table means a v2 vault.
- Unscheduled NYSE closures (weather, national mourning) are not modeled;
  the vault would charge the open fee on such a day. Solvency is unaffected.
- Vote execution is social, not on-chain (design.md §9.4). No test can
  prove a passed vote will be honored; the contract only records it.

## Reproduce

```bash
cd netko
forge test
NETKO_FORK_RPC=https://rpc.mainnet.chain.robinhood.com \
  forge test --match-contract ForkTest -vv
npm install && node compile.js
```
