# LP exit flow

How `withdraw` and `emergencyWithdraw` move through `NetVault` and `NetAccountant`. The two exits share
the sync before them and the settlement after them; they differ only in the drift guard and in the prices
the fee is evaluated at. Fee rule: spec §2.5.

## Vault

```mermaid
flowchart TD
    W["withdraw(shares, to)"] -->|"unlock(WITHDRAW)"| CB
    E["emergencyWithdraw(shares, to)"] -->|"unlock(EMERGENCY)"| CB
    CB["unlockCallback"] --> S["_sync<br/>poke modifyLiquidity(0) → hook _touch meters the block<br/>take fees to idle, accrue idx"]
    S -->|WITHDRAW| GW["_withdraw<br/>_requireShares → sharesBefore<br/>√P̂, V(P̂), _requireNoDrift(√P̂)"]
    S -->|EMERGENCY| GE["_emergencyWithdraw<br/>_requireShares → sharesBefore<br/>√P̂, V(P̂), live √p from getSlot0, V(p)"]
    GW -->|"accountant.onWithdraw(lp, shares, sharesBefore, √P̂, V(P̂))"| F["(fee, excess, hodlPnl)"]
    GE -->|"accountant.onEmergencyWithdraw(…, √P̂, V(P̂), √p, V(p))"| F
    F --> X["_settleExit"]
    X --> R["_redeem: pro-rata idle + modifyLiquidity(−lRem), take"]
    R --> B["_burn shares"]
    B --> P["splitFee at √P̂ → curator; rest → to"]
    P --> EV["emit ExitFee, Withdrawn"]
```

- `_sync` runs first in every unlock, so the fee is booked at the supply, liquidity and indices of this
  sync, with the fees just collected included in V.
- `_requireNoDrift` reverts `Drift` past `MAX_DRIFT_BPS` between the live price and P̂. The emergency path
  skips it and pays the larger fee instead.
- The fee is token1 value; `_settleExit` splits it into tokens at P̂ on both paths.

## Accountant

```mermaid
flowchart TD
    OW["onWithdraw"] --> C
    OE["onEmergencyWithdraw"] --> C
    C["_checkpointForExit(lp, sharesBefore)<br/>_checkpoint at idx and Φ_G, _ctx, _totals once"]
    C -->|guarded| F1["_exitFeeAt(√P̂, V(P̂))"]
    C -->|emergency| F2["_exitFeeAt(√P̂, V(P̂)) and _exitFeeAt(√p, V(p))<br/>same totals, keep the larger fee"]
    F1 --> K["_closeOrShrinkAccount<br/>all shares: delete; else _scale to the rest"]
    F2 --> K
    K --> RET["return (fee, excess, hodlPnl)"]
```

- `_totals` (fees, LVR, benchmark and costs since the checkpoint) does not depend on the exit price, so one
  read serves both fee evaluations.
- `_exitFeeAt` takes the price for the HODL basis and the vault value: excess E' after the hurdle, H =
  the LP's share of V minus its deposit valued at that price, and `NetMath.perfFee` rounds down.
- On a tie or when the live fee is lower, the emergency exit charges the fee at P̂, so at p = P̂ it equals
  `withdraw`. `ExitFee` emits the excess and H of the fee it charged.
- `previewExitFee` runs the same `_totals` + `_exitFeeAt` at P̂ without writing.
