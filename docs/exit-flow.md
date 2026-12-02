# LP exit flow

How `withdraw` and `emergencyWithdraw` move through `NetVault` and `NetAccountant`. The two exits share
the sync before them and the settlement after them; they differ only in the drift guard and in the prices
the fee is evaluated at. Fee rule: spec §2.5.

## Vault

```mermaid
flowchart TD
    W["withdraw(shares, to)"] -->|"unlock(Action.Withdraw)"| CB
    E["emergencyWithdraw(shares, to)"] -->|"unlock(Action.EmergencyWithdraw)"| CB
    CB["unlockCallback"] --> S["_syncIndices → √P̂<br/>poke modifyLiquidity(0) → hook _touch meters the block<br/>take fees to idle, accrue indices; then holdings"]
    S -->|Withdraw| GW["_withdraw(args, holdings, √P̂)<br/>_requireRedeemable → sharesBefore<br/>V(P̂), requireWithinDrift(√p, √P̂)"]
    S -->|EmergencyWithdraw| GE["_emergencyWithdraw(args, holdings, √P̂)<br/>_requireRedeemable → sharesBefore<br/>V(P̂), live √p from getSlot0, V(p)"]
    GW -->|"accountant.onWithdraw(lp, redeemed, sharesBefore, atHat)"| F["ExitQuote {fee, excessOverHurdle, pnlVsHodl}"]
    GE -->|"accountant.onEmergencyWithdraw(…, atHat, atLive)"| F
    F --> X["_settleExit"]
    X --> R["_redeem: redeemedHoldingsDown → pro-rata idle + modifyLiquidity(−ΔL), take"]
    R --> B["_burn shares"]
    B --> P["feeInTokensDown at √P̂ → curator; rest → to"]
    P --> EV["emit ExitFee, Withdrawn"]
```

- `_syncIndices` runs first in every unlock, so the fee is booked at the supply, liquidity and indices of
  this sync, with the fees just collected included in V. The P̂ it reads and the holdings built after it are
  passed to the exit (`docs/vault-design.md`, "Dispatch").
- `VaultMath.requireWithinDrift` reverts `Drift` past `maxDriftBps` between the live price and P̂. The
  emergency path skips it and pays the larger fee instead.
- The fee is token1 value; `_settleExit` splits it into tokens at P̂ on both paths.

## Accountant

```mermaid
flowchart TD
    OW["onWithdraw"] --> C
    OE["onEmergencyWithdraw"] --> C
    C["_exitBooking(account, redeemed, sharesBefore)<br/>vault + benchmark indices, accruedSince, ExitFee.pnlSinceEntry once"]
    C -->|guarded| F1["ExitFee.quote(…, atHat)"]
    C -->|emergency| F2["ExitFee.higherFee(quote(…, atHat), quote(…, atLive))<br/>same P&L, keep the larger fee"]
    F1 --> K["_closeOrKeepRest<br/>all shares: account.close(); else account.keepFraction(rest)"]
    F2 --> K
    K --> RET["return ExitQuote"]
```

- The P&L since entry (`pnlSinceEntry`: fees, LVR, benchmark and costs) does not depend on the exit price,
  so one booking serves both quotes.
- `ExitFee.quote` takes a `Valuation` (the price for the HODL basis and the vault value at it): E' =
  excess over the hurdle minus the carry, H = the LP's share of V minus its principal valued at that price,
  and `ExitFee.performanceFee` rounds down.
- On a tie or when the live fee is lower, the emergency exit charges the fee at P̂, so at p = P̂ it equals
  `withdraw`. `ExitFee` emits E' (`excessOverHurdle`) and H of the quote it charged.
- `previewExitFee` runs the same booking (with the indices a sync now would book) and `quote` at P̂ without
  writing.
- Step names and signatures: `docs/accountant-design.md`.
