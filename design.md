# Netko — Design (Phase 1: core vault; Phase 2: lock, fees, vote)

Status: **unaudited, testnet first.** Nothing in this document is a claim of
mainnet readiness or of a completed audit. Phases 1–2 are design + contracts
+ tests only. No deployment is part of either phase.

## 1. What Netko is

Netko is a basket of Robinhood Chain stock tokens wrapped in one share token.

- **Mint in-kind:** deposit the basket's stock tokens in fixed proportion,
  receive basket shares.
- **Redeem in-kind:** burn basket shares, withdraw the basket tokens back.
- **Fee follows the market clock:** the mint/redeem fee is low while the NYSE
  is open and steps up while it is closed (nights, weekends, holidays), when
  the underlying stock prices are stale.

The v1 basket is the Magnificent 7 canonical Robinhood Chain stock tokens
(chain 4663):

| Symbol | Canonical stock token |
|---|---|
| NVDA | `0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC` |
| AAPL | `0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9` |
| MSFT | `0xe93237C50D904957Cf27E7B1133b510C669c2e74` |
| AMZN | `0x12f190a9F9d7D37a250758b26824B97CE941bF54` |
| GOOGL | `0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3` |
| META | `0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35` |
| TSLA | `0x322F0929c4625eD5bAd873c95208D54E1c003b2d` |

Impostor tokens with the same names exist on the chain. Only the canonical
addresses above are ever used; the vault takes its basket at construction and
can never change it.

### Two different tokens — do not confuse them

- **Basket share** (this phase): ERC-20 issued by `BasketVault`, name
  "Netko Share", symbol `NETKO-SHARE`. Mintable/redeemable against the
  basket. This is a vault receipt, fully backed by stock tokens in the vault.
  The hyphenated symbol is deliberate: it reads as a receipt/share, not a
  tradeable launch ticker, and cannot be confused with the project token.
- **Project token** (external launch): the fixed-supply token intended
  for the Pons launch. Its role is governance/fee: lock it in `NetkoLock`
  (phase 2, §9) to vote on the next basket version and earn a share of
  mint/redeem fees. It is **not** created by any contract here and it is
  **not** the basket share. A fixed-supply launch token cannot also be a
  mintable vault receipt, so the two are separate by design.

## 2. Core mechanism (no price oracle)

Each basket component `i` has a fixed `unit[i]`: the **raw** stock-token
amount that backs one whole basket share (1e18 share-wei). Units are set once
in the constructor and are immutable in v1.

- `mint(sharesOut, to, maxFeeBps)`: pulls `ceil(sharesOut * unit[i] / 1e18)`
  of every component from the caller, mints `sharesOut` shares in total:
  `sharesOut - fee` to `to`, `fee` to `feeRecipient`.
- `redeem(sharesIn, to, maxFeeBps)`: takes `sharesIn` shares from the caller,
  burns `sharesIn - fee`, transfers `fee` shares to `feeRecipient`, and sends
  `floor((sharesIn - fee) * unit[i] / 1e18)` of every component to `to`.
- `fee = floor(shares * feeBps / 10_000)` where `feeBps` comes from
  `MarketClock.feeBpsAt(block.timestamp)`. Callers pass `maxFeeBps` as
  slippage protection against the clock stepping up between signing and
  inclusion; the call reverts if the current fee exceeds it.

There is no price oracle, no liquidation engine, and no rebalancing trade
anywhere in the core. Backing is arithmetic, not market-dependent:

> **Invariant:** for every component `i`,
> `vaultBalance[i] >= totalShares * unit[i] / 1e18`.
> Deposits round up, payouts round down, so the vault can only ever hold a
> surplus of rounding dust (< 1 wei per component per operation), never a
> shortfall.

### Why the fee is skimmed in shares

Three options were considered:

1. **Skim shares (chosen).** Fee is paid in basket shares to `feeRecipient`.
   The backing invariant is preserved exactly regardless of who holds the fee
   shares, it costs one balance update instead of seven token transfers, and
   the recipient can redeem fee shares like anyone else. In phase 2 the
   recipient can be a fee distributor for lockers without changing the vault.
2. Skim basket tokens. Also preserves backing, but costs seven extra
   transfers per operation and leaves the recipient holding seven tokens.
3. Mint extra fee shares (dilution). Breaks the exact backing invariant.
   Rejected.

### Rounding and minimum size

- Deposit amounts round **up** (vault never under-collateralized).
- Payout amounts round **down** (vault never overpays).
- Fee rounds **down**; a tiny operation can pay zero fee. Accepted: gas costs
  more than the fee saved.
- `MIN_SHARES = 1e15` (0.001 share) for both mint and redeem, so rounding
  dust can never dominate a user's operation.
- Direct donations to the vault become stranded surplus. There is deliberately
  no sweep function (see §6). Rounding dust surplus is likewise stranded; it
  is bounded by < 1 wei per component per operation.

### Deposit integrity check

Mint measures the vault's balance delta for every component and reverts unless
exactly the required amount arrived. This makes fee-on-transfer or otherwise
non-standard tokens fail loudly instead of silently under-collateralizing the
vault. Canonical stock tokens are plain ERC-20s, so the check passes for the
intended basket. Transfers use a safe-transfer helper that accepts
no-return-value tokens and rejects `false` returns.

## 3. ERC-8056 multiplier handling (raw vs UI amounts)

Robinhood stock tokens implement ERC-8056 (Scaled UI Amount): raw ERC-20
balances never rebase; instead `uiMultiplier()` (18-decimal fixed point,
1e18 = 1.0) records how many shares one raw token currently represents.
Splits and dividends adjust the multiplier, not balances.
UI/share-equivalent amount = `rawAmount * uiMultiplier / 1e18`.

**Netko accounts exclusively in raw amounts and never reads `uiMultiplier()`.**
Consequences, all intended:

- A split or dividend raises the multiplier; the vault's raw holdings are
  unchanged and each basket share is automatically worth more shares of the
  underlying — exactly as if the holder owned the stocks directly.
- Mint/redeem amounts are multiplier-invariant. There is no conversion, no
  rounding against a moving multiplier, and no arbitrage around scheduled
  multiplier updates.
- The one place the multiplier matters is **choosing units at deploy time**:
  if a component's multiplier is not 1.0 when the vault is deployed, the raw
  unit for a target dollar weight is
  `unitRaw = (targetUSD / sharePriceUSD) * 1e18 / uiMultiplier`.
  The deployer must read each component's live `uiMultiplier()` and apply this.
  The example units in §5 assume multiplier 1.0 and say so.

Tests include a mock stock token with a settable multiplier proving mint/redeem
raw amounts and the backing invariant are unchanged across multiplier updates.

## 4. MarketClock and the fee schedule

`MarketClock` is a pure library: a deterministic function of `block.timestamp`.
No oracle, no keeper, no admin. NYSE regular hours are 09:30–16:00 ET,
Monday–Friday, excluding holidays; early-close days end at 13:00 ET.

| Market state | Fee |
|---|---|
| Open | 10 bps (0.10%) |
| Trading day, within 2h before open or 2h after close | 25 bps |
| Trading day, other closed hours | 50 bps |
| Weekend or holiday | 100 bps (1.00%) = hard cap `MAX_FEE_BPS` |

Rationale: the fee prices staleness. While the market is open, anyone can
check the real price, so mint/redeem is nearly free. As the close recedes and
the next open is far away, the basket's contents are priced on stale data, so
the fee steps up — the same insight as a market-hours-aware exchange fee,
applied to mint/redeem instead of swaps. Because mint/redeem is in-kind, a
wrong clock can never cause a loss of backing; the worst case is a user paying
the capped 1% fee, and `maxFeeBps` lets users refuse that.

Implementation notes:

- ET offset is computed from US DST rules (EDT from the second Sunday of March
  07:00 UTC to the first Sunday of November 06:00 UTC; EST otherwise). No
  hardcoded offsets per date.
- Civil date conversion uses the standard days-from-epoch algorithm.
- Holidays and early closes are a hardcoded table for **2026–2028** from the
  official NYSE Group calendar (announced 2025-12-23), including observed
  holidays (e.g. Fri 2026-07-03, Fri 2027-06-18, Mon 2027-07-05, Fri
  2027-12-24) and the absence of a New Year observance for 2028 (Jan 1, 2028
  is a Saturday; Fri 2027-12-31 is a normal trading day).
  - 2026 holidays: Jan 1, Jan 19, Feb 16, Apr 3, May 25, Jun 19, Jul 3,
    Sep 7, Nov 26, Dec 25. Early closes: Nov 27, Dec 24.
  - 2027 holidays: Jan 1, Jan 18, Feb 15, Mar 26, May 31, Jun 18, Jul 5,
    Sep 6, Nov 25, Dec 24. Early close: Nov 26.
  - 2028 holidays: Jan 17, Feb 21, Apr 14, May 29, Jun 19, Jul 4, Sep 4,
    Nov 23, Dec 25. Early closes: Jul 3, Nov 24.
- **Fail-safe:** outside 2026–2028 the clock reports closed at the cap fee.
  Mint/redeem keep working; nobody gets the low fee on an unverified calendar.
  Extending the table means deploying a new vault (v2) — see §6.
- Unscheduled closures (weather, emergencies) are not modeled; the clock
  follows the published calendar only. Documented limitation.

The clock is the most error-prone component, so its tests are boundary vectors:
bell seconds in EST and EDT, early-close boundaries, every 2026 holiday,
observed-holiday spot checks for 2027/2028, DST transition weekends, and the
Friday-evening → Monday-morning fee steps. Expected timestamps were generated
independently (Python `zoneinfo`, America/New_York), not derived from the
Solidity code.

## 5. Initial basket weights (example, finalized at deploy)

Equal-weight Magnificent 7, target ≈ $700 per basket share, reference prices
2026-12-11 (MarketBeat), assuming `uiMultiplier = 1.0` for every component:

| Symbol | Ref. price | Shares per basket share | Unit (raw wei) |
|---|---|---|---|
| NVDA | $127.24 | 0.785916 | 785916378497327872 |
| AAPL | $340.80 | 0.293427 | 293427230046948352 |
| MSFT | $442.93 | 0.225769 | 225769308920145376 |
| AMZN | $255.50 | 0.391389 | 391389432485322880 |
| GOOGL | $268.86 | 0.371941 | 371940787026705344 |
| META | $684.57 | 0.146077 | 146077099493112448 |
| TSLA | $348.26 | 0.287142 | 287141790616206304 |

Each name is $100 of the $700 basket at reference prices. These units are an
example for design review. The deployer recomputes units at deploy time from
then-current prices **and** live `uiMultiplier()` values (§3), and records the
final units, prices, multipliers, and date in the deployment record. Weights
then drift with prices, like any fixed-share basket; v1 never rebalances.

Equal weight was chosen over cap weight because it is explainable in one
sentence ("$100 of each of the Magnificent 7") and no single name dominates
the basket's behavior.

## 6. No admin, no backdoor

- No owner. No pause. No upgrade proxy. No sweep/withdraw function. Nobody —
  including the deployer and the fee recipient — can move basket tokens out
  of the vault except by redeeming shares they own.
- Basket, units, and `feeRecipient` are fixed at construction. Fee schedule
  constants and the 100 bps cap are compile-time constants in `MarketClock`.
- `feeRecipient` receives fee shares only. It has no other power.
- Plain ETH transfers to the vault revert (no `receive`/`fallback`).
  Force-sent ETH or donated tokens are stranded surplus by design.

What this costs, honestly: if the issuer replaces a stock token contract, or
the holiday table expires after 2028, or governance wants different weights,
v1 cannot adapt. The migration path is deploying v2 and letting holders redeem
from v1 and mint into v2. Immutability is the trust model; migration is the
upgrade path. Phase 2 (§9) deliberately does not add a parameter timelock
or any admin path; governance there is a vote signal for the next basket
version, and v1 parameters stay immutable forever.

## 7. Known risks

1. **Unaudited.** Tests prove specified behavior on tested scenarios; they are
   not an audit and not a security guarantee. Testnet first; external audit
   before any mainnet value.
2. **Issuer risk.** Stock tokens are issued by Robinhood Assets (Jersey)
   Limited. The vault inherits issuer, custody, and corporate-action risk of
   the underlying tokens. Netko adds no protection against the issuer.
3. **Impostor tokens.** Same-name clone stock tokens exist on the chain. The
   vault only ever holds the canonical addresses fixed at construction;
   users must still verify they are depositing canonical tokens (the app must
   make this checkable).
4. **Stale-price arbitrage is economic, not solvency.** In-kind mint/redeem
   cannot be drained by stale prices — you always deposit/withdraw the actual
   basket. The clock fee only prices convenience. Secondary-market price of
   basket shares can still deviate from basket value when markets are closed.
5. **Calendar expiry.** After 2028 the fee sits at the cap until a v2 vault
   with an extended table is deployed. Unscheduled closures are not modeled.
6. **Multiplier edge cases.** If a multiplier ever decreased (reverse split),
   raw-unit accounting still holds; each share simply represents fewer
   underlying shares, mirroring direct ownership. Pending/scheduled multiplier
   updates do not affect the vault because it never reads the multiplier.
7. **Non-standard token behavior.** Fee-on-transfer deposits revert via the
   balance-delta check. A component that later introduces transfer fees or
   pausing would impair redeem; canonical stock tokens do neither today, but
   the issuer controls them. Reentrancy from a hostile component is blocked
   by a guard on mint/redeem; if the component lets the guard's revert
   propagate, the vault surfaces it as `TransferFailed` — the operation
   still reverts atomically with no state change (covered by attack tests).
8. **Liquidity.** Basket shares are only as liquid as secondary markets make
   them. Mint/redeem against the vault is always available in-kind, which is
   the floor under the share price, minus fees and gas.

## 8. Deliberately not built yet

- ~~Lock-to-vote and fee sharing~~ — built in phase 2, see §9.
- Timelocked governance for parameter changes. (The vote in §9 is a signal
  for the next basket version; it is not a parameter timelock and executes
  nothing.)
- Multiple baskets / basket factory.
- Mint/redeem with a single asset via swaps (needs pool integration and
  reintroduces price dependence — explicitly out of the core design).
- The app website, GitHub publication, domain, and X presence (days 2–4 of the
  plan, after contracts and tests; website waits for a visual-direction
  verdict before building).
- Any deployment. Phases 1–2 end with compiled contracts and passing tests,
  including fork tests against the canonical stock tokens (§9.6).

## 9. Phase 2: lock, fee distribution, basket-v2 vote (`NetkoLock`)

One contract does all three jobs. A single contract keeps the trust surface
small: the vault's `feeRecipient` is this contract, vote weight is read from
its own lock state, and there are no cross-contract checkpoint interfaces to
get wrong. No owner, no pause, no upgrade, no sweep — same rules as the vault.

### 9.1 Tokens and deploy order (read this before deploying anything)

`NetkoLock` takes two immutable constructor parameters:

- `govToken`: the project token. It does not exist yet; it launches
  externally with fixed supply. This contract never creates it.
- `feeToken`: the BasketVault itself (fees are paid in Netko Share).

The vault's `feeRecipient` is immutable and must be the lock contract, while
the lock's `feeToken` must be the vault. The addresses are mutually
dependent, so one is predicted. Required sequence:

1. The project token exists (external launch) → `govToken` address known.
2. Predict the BasketVault CREATE address from the deployer nonce that will
   be used in step 4.
3. Deploy `NetkoLock(govToken, feeToken = predicted vault address)`.
4. Deploy `BasketVault(..., feeRecipient = NetkoLock)` using exactly the
   predicted nonce. **Assert the landed vault address equals the prediction**
   and that `vault.feeRecipient() == lock` and `lock.feeToken() == vault`.
5. Place a bootstrap lock **before** the vault's first mint (see §9.3).

If any assertion fails, abandon the pair and redeploy both — nothing has
value during the sequence, but a mismatched pair must never be announced.
Consequence to plan around: **the vault cannot go live before the project token
exists**, because the lock contract needs the governance token address.
The fork test executes this exact sequence against the real stock tokens.

### 9.2 Lock and weight model

- Lock the project token for **1–52 weeks** (the range traders already understand from
  ve-style systems). No early unlock, no penalty exit, non-transferable,
  one lock position per address. Top-up (`increaseAmount`) and extension
  (`extendDuration`, up to 52 weeks from now) are allowed while active;
  after expiry, withdraw and re-lock.
- **Weight is fixed, not decaying:** `weight = amount * duration / 52 weeks`,
  set at lock time. Top-ups add weight priced on the remaining duration;
  extensions add weight on the full amount for the extension period. Weight
  never decreases except by withdrawal.
- Why fixed instead of veCRV-style linear decay: the fee distributor is an
  accumulator (below), which is exact only when weight is constant between
  settlements. Decaying weight would need epoch/checkpoint accounting to
  distribute fees fairly — substantially more machinery and audit surface
  for a cosmetic difference. The honest tradeoff: a lock near expiry keeps
  its full weight until withdrawal. That is defensible — the capital stayed
  committed for the whole term — but it is not identical to veCRV and the
  app must not describe it as decaying.
- Flash-lock resistance: minimum duration is one week and weight is
  duration-priced, so matching a 52-week locker's weight for one week costs
  52× the capital, committed for that week. There is no same-block lock,
  vote, and exit.

### 9.3 Fee distribution

- Vault fees arrive as Netko Share at the lock contract. Anyone may call
  `sync()`, which folds the newly arrived balance into an accumulator
  (`accPerWeight += amount * 1e18 / totalWeight`). Each locker's entitlement
  is `weight * accPerWeight / 1e18 - debt`, settled into `claimable` before
  every weight change, paid out by `claim()` (pull-based). Conservation:
  `feeBalance + claimedTotal == total fees received`, fuzz-tested.
- Rounding dust per sync is bounded by `totalWeight / 1e18` wei of Netko Share
  (≤ 1e-9 token even if the entire supply were locked) and stays stranded;
  there is no sweep.
- `sync()` reverts while `totalWeight == 0`, so fees are never credited to
  an empty set; they wait in the balance and the first sync after a lock
  exists distributes them to whoever is locked then. That is why step 5 of
  the deploy order (bootstrap lock before first mint) is mandatory: without
  it, early fees would go to the first later locker instead of being spread
  from the start.
- Fee-sniping bound: locking just before a large sync captures a pro-rata
  share, but weight is duration-priced and capital is committed for at
  least a week; and because `sync()` is permissionless, anyone can sync
  first and deny the snipe. Both directions are covered by tests.
- Principal safety: `withdraw()` settles fees into `claimable` but does not
  transfer fee tokens, so returning locked project tokens never depends on the fee
  token behaving. Fees remain claimable after withdrawal.
- Donations: Netko Share sent directly to the contract is distributed to
  lockers on the next sync. Project tokens sent directly are stranded (no sweep).

### 9.4 Vote: a binding signal for the next basket, nothing more

The v1 basket is immutable (§6). **A vote cannot change the running vault,
rebalance it, move funds, or execute anything on-chain.** What it does:

- A locker whose lock extends past the voting end may `propose` a basket
  composition (tokens + units, same validation as the vault constructor)
  for the **next** vault version, with a `descriptionHash` pointing at an
  off-chain rationale.
- Voting period is 7 days. Voters need lock weight and a lock extending
  past the voting end, so voted weight stays committed through the
  decision. A fresh minimum (1-week) lock therefore cannot vote on a fresh
  proposal. Votes can be re-cast (replacing weight at current lock weight)
  until the period ends.
- A proposal **passes** if `forWeight > againstWeight` and voted weight
  reaches a 10% quorum of total weight at proposal creation.
- Execution of a passed proposal means: deploy a v2 vault with the voted
  composition (and a new lock contract pointing at it), and let holders
  migrate voluntarily by redeeming v1 and minting v2. The contract cannot
  force the team to do this, and the app must say so plainly: a passed vote
  is a public, weight-backed commitment signal, not trustless execution.
  Anyone can also deploy a v2-style vault without a vote — the vote's value
  is coordination and legitimacy, not permission.

### 9.5 Phase-2 risks

1. **Unaudited**, same as phase 1. Testnet first; external audit before any
   mainnet value in the lock contract (it will hold locked project tokens).
2. **Deploy-sequence risk.** The predicted-address dance (§9.1) is an
   operational risk, not a contract risk: a slipped nonce produces a
   mismatched pair that must be abandoned, never announced. Assertions in
   step 4 are mandatory.
3. **Governance-token assumption.** The project token is assumed to be a plain ERC-20.
   Lock deposits verify the exact balance delta, so a fee-on-transfer
   governance token reverts instead of under-collateralizing locks.
4. **Weight concentration.** Fixed weight rewards long locks linearly;
   a single large 52-week locker can dominate fees and votes. That is the
   model working as specified, not a bug — but quorum is measured against
   total weight, so low participation can make proposals fail by default.
5. **Vote non-execution.** See §9.4. Do not market the vote as controlling
   the v1 basket.
6. **Lock expiry cliff.** Weight leaves all at once at withdrawal; fee
   shares for remaining lockers jump. Inherent to fixed weight.

### 9.6 Fork verification (phase 2)

`test/Fork.t.sol` forks Robinhood Chain mainnet (4663) and proves, against
the canonical tokens in §1: symbols and 18 decimals, positive supply,
readable `uiMultiplier()` (several are not exactly 1.0 — dividends folded
in, and the value is time-dependent), plain transfer/allowance behavior,
the §9.1 deploy sequence, and a full mint → fee sync/claim → redeem cycle
with exact raw amounts (multiplier-invariant, §3). Fork tests are opt-in
via `NETKO_FORK_RPC` and skip without it; a skip is not a pass. Recorded
results are in `TEST-REPORT.md`.
