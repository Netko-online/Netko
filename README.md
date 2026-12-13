<p align="center">
  <img src="brand/netko-logo.jpg" alt="Netko" width="160">
</p>

<h1 align="center">Netko</h1>

<p align="center">
  <strong>One share. Seven stocks. A fee that knows what hour it is.</strong>
</p>

<p align="center">
  Website: <a href="https://netko.online">netko.online</a> ·
  X: <a href="https://x.com/netko_online">@netko_online</a>
</p>

---

Netko is an in-kind basket vault for the Magnificent 7 stock tokens on
[Robinhood Chain](https://docs.robinhood.com/chain/). Deposit the seven
canonical stock tokens — NVDA, AAPL, MSFT, AMZN, GOOGL, META, TSLA — in
fixed proportions, and hold one share instead: **Netko Share**. Redeem at
any time and the seven stocks come back. There is no price oracle, no
liquidation engine, and no rebalancing: the vault is fully backed by
construction, because what goes in is exactly what comes out.

The one thing Netko prices is **time**. Stock tokens trade around the
clock, but the New York market does not. Mint and redeem fees follow the
NYSE market clock, so using the vault while the underlying market is
closed costs more than using it while the market is open:

| When (New York time)                     | Mint / redeem fee |
|------------------------------------------|-------------------|
| Market open (09:30–16:00 ET)             | **0.10%**         |
| Within two hours of the bell             | **0.25%**         |
| Weekday, market closed                   | **0.50%**         |
| Weekend or NYSE holiday (hard cap)       | **1.00%**         |

## How it works

**Mint.** You deposit each of the seven stock tokens in the vault's fixed
proportion (`unit[i]` per share, set once at deployment and immutable in
v1). The vault verifies every deposit by balance delta — a token that
delivers less than promised reverts the whole mint — and issues Netko
Share, minus the clock fee.

**Redeem.** Burn Netko Share and withdraw the same fixed proportion of
the seven stocks, minus the clock fee. Redemption never depends on a
price feed or on anyone else's liquidity: your share is a receipt for
stocks already sitting in the vault.

**The fee.** Skimmed in shares, not in stock tokens, and sent to the
lock contract. Fee shares are backed exactly like any other share, so
the backing invariant holds at every step. Callers pass a `maxFeeBps`
cap as slippage protection against the clock ticking into a higher tier
mid-transaction.

**The clock.** `MarketClock` is a pure function of the block timestamp:
US daylight-saving transitions, the 2026–2028 NYSE holiday and
early-close calendar, and a fail-safe to the cap fee outside the table.
No keeper, no oracle, nothing to go stale.

**Dividends and splits.** Robinhood stock tokens fold corporate actions
into an ERC-8056 `uiMultiplier`; raw balances never rebase. Netko
accounts purely in raw amounts and never reads the multiplier, so
dividends and splits pass through to share holders automatically.

**Lock, earn, vote.** Holders of the project token (launched separately;
it does not exist yet) can lock it in `NetkoLock` for 1–52 weeks. Weight
is `amount × duration / 52 weeks`, fixed for the lock's life. Lockers
earn a pro-rata share of mint/redeem fees through a pull-based
accumulator anyone can sync, and vote on the composition of the next
basket version. The v1 basket is immutable, so a passed vote is a
binding public signal to deploy v2 and migrate voluntarily — the
contract records the vote; it cannot force execution. The design
document states this limit plainly.

**No admin.** Neither contract has an owner, a pause switch, an upgrade
path, a sweep function, or any withdrawal path for anyone. The basket,
the proportions, the fee recipient, and the governance token are fixed
at construction. If the design ever needs to change, the answer is a
new deployment and voluntary migration — not a key held by the team.

## Architecture

```
contracts/
  BasketVault.sol        Vault + Netko Share ERC-20 in a single contract.
                         In-kind mint/redeem, balance-delta deposit
                         verification, fee skimmed in shares.
  MarketClock.sol        NYSE market-clock library. Pure timestamp
                         function: DST, holidays, early closes,
                         fail-safe cap fee.
  NetkoLock.sol          Project-token lock (1–52 weeks), pro-rata fee
                         distributor, next-basket vote.
  interfaces/IERC20.sol  Minimal ERC-20 interface.
```

Deployment order matters: the vault's fee recipient is the lock
contract, and the lock's fee token is the vault, so the vault address
is predicted from the deployer nonce before either is deployed, and a
bootstrap lock is placed before the first mint. The full sequence, with
its failure mode (wrong nonce = discard the pair, never announce), is
specified in [`design.md`](design.md) §9.1.

Deployed sizes (solc 0.8.28, optimizer 200 runs): `BasketVault` 7,495
bytes, `NetkoLock` 7,894 bytes — both far under the 24,576-byte limit.
`MarketClock` is an internal library inlined into `BasketVault`.

## Canonical stock tokens

Only the canonical Robinhood Chain stock tokens may ever be used as
basket components. Same-name impostor tokens exist; always verify
addresses against the
[official Robinhood Chain documentation](https://docs.robinhood.com/chain/).

| Symbol | Canonical address (Robinhood Chain, chain 4663) |
|--------|--------------------------------------------------|
| NVDA   | `0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC`     |
| AAPL   | `0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9`     |
| MSFT   | `0xe93237C50D904957Cf27E7B1133b510C669c2e74`     |
| AMZN   | `0x12f190a9F9d7D37a250758b26824B97CE941bF54`     |
| GOOGL  | `0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3`     |
| META   | `0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35`     |
| TSLA   | `0x322F0929c4625eD5bAd873c95208D54E1c003b2d`     |

The per-share proportions are finalized once, at deployment, from live
prices and multipliers. Any proportions shown before deployment are
design examples, not final values.

## Tests

**128 tests**, including a mainnet-fork proof against the seven real
canonical stock tokens. Full evidence, including what is *not* proven,
is in [`TEST-REPORT.md`](TEST-REPORT.md).

Requires [Foundry](https://book.getfoundry.sh/):

```bash
forge test
# 124 passed, 0 failed, 1 skipped (the fork suite skips without an RPC)
```

Fork tests against Robinhood Chain mainnet (opt-in; a skip is not a
pass):

```bash
NETKO_FORK_RPC=https://rpc.mainnet.chain.robinhood.com \
  forge test --match-contract ForkTest -vv
# 4 passed, 0 failed
```

Coverage highlights:

- **Market clock** — bell boundaries in EST and EDT, every 2026 NYSE
  holiday, early closes, DST transitions, an exhaustive noon-ET sweep
  of all 365 days of 2026 against an independently generated calendar,
  and the out-of-range fail-safe.
- **Vault** — exact mint/redeem amounts at all four fee tiers,
  `maxFeeBps` protection, ERC-8056 multiplier changes up and down,
  donations and surplus handling.
- **Attack surface** — reentrancy on mint/redeem/lock/claim,
  fee-on-transfer and other non-standard tokens, flash-lock and
  fee-sniping bounds, and a no-admin-function surface check.
- **Fuzzing** (512 runs each) — the backing invariant and share
  conservation after every step of random multi-actor sequences, fee
  conservation and solvency in the lock, pro-rata fairness within the
  documented accumulator dust bound.
- **Fork proof** — all seven canonical tokens verified (symbol,
  18 decimals, live `uiMultiplier()`), real transfer/allowance
  behavior, and a full mint → fee sync/claim → redeem cycle at exact
  raw amounts on real balances.

Compile artifacts (ABI + bytecode) with solc-js:

```bash
npm install
node compile.js
```

## Status — read this before trusting anything

**Unaudited. Not deployed anywhere. Testnet first. No token launched.**

- The contracts in this repository have **not been audited** by anyone.
  Passing tests are evidence, not a security guarantee.
- Nothing has been deployed to any network, testnet included. There
  are no official Netko contract addresses yet; anything claiming
  otherwise is not us.
- The project token does not exist yet. Netko Share (the vault receipt,
  symbol `NETKO-SHARE`) is a different thing from the project token and
  is not tradeable until the vault is deployed.
- Known limits, stated plainly: the holiday table ends after 2028 (the
  fee then pins at the cap until a v2 vault); unscheduled NYSE closures
  are not modeled; the vote signals the next basket but cannot execute
  it; and holders inherit the issuer and custody risk of the underlying
  Robinhood stock tokens in full. See [`design.md`](design.md) for the
  complete risk list.
- Do not put real funds into any deployment of this code without an
  independent audit.

The website is live at [netko.online](https://netko.online) with a live
market clock, live on-chain multipliers, and mint/redeem calculators
that run the exact contract arithmetic — with the action buttons
disabled until the contracts are deployed. Preparation order is
deliberate: contracts and tests, public code, website, testnet
deployment, and launch only when everything is ready.

## Repository layout

```
contracts/     BasketVault, MarketClock, NetkoLock, IERC20 interface
test/          Unit, attack, fuzz, and mainnet-fork suites + mocks
brand/         Project logo assets
design.md      Full specification, decisions, and known risks
TEST-REPORT.md Test evidence and honest limits
SECURITY.md    Security status and disclosure
compile.js     solc-js artifact compiler
foundry.toml   Foundry configuration (solc 0.8.28, cancun)
```

## License

[MIT](LICENSE)
