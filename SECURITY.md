# Security

## Status

**These contracts are unaudited and have not been deployed to any
network, testnet included.** No independent security audit has been
performed. The test suite (see [`TEST-REPORT.md`](TEST-REPORT.md)) is
evidence of careful development, not a security guarantee.

Do not deploy this code with real funds, and do not put real funds into
any deployment of it, without an independent audit.

## Design posture

- **No admin keys.** Neither `BasketVault` nor `NetkoLock` has an
  owner, pause, upgrade, sweep, or privileged withdrawal path. The
  basket composition, per-share proportions, fee recipient, and
  governance token are immutable after construction.
- **No price oracle.** Mint and redeem are in-kind at fixed
  proportions, so there is no feed to manipulate and no liquidation
  path.
- **Balance-delta deposits.** Every deposit is verified against the
  actual received amount; fee-on-transfer or otherwise non-standard
  tokens revert rather than silently under-collateralizing the vault.
- **Fail-safe clock.** Outside its 2026–2028 NYSE calendar table, the
  market clock charges the maximum fee rather than guessing.
- **Known limits** are documented in [`design.md`](design.md),
  including the post-2028 calendar behavior, unmodeled unscheduled
  market closures, the social (non-executing) nature of the basket
  vote, and the inherited issuer/custody risk of the underlying
  Robinhood stock tokens.

## Reporting a vulnerability

If you find a security issue in this code, please open a GitHub issue
in this repository describing the problem and, if possible, a minimal
reproduction. Because nothing is deployed yet, public disclosure
through an issue is appropriate at this stage; this policy will be
revisited before any mainnet deployment.

Reports that include a failing test case are especially welcome.
