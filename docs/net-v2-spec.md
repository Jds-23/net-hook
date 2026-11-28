# Net v2: consolidated design spec

Net is a Uniswap v4 hook that charges a curator's performance fee on (fees − LVR) above a full-range benchmark, capped at the LP's P&L vs HODL. This spec merges the three fix reports (`fixes/sampling.md`, `fixes/precision-sparse.md`, `fixes/attribution-gaming.md`) into one design, and settles which LVR estimator to use. Target chain: Unichain (1s blocks).

Reconciliation scripts (new; existing files untouched). Run each from `sims/fixes/` with `../../.venv/bin/python <script>`:

| Script | Content |
|---|---|
| `reconcile_engine.py` | `sampling_engine` copy with block time, fee tier, noise flow and sparse activity as parameters. Holds estimators A, B, B1 and R, and the attack-as-displacement evaluator. |
| `reconcile_accuracy.py [config…]` | Accuracy, σ sweep and demo metric. 48 paths × 7 d, σ 0.3–1.2, same seeds for every estimator. |
| `reconcile_window.py` | Window length per fee tier, including a two-scale variant of A. |
| `reconcile_attack.py [block_s]` | Upward and downward attacks on A, B and R50. 12 seeds, same paths. |
| `reconcile_stub.py` | Exit-stub rules for A: random exit, hindsight exit, 20-minute holds. |

## 0. Decision

**Winner: A, the window-mean meter** (sampling.md design G), with a window length set per fee tier: **600s for pools ≤ 5bp, 3600s for 30bp**. B (two-scale realised variance) is not used, and no hybrid is used either.

| Criterion | A, window mean | B, two-scale RV | Verdict |
|---|---|---|---|
| Accuracy, 5bp, 1s blocks | narrow bias −3.3 ± 3.6, MAE 16.7, corr 0.972 | −3.8 ± 3.7, MAE 17.0, corr 0.970 | tie |
| Accuracy, 30bp, heavy noise | 1.16× LVR at 600s; **1.01× at 3600s** | 1.06× at 600s; 1.01× at 1200s | B is better at equal W; A matches it with a longer W |
| Upward attacks, worst case (1s, LVR-only, self-revert) | 89% of TVL (20% push held for 5 windows) | 142% | both far above any realistic curated share |
| **Downward attacks** (curator deflates LVR → LPs overcharged) | **≥ 3,400%**. Increments are squares, so the meter can only be pushed toward 0. | **511%** at 1s; **46% at 12s**. A square wave of half-period H drives the two-scale difference *negative*. | **A** |
| Gas per first touch (1s) | ≈ 6–7k: 1 SLOAD + 1 SSTORE | ≈ 25–30k: ring buffer, global accumulator and stub sums every block | **A** |
| Untouched blocks | exact, O(1) | exact only with an O(min(gap, N)) back-fill: ≈ 0.4M gas at gap ≥ 600, ≈ 2M at N = 3600 | **A** |

A two-scale variant of A (`2·A_W − A_{W/2}`, `reconcile_window.py`) fixes A's bias in the 30bp regime. It brings back B's flaw, though: per-window increments can go negative, which reopens the square-wave deflation attack. Rejected. The longer window gets the same accuracy, and it also raises attack costs, which scale with W.

## 1. Comparison tables (same paths for all estimators)

Estimators:
- **A**: window mean, W = 600s, ×3/2.
- **B**: `2·RV_N − RV_H`, N = 600s, H = 300s, overlapping windows, each term attributed by its own window start.
- **B1**: B with both terms attributed by x_{k−N}, so it needs a single accumulator family. Its accuracy equals B's to ±0.5 bps.
- **R50**: the old spike, random 1-in-50 *blocks*.
- **R600s**: random 1-in-600s.

Excess is curator minus full range, in bps of capital per week. Bias is hook minus true.

### 1.1 Accuracy (`reconcile_accuracy.py`, 48 paths)

| Config | Est. | LVR ratio | Narrow bias ± SE | Narrow MAE | Narrow corr / sign | Wide bias | Wide MAE | Wide corr / sign |
|---|---|---|---|---|---|---|---|---|
| **1s 5bp** | A | 1.008 | −3.3 ± 3.6 | 16.7 | 0.972 / 94% | −1.1 | 5.2 | 0.936 / 98% |
| | B | 1.012 | −3.8 ± 3.7 | 17.0 | 0.970 / 92% | −1.5 | 5.9 | 0.923 / 98% |
| | R50 | 0.874 | +36.5 ± 3.3 | 36.5 | 0.978 / 100% | +17.4 | 17.4 | 0.951 / 100% |
| | R600s | 0.987 | +1.1 ± 4.1 | 19.2 | 0.960 / 96% | +1.7 | 5.8 | 0.931 / 100% |
| **1s 5bp, 5% activity** | A | 1.001 | −0.7 ± 3.8 | 17.2 | 0.972 / 100% | −0.2 | 5.1 | 0.989 / 100% |
| | B | 1.012 | −3.7 ± 3.8 | 17.5 | 0.970 / 100% | −1.6 | 5.6 | 0.986 / 100% |
| | R50 | 0.980 | +6.6 ± 6.1 | 31.0 | 0.922 / 96% | +2.3 | 10.6 | 0.951 / 96% |
| | R600s | 0.946 | +2.1 ± 20.5 | 95.1 | 0.457 / 81% | +4.5 | 33.7 | 0.692 / 88% |
| **1s 30bp** (noise sd 15bp, heavy) | A (600s) | 1.163 | −62.1 ± 8.5 | 68.6 | 1.000 | −21.8 | 22.5 | 0.998 |
| | B (600/300s) | 1.056 | −21.7 ± 5.3 | 33.3 | 1.000 | −6.7 | 9.7 | 0.999 |
| | R50 | 2.571 | −573 | 573 | 0.999 | −219 | 219 | 0.951 |
| **12s 5bp** | A | 0.998 | +1.0 ± 2.9 | 13.6 | 0.984 / 96% | −0.2 | 4.7 | 0.986 / 98% |
| | B | 1.005 | −1.8 ± 3.4 | 14.6 | 0.980 / 92% | −1.2 | 5.1 | 0.984 / 98% |
| | R50 | 0.989 | +1.0 ± 4.7 | 22.6 | 0.963 / 92% | +1.2 | 7.8 | 0.968 / 98% |
| 12s 30bp heavy | A / B | 1.188 / 1.084 | −72.1 / −34.9 | 74.1 / 40.3 | 1.000 | −26.8 / −12.4 | 27.0 / 14.4 | 0.998 / 0.999 |
| 12s 5bp, 5% activity | A / B | 0.921 / 0.936 | +21.7 / +17.8 | 22.8 / 19.5 | 0.996 | +9.7 / +7.6 | 9.7 / 8.0 | 0.998 |
| 1s 5bp, fees ≈ 0.97 LVR | A / B | 1.008 / 1.012 | −3.0 / −3.7 | 17.0 / 17.3 | 0.877 / 0.863; 92% / 92% | −1.0 / −1.6 | 5.3 / 5.9 | 0.921 / 0.906 |
| 1s 5bp, fees ≈ 0.86 LVR | A / B | 1.007 / 1.012 | −2.9 / −3.7 | 17.1 / 17.3 | 0.836 / 0.810; 88% / 90% | −1.0 / −1.5 | 5.3 / 5.9 | 0.918 / 0.902 |

**σ sweep** (1s 5bp, narrow bias / MAE by σ bucket 0.30–0.51 · 0.53–0.74 · 0.76–0.97 · 0.99–1.20):
- A: +3.4/5.3 · −4.5/9.9 · −6.2/17.1 · −5.7/34.7
- B: +2.1/4.6 · −5.0/10.2 · −6.5/16.2 · −5.8/37.2
- R50: +23.6/23.6 · +41.4/41.4 · +43.5/43.5 · +37.7/37.7

MAE grows with σ for both estimators. That is r²-vs-QV sampling noise, not bias.

**Window length per fee tier** (`reconcile_window.py`, 24 paths; LVR ratio, narrow bias / MAE):

| Config | A 600s | A 1800s | **A 3600s** | B 600/300s | B 1200/600s | B 3600/1800s |
|---|---|---|---|---|---|---|
| 1s 5bp | **1.006, −1.7/12.4** | 1.001, −4.1/22.9 | 1.008, −6.8/33.3 | 1.007, −3.9/14.2 | 1.001, −0.8/22.8 | 1.004, −4.2/36.1 |
| 1s 30bp, heavy noise | 1.162, −67.9/68.8 | 1.027, −19.1/28.9 | **1.014, −14.5/34.4** | 1.053, −26.8/34.9 | 1.008, −7.9/21.1 | 1.006, −9.2/35.8 |
| 1s 30bp, thin noise (fees ≈ LVR) | 0.764, +78.4/78.8 | 0.928, +24.3/37.3 | **0.978, +6.1/35.1** | 0.805, +66.9/68.3 | 0.926, +27.7/39.1 | 0.992, +2.5/36.3 |

A 30bp fee band makes the pool price sticky. That biases A down when flow is thin and up when noise is heavy, and both biases fade by 3600s. **W = 3600s for 30bp pools.** At 5bp, W = 600s is best: going longer only adds noise.

The **fees ≈ 1.8× LVR** figure in sampling.md is an unweighted per-seed mean (1.87 here; seeds range from 4.59 at σ 0.3 to 1.02 at σ 1.2). The pooled ratio is 1.36. Noise fees are constant while LVR ∝ σ².

### 1.2 Attacks (`reconcile_attack.py`)

Setup: narrow ±5% curator, perf 20%, 12 seeds. "Gain" is the change in measured narrow excess in the attacker's favour.

How to read the break-even numbers:
- Break-even = cost / (perf × gain), expressed as the curated share of pool TVL above which the attack pays.
- The first figure uses the self-revert cost (the attacker wins both the top and the end of every block). The figure in brackets uses arbs-revert cost (anyone may back-run a displaced pool under priority ordering).
- LVR-only figures are shown. For upward attacks, counting the attack's fees, no attack ever pays.
- For downward attacks, the "fees counted" gain is the curator paying fees into its own range. That is wash trading, which never pays (`gaming_wash.py`), so LVR-only is the meaningful column.

**Upward** (inflate measured LVR; the attacker is the vault LPs, dodging the fee). 1s blocks, W = 600, H = 300 blocks:

| Attack | A | B | R50 (old) |
|---|---|---|---|
| 50 × 1% single-block push | never | never | 70% [384%] |
| 50 × 1% straddle a window edge (+1% for 25 blocks before, −1% for 25 after), aimed at A | 9,326% | never | 110% |
| 50 × 1% held 25 blocks | 22,192% | never | 133% |
| 50 × 1% held 300 blocks (= H) | 2,371% | **never** (B cancels holds ≤ H) | 628% |
| 50 × 1% held 450 / 600 blocks | 1,898% / 1,809% | 1,968% / 1,338% | 964% / 1,306% |
| Re-push every block for 5 whole windows, 1% / 5% / 20% | 771% / 220% / **89%** [4,240 / 5,609 / 8,974%] | 1,144% / 331% / 142% [6,294 / 8,435 / 14,303%] | 1,221% / 330% / 142% |

**Downward** (deflate measured LVR; the attacker is the curator, so LPs are overcharged). 1s:

| Attack | A | B | R50 |
|---|---|---|---|
| Square wave ±d/2, half-period H (300 blocks), 50 cycles, d = 1 / 2 / 4 / 8 / 10% | **never** (all d) | 2,294 / 1,174 / 664 / **511** / 763% [6,881–19,459%] | never |
| Square wave 4%, half-period H/2 | never | 27,478% | never |
| Square wave 4%, half-period W | never (inflates) | never (inflates) | never |
| Lag: first ½ of every window held at the previous window's mean (trade against each move at the boundary) | 4,732% [12,120%] | 1,884% [4,826%] | never |
| Lag: first 1/10 of every window | **3,410%** [6,656%] | 4,539% [8,860%] | never |
| Lag ½, only the top-10% move windows (hindsight) | 3,414% [12,251%] | 2,013% [7,226%] | never |
| Delay the whole path by H blocks | never | never | never |

**12s blocks** (same W in seconds = 50 blocks, so attacks are 12× cheaper per window):
- Upward re-push 20%: A 9% [926%], B 14% [1,426%].
- Straddle aimed at A: A 121% [664%], B never.
- Downward square wave 8%: **B 46% [951%]**, A never.
- Downward lag 1/10: A 377%, B 521%.

On 12-second chains use W ≥ 3600s.

**Mechanism.** A books 1.5·(Δ window mean)², which is ≥ 0. A curator can only drag means toward each other, and that costs a displacement in every block of the window. B books `2·RV_N − RV_H`. A square wave of period N leaves RV_N unchanged and raises RV_H by d² per block, so the booked LVR falls by d²/H per displaced block. That reduction is unbounded and can make total measured LVR negative. Gain is quadratic in d and cost is linear, so bigger waves are cheaper per unit of gain until the price leaves the range.

**Trust assumption: the sequencer.** If the sequencer censors arbitrage on the pool for a whole window, a single push held for W costs about one swap. Break-even then falls to ≈ 0.4% of TVL at 5% (sampling.md §6; consistent with the 5% re-push row above, 375 bp for 3,000 pushes → 0.625 bp for one push per window). This works in both directions: a censoring sequencer can also hold the pool at a stale price to deflate LVR. It breaks the TEE's priority-ordering rule and is visible on chain (the pool sits off the CEX for 600+ blocks). No on-chain meter can defend against it. **Net v2 assumes the Unichain sequencer does not censor arbitrage on a pool for a full window.** A longer W raises the cost of every non-censoring attack linearly.

### 1.3 Correction: the "31% break-even" in Stage 7.2 was a sign error

Stage 7.2 finding 5 reported that the random schedule raises break-even to **31%** / 176%. That number took `abs()` of a damage of about **+20 bps**. The change was in the curator's *favour*: the attack's fees outweighed the LVR inflation, so the attack **never** paid. sampling.md §4.2 ("Correction to Stage 7.2 finding 5") reproduces the same sign (+28 bps) and gives the honest conservative number, which is LVR-only. On 1s blocks with an honest builder it is 402% (1% pushes). With a grinding builder it is 2–3%.

`attribution_attack.py` uses the same `abs()`. Its "Richardson 4,677%" is |+0.1|, meaning the attack does not move the meter, which should read "never". The finding in the Stage 7.2 summary that "manipulation can only inflate measured LVR" is also false for B (square wave above). For A it is true only up to costly lag attacks (≥ 3,400% at 1s).

### 1.4 Storage and gas per first touch (Unichain, 1s blocks, W = 600 blocks)

Costs are EIP-2929/2200. The `slot0` read is warm in both cases, because PoolManager reads `slot0` in `checkPoolInitialized` before the hook runs.

| | A, window mean | B, two-scale (N = 600, H = 300) |
|---|---|---|
| Ordinary first touch | Meter: 1 cold SLOAD (2,100) + 1 SSTORE (2,900). `extsload` slot0 is warm (~0.7k). **≈ 6–7k** | Meter 1 + 1; ring: 2 SLOAD (x_{k−N}, x_{k−H}) + 1 SSTORE (the x_{k−N} slot is reused); `lvrGrowthGlobal` 1 + 1 every block; stub running sums 2 + 2; TickMath for √P at the lagged tick (~1.5k); bitmap check for the lagged tick crossing. **≈ 25–30k** |
| Window close (once per W per pool, when touched) | + Close slot, `lvrGrowthGlobal`, Φ_G, fg0/fg1 snapshots: 5 SLOAD + 5 SSTORE + 2 `extsload` + TickMath ≈ **30k**, + 2.1k per bitmap word walked, + 2 slots (10k) per crossed registered tick. Amortised ≈ 60 gas per block. | none (every block accrues) |
| One pool touched every block for a day | 86,400 × 6.5k + 144 × 30k ≈ **0.57 B gas** | 86,400 × 27k ≈ **2.3 B gas** |
| Untouched blocks | **Exact, O(1).** Price was constant, so `tick × Δt` is exact. A gap spanning many windows causes at most 2 accruals: the first closed window is mixed, the next one is all `tick`, and later ones are Δ = 0. | Exact only with a back-fill of min(gap, N) ring entries. Each skipped block has its own x_{j−N} term and attribution. Gap 20 (5% activity) adds ≈ 10–15k. **Gap ≥ N (10 idle minutes): ≈ 60 SLOAD + 60 SSTORE + 600 terms ≈ 0.4M gas.** With N = 3600 (30bp) ≈ 2M+. Capping the back-fill makes it inexact. |
| Fixed storage per pool | 6 slots | + ring of N int24 (60 slots at N = 600, 360 at 3600; 20k each to initialise) + 2 running-sum slots |

## 2. Net v2 design

**Split (epic #14).** `NetHook` is a public meter only: it keeps per-pool and per-tick state (§2.2 down to `TickOut` and the registration bitmap), the benchmark index Φ_G and the views over them. It keeps no per-LP or per-position account, charges no fee and has no return-delta permission, so it cannot move LP funds. All accounting (§2.4 entry and stub booking, §2.5 per-LP account and exit fee, §2.6) lives in `NetVault`, which reads the hook's views. A direct position can register with the meter but is never charged a fee.

**Contracts (#32).** Three contracts, no proxies:

| Contract | Holds | Code (runtime / initcode) |
|---|---|---|
| `NetHook` | the meter: per-pool and per-tick state, Φ_G, registration; views only for the others | 14,310 / 15,068 B |
| `NetVault` | shares (non-transferable ERC20), the v4 position and unlock callback, the per-share indices (`_sync`), rebalance and its guards (cost cap, window cap, cooldown), the drift guard, `emergencyWithdraw`, the fee split and payout, all events (`Deposited`, `Withdrawn`, `Rebalanced`, `ExitFee`) | 17,418 / 33,814 B |
| `NetAccountant` | per-LP accounts (`Lp`), checkpoint, top-up merge, totals, short-hold rule, exit fee (incl. the emergency worse-of), partial-exit scaling, and the LP views `getLp`, `pendingTotals`, `pendingNet`, `previewExitFee` | 13,460 / 13,960 B |

The vault creates its accountant in its constructor (CREATE from the vault, nonce 1, so the address follows from the vault's), and only the vault can call the accountant's two mutators. `onDeposit(lp, x0, y0, √P̂, shOld) → ℓ_f` runs after the mint, where the vault used to book the account. `onWithdraw(lp, shares, sh, (√P̂, V(P̂), √p_live, V(p_live))) → (fee, excess, H)` runs after the sync and the drift check, before the redemption and the burn. It checkpoints, books the fee, and then scales or closes the account. A live price of 0 means a guarded withdraw. The accountant reads the rest from the vault's getters (`idx`, `liquidity`, ticks, `totalSupply`, `balanceOf`, the range snapshots, `totalValue`) and from the hook. At both call points these getters return what the vault's internal code read before the split. The split was a pure move: the rules, rounding, order and events are unchanged, and a fixed scenario gives the same outcomes to the wei as before (`test/NetAccountant.t.sol`). The split brought NetVault from 24,374 B (202 B under EIP-170) down to 16,263 B. It costs ≈ 0.5–1% gas on deposit and withdraw (one external call and the getter reads), and nothing on rebalance.

### 2.1 Parameters

| Parameter | Value | Source / reason |
|---|---|---|
| `WINDOW` | **600s** if fee ≤ 5bp; **3600s** if fee = 30bp; immutable, set at `afterInitialize` | §1.1 window table. Time-based, so a move to 200ms blocks changes nothing. Attack cost ∝ W. |
| Variance factor | 3/2, folded into `K15_X128` | Var(diff of adjacent window means of a random walk) = 2/3 σ²W |
| `K_X128` | `850620854508044642458543378811` = ⌈ln(1.0001)²/4 · 2^128⌉ | precision-sparse §1 (stub terms) |
| `K15_X128` | `1275931281762066963687815068216` = ⌈1.5 · ln(1.0001)²/4 · 2^128⌉ | window increments; computed at 80 digits with `decimal` |
| Mean precision | Q8 (1/256 tick) | quantisation ≤ 0.004 tick |
| `PERF` | 20% default, curator-set, capped at 30% | |
| `RATE_ALPHA` | 1/144 per window at W = 600 (≈ 1 day); 1/24 at W = 3600 | precision-sparse §4 |
| `MIN_HOLD` | max(3600s, 2·W) | Short holds book the expected LVR (§2.6). |
| `MIN_WIDTH` | 200 ticks (≈ ±1%). Narrower positions are not fee-eligible: perf fee = 0. | attribution-gaming §3c. Noise scales with leverage. |
| `MAX_RANGES_PER_CURATOR` | 4 (8 ticks); bitmap, refcounted | attribution-gaming §3b |
| `MIN_L_REGISTER` | per-pool; liquidity worth ≥ ~1,000× the cost of one tick SSTORE | anti-griefing |
| `H_DUST` | 1e-6 × the account's deposited value | parked positions pay 0 |
| σ gate | Net applies only to pairs with σ ≳ 10%/yr | Tick quantisation (precision-sparse). Window means dither it away when the price crosses ticks, but stable pairs that sit inside one tick for a whole window still under-read. Not simulated. |

### 2.2 State layout

```solidity
struct Meter {                 // slot M: read + written on every first touch (248 bits)
    uint64 lastBlock;          // first-touch guard
    uint32 lastTs;             // timestamp of the last first-touch
    int24  lastTick;           // block-start tick of the last touched block (exit price; never live slot0)
    uint32 windowId;           // lastTs / WINDOW
    int56  cum;                // Σ tick·seconds over [windowId·W, lastTs) at the price in force
    int40  lastMeanQ8;         // last CLOSED window's mean tick, 1/256 tick
}
struct Close {                 // slot C: written once per window
    uint160 lastMeanSqrtPX96;  // sqrtPriceAtTick(floor(lastMeanQ8/256)+1): rounded-up unit-of-account price
    uint96  rateX32;           // EWMA of 1.5·Δmean²/W, ticks² per second, X32 (stub + short-hold rule)
}
uint256 lvrGrowthGlobalX128;   // Σ increments, token1 per unit L, X128; wraps mod 2^256 like feeGrowthGlobal
uint256 phiGX128;              // benchmark index Φ_G (two's-complement, only differences are used)
uint256 fg0LastX128; uint256 fg1LastX128;   // feeGrowthGlobal snapshots for Φ_G

mapping(int16 => uint256) regBitmap;        // TickBitmap of registered ticks (compressed by tickSpacing)
mapping(int24 => uint32)  regRefs;          // refcount, like liquidityGross
struct TickOut { uint256 lvrOutsideX128; uint64 secondsOutside; }   // 2 slots per registered tick

// NetAccountant (for NetVault), not the hook:
struct Account {               // per LP account (vault-level, never per position)
    uint128 lF;                // benchmark full-range liquidity ℓ_f
    uint256 phiSnapX128;
    int256  accruedF;          // benchmark P&L crystallised into the account
    int256  hwmCarry;          // ≥ 0; negative excess carried forward
    uint256 lvrInsideSnapX128; uint64 secondsInsideSnap; uint32 entryTs;
    uint256 x0Dep; uint256 y0Dep;               // deposited tokens, for the HODL cap
}
```

### 2.3 `_touch()`, called first in `beforeSwap` / `beforeAddLiquidity` / `beforeRemoveLiquidity`

```solidity
function _touch(PoolId id) internal {
    Meter memory m = meter[id];                               // 1 cold SLOAD
    if (m.lastBlock == block.number) return;
    (, int24 tick,,) = poolManager.getSlot0(id);              // block-start: no swap yet in this block
    uint32 ts = uint32(block.timestamp);
    uint32 w  = ts / WINDOW;
    // Price in force over [lastTs, ts) is `tick`: nothing traded since the last touched block ended.
    if (w == m.windowId) {
        m.cum += int56(tick) * int56(uint56(ts - m.lastTs));
    } else {
        uint32 end = (m.windowId + 1) * WINDOW;
        int56 cum  = m.cum + int56(tick) * int56(uint56(end - m.lastTs));
        int40 meanQ8 = _floorDiv(cum * 256, int56(uint56(WINDOW)));   // floor, also for negative cum
        _close(id, m.lastMeanQ8, meanQ8);                    // accrue + flip + rate + Φ_G (below)
        if (w > m.windowId + 1) {                            // ≥1 whole window untouched: mean = tick exactly
            _close(id, meanQ8, int40(tick) * 256);           // later skipped windows have Δ = 0: no-op
            meanQ8 = int40(tick) * 256;
        }
        m.lastMeanQ8 = meanQ8;
        m.windowId = w;
        m.cum = int56(tick) * int56(uint56(ts - w * WINDOW));
    }
    m.lastTs = ts; m.lastTick = tick; m.lastBlock = uint64(block.number);
    meter[id] = m;                                            // 1 SSTORE
}

function _close(PoolId id, int40 prevQ8, int40 newQ8) internal {
    Close memory c = close_[id];
    int24 tPrev = int24(_floorDiv(prevQ8, 256)); int24 tNew = int24(_floorDiv(newQ8, 256));
    uint160 sNew = TickMath.getSqrtPriceAtTick(tNew + 1);    // +1: round √P up (LP-favouring)
    uint256 dm = uint256(int256(newQ8 - prevQ8) * int256(newQ8 - prevQ8));      // ≤ 2^59
    uint256 sAvg = (uint256(c.lastMeanSqrtPX96) + sNew + 1) >> 1;               // arithmetic mean, rounded up
    uint256 inc = FullMath.mulDivRoundingUp(dm * K15_X128, sAvg, Q96 << 16);  // 512-bit: product > 2^256
    unchecked { lvrGrowthGlobalX128[id] += inc; }
    // The interval is attributed to the range holding tPrev; outside values flip when the mean crosses
    // a registered tick (walk regBitmap words between tPrev and tNew, as Pool.crossTick does).
    _crossRegistered(id, tPrev, tNew);                       // flips lvrOutside AND secondsOutside
    c.rateX32 = _ewma(c.rateX32, dm * 3 * 2**32 / (2 * WINDOW * 2**16), RATE_ALPHA);
    _accrueBenchmark(id, c.lastMeanSqrtPX96, inc);           // Φ_G, see §2.5
    c.lastMeanSqrtPX96 = sNew;
    close_[id] = c;
}
```

`afterInitialize` sets `windowId = ts/W`, `lastTs = ts`, `lastTick = tick`, `lastMeanQ8 = tick·256`, `cum = 0` and `lastMeanSqrtPX96`. Registration initialises outside values the v4 way: `outside = global` if the tick ≤ the current mean tick, else 0. Both accumulators and seconds follow this rule.

### 2.4 Inside values, entry, exit stub

- **Inside.** `lvrInside(lo, hi) = global − below(lo) − above(hi)`, mod 2^256. The "current tick" is `floor(lastMeanQ8/256)`. `secondsInside` is computed the same way.
- **Entry: no credit.** At deposit, snapshot `lvrInside` (last closed window) and `secondsInside`. The entrant then also pays for ≤ W/2 + τ_e of pre-entry LVR, about one window, or ≈ 0.1% of a week's LVR. This is LP-favouring and cannot be gamed. A partial entry credit would reopen the stopping game (precision-sparse §4).
- **Exit stub.** The stub is per position and is never written to the global accumulator. It covers the unbooked span, from the centre of the last closed window to the exit block (duration W/2 + τ, with τ = ts − windowId·W). It is attributed if `lo ≤ floor(lastMeanQ8/256) < hi`. The full-range benchmark always gets it.

```
partialTicks2 = (lastTick·256 − lastMeanQ8)² · (τ + W/2) / (τ + W/3) / 2^16    // E[(x_t − m)²] = σ²(τ + W/3)
rateTicks2    = rateX32 · (τ + W/2) >> 32
stubPerL      = mulDivRoundingUp(max(partialTicks2, rateTicks2) · K_X128, (lastMeanSqrtPX96 + sqrtAt(lastTick+1) + 1) >> 1, Q96)
```

`lastTick` is the exit block's *block-start* tick, recorded at first touch, never live slot0. A push before exit can only raise both terms.

`reconcile_stub.py` result: 1s, 1,200 positions, overstatement of narrow excess in bps of capital, + = curator overpaid.

| Stub rule | Random exit, mean | Random exit, RMS | Hindsight-best exit in the last hour, mean / p90 / max | 20-minute hold, hindsight, mean / max |
|---|---|---|---|---|
| none | −0.13 | 7.12 | +0.69 / 9.40 / 32.7 | +0.34 / 3.48 |
| rate | −0.53 | 7.16 | +0.17 / 8.67 / 31.1 | −0.17 / 3.15 |
| partial | −0.48 | 7.10 | +0.38 / 8.78 / 32.1 | +0.07 / 3.34 |
| **max(partial, rate)** | −0.69 | 7.14 | **+0.09** / 8.50 / 31.1 | **−0.27** / 2.99 |

`max` removes the exit-timing bias. The remaining hindsight spread (p90 ≈ 8.5 bps) is the estimator's own noise over the hold, not a stub leak.

### 2.5 Benchmark index Φ_G, hurdle, HODL cap, exit fee

**Unit of account.** P̂ = `lastMeanSqrtPX96² / 2^192`, the last closed window mean rounded up. It is used for token0 valuation, ℓ_f sizing and H. Live `slot0` is never used.

**Benchmark index.** Accrued by the hook in `_close`. Readers add the part not yet accrued with `phiGNow` (the same increment, at the current P̂):

```
Φ_G += mulDiv(mulDiv(ΔFG0, s, Q96), s, Q96) [rounded UP] + ΔFG1 − ΔΛ_G      // per unit full-range L, X128
```
Here ΔFG is the change in `feeGrowthGlobal0/1X128` since `fg*LastX128`, and ΔΛ_G is the change in `lvrGrowthGlobalX128`.

**Per LP account** (attribution-gaming §4), kept by `NetAccountant` for `NetVault`:
- **Deposit.** `accruedF += ℓ_f·(Φ_G − Φ_snap)`, then `Φ_snap = Φ_G`, then `ℓ_f += V/(2·√P̂)`, where V is the deposit value at P̂. Also add to `x0Dep`/`y0Dep`.
- **Top-up (weighted-average merge, #22).** An existing LP deposits again. No fee is charged at deposit. Accrue the account at its old shares, which moves every entry snapshot to the current index. That is the share-weighted mean `snap = Σ sᵢ·snapᵢ / Σ sᵢ`, with no rounding from the blend. The curator side (fees, LVR, L·s, cost) is linear in shares and stays cumulative. The benchmark enters E' only through the nonlinear hurdle `max(net_f, 0)`, so it is crystallised: `hwmCarry += max(accruedF, 0)`, then `accruedF = 0`. This step is skipped while `ts − entryTs < MIN_HOLD`, because the short-hold rule books the benchmark over the whole hold. The rule makes E' additive across the merge: `E'(exit) = E'(merge) + excess of the merged account since the merge`. A top-up therefore neither forgives nor deepens an existing deficit, and a loss has to be earned back before any fee. The carry is absolute: the new lot brings none, and the new shares do not dilute the old carry. `entryTs` stays at the first deposit. Principal and `ℓ_f` add up.
- **Withdraw fraction φ (HWM carry across partial withdrawals).** Accrue as above. Crystallise φ of everything, then scale `ℓ_f`, `accruedF`, `x0Dep`, `y0Dep` and `hwmCarry` by (1 − φ), with `hwmCarry' = ⌈hwmCarry·(1 − φ)⌉`. The account is never reset, so the remaining shares keep their part of the deficit (negative E') in the scaled accruals and carry. A later exit of the rest pays (1 − φ) of what one exit of the whole account would, within rounding. Resetting at a partial exit would make the fee depend on the path through the hurdle and the HODL cap.
- **Rounding of the carry.** The merge adds no rounding of its own: `accruedF` is already rounded up on both its fee and LVR parts. Scaling rounds the carry up, in the LP's favour, like LVR, cost, benchmark and principal. Curator fees round down.
- **Rebalances.** Curator rebalances do not resize ℓ_f. Their swap costs at P̂ are charged to net_c. The cost of one rebalance is capped (#23): `cost = value_P̂(paid) − value_P̂(received)` if positive, and the rebalance reverts if `cost·10⁴ > V·MAX_REBAL_COST_BPS`, where V is the vault's value at P̂ before the swap (position + idle, after the sync collects fees). `MAX_REBAL_COST_BPS` is an immutable set at deployment (default 50, at most 1,000). The check rounds against the curator: the paid side is valued rounded up, the received side and V rounded down. Without the cap a curator could drain LP principal through bad swaps: the cost lowers the curator's fee, but only down to zero, and the rest is an LP loss.
- **Rebalance guards.** The per-call cap alone does not bound the total: N rebalances at just under the cap each cost N times as much, and once the curator fee is at zero the rest is LP principal. Three more checks, all immutables set at deployment (vaults such as Charm's Alpha Vault, Gamma and Arrakis gate rebalances the same way, with a TWAP deviation check, a cooldown and oracle slippage):
  - *Drift gate.* `rebalance` runs the drift check of deposit and withdraw (`Drift()` if `|p/P̂ − 1| > MAX_DRIFT_BPS`, same formula and rounding, below) after the sync and before the remove and the swap, so a range is never placed, nor a swap valued, at a P̂ the live price has left.
  - *Window cap.* Each rebalance adds `b = ⌈cost·10⁴ / V⌉` to `windowCostBps`, with V that rebalance's own pre-swap value at P̂ (rounded up, against the curator; ⌈cost·10⁴/V⌉ ≤ cap exactly when cost·10⁴ ≤ V·cap, so the per-call check and the term agree). The window is fixed: it opens at the first rebalance with `block.timestamp ≥ windowStart + REBAL_WINDOW`, which sets `windowStart` to now and the sum to 0. The rebalance reverts with `RebalWindowCapHit(used, cap)` if the sum would pass `MAX_REBAL_WINDOW_BPS`. Bounds: `MAX_REBAL_COST_BPS ≤ MAX_REBAL_WINDOW_BPS ≤ 1,000` (one legal rebalance always fits) and `REBAL_WINDOW > 0` (`RebalWindowBad()`). Defaults 1 day and 200 bp. The terms are in bps of different V's, so the sum bounds the compounded loss (Π(1 − bᵢ) ≥ 1 − Σbᵢ), not a token amount. A fixed window lets up to two caps land around one boundary.
  - *Cooldown.* A rebalance reverts with `RebalTooSoon(nextTs)` before `lastRebalTs + MIN_REBAL_INTERVAL` (checked before the unlock). The first rebalance is always allowed. Default 1 hour.
  - The three timestamps and the sum share one slot with `secondsInsideSnap`, which `_sync` has already warmed: ≈ +3.8k gas per rebalance. There is no emergency rebalance: a stale P̂ (no touch closing a window) blocks `rebalance` until the meter catches up, as it does `deposit` and `withdraw`.
- **Drift guard (#24).** Shares are priced at P̂ while liquidity enters and leaves at the live price, so a gap between the two moves value between the depositor (or withdrawer) and the other LPs. `deposit`, `withdraw` and `rebalance` revert with `Drift()` if `|p/P̂ − 1| > MAX_DRIFT_BPS`, where p is the live pool price, read after the vault's own poke (which may close a window and move P̂). `MAX_DRIFT_BPS` is an immutable set at deployment (default 50, at most 1,000). The check is on price, computed from the sqrt prices s = √p and ŝ = √P̂: `|p/P̂ − 1| = |s − ŝ|·(s + ŝ)/ŝ²`, and the vault reverts unless `⌈|s − ŝ|·(s + ŝ)/ŝ⌉·10⁴ ≤ MAX_DRIFT_BPS·ŝ`. The division rounds up, so the check rounds toward reverting. `|s − ŝ| > ŝ` (p/P̂ > 4) reverts early, which also bounds the `mulDiv`.
- **Emergency exit (#24).** `emergencyWithdraw` is `withdraw` without the drift check, so a stale P̂ or a stuck or manipulated pool cannot lock LPs in. The tokens out are the same pro-rata share of the position and idle balances; an in-kind redemption does not move value between LPs at any price. Only the exit fee depends on the price, and it is charged at the worse of the two prices for the LP: `fee = max(fee(P̂), fee(live))`, each computed with H (and the HODL basis) at that price, and split over the tokens at P̂. The emitted `ExitFee` carries the excess and H that were charged. The path is never cheaper than the guarded exit, and at p = P̂ it is the same.

**Exit fee** (`NetAccountant`, booked when `NetVault` redeems; the vault splits and pays it). Every product goes through `mulDiv`. Rounding: curator fees round down, benchmark fees round up, LVR and stubs round up.

```
net_c   = L_c·[ΔfeeInside1X128 + ΔfeeInside0X128·P̂  −  ΔlvrInside_c − stubPerL·in_c ] >> 128       // int256
net_f   = accruedF + ℓ_f·[(Φ_G − Φ_snap) − stubPerL_full] >> 128
excess  = net_c − max(net_f, 0)                                   // hurdle: doing nothing never beats it
H       = value(L_c, lo, hi, P̂) + fees_c(P̂) − (x0Dep·P̂ + y0Dep)  // P&L vs HODL, per ACCOUNT
E'      = excess − hwmCarry
fee     = (H > H_DUST && E' > 0) ? PERF · min(E', H) : 0
hwmCarry = E' < 0 ? −E' : 0                                       // a resetting design; NetVault never resets, see below
```

NetVault never resets an account, so it never sets `hwmCarry = −E'` at an exit. The deficit stays in the cumulative accruals. `hwmCarry` holds only the benchmark hurdle crystallised at top-ups, and it is scaled at partial exits (see Top-up and Withdraw above).

The vault takes the fee in tokens from the withdrawn amounts, and caps it at those amounts. The hook never takes a fee (no return delta); direct positions pay none. In a pooled vault, H and the HWM are tracked **per LP account**, never per position. Per-position ⁺ gives the curator an option worth 1.1× at 50-block rolls (`gaming_crystallise.py`).

### 2.6 Short-hold rule

If `ts − entryTs < MIN_HOLD`, book the **expected** LVR instead of realised + stub:

`booked_c = L_c · mulDivUp(rateX32 · ΔsecondsInside_c >> 32 · K_X128, lastMeanSqrtPX96, Q96)`

The benchmark books the same with the full hold seconds. This blocks JIT entries placed just after a window close. Do **not** use max(realised, rate): it over-books honest short holds 1.4–2.6× (attribution-gaming §3a).

### 2.7 Registration

- `register(lo, hi)` runs only from `afterAddLiquidity`, for positions with liquidity ≥ `MIN_L_REGISTER`, width ≥ `MIN_WIDTH` and at most `MAX_RANGES_PER_CURATOR`.
- It is refcounted in `regRefs` and sets a bit in `regBitmap`. The last removal deregisters.
- `_crossRegistered` walks only the bitmap words between `tPrev` and `tNew`, once per window. A griefer who registers every spacing in ±5% costs ≈ 160–185k gas at one window close, about 300 gas per block amortised at 1s. That is the same attack surface v4 already has with dust liquidity.

## 3. Demo metric on 1s blocks (A, W = 600s, narrow ±5%, 48 paths × 7 d)

Columns:
- **Fair fee** = the curator truly beat full range **and** H > 0, i.e. min(true excess, H) > 0.
- **Gross-fee benchmark** = Edge-style rule, charges whenever fees_c > fees_full.
- **Net v2** = the §2.5 rule with A.

| Flow calibration | Full-range fees / LVR (pooled) | Truly beat full range | Fair fee | Gross-fee benchmark charges (of which no true win) | **Net v2 charges** | Net v2 agrees with fair decision | Net v2 charges without a true win |
|---|---|---|---|---|---|---|---|
| Sampling-engine default (noise p = 0.4 per 12s) | 1.36 | 100% | 73% | 100% (0%) | 69% | 96% | 0% |
| **Calibrated, noise p = 0.12 per 12s** | **0.97** | **52%** | **33%** | **100% (48%)** | **33%** | **100%** | **0%** |
| Calibrated, noise p = 0.02 per 12s (arXiv 2404.05803: fees ≈ 0.8× arb losses) | 0.86 | 15% | 8% | 100% (85%) | 12% | 96% | 4% |
| 12s reference (Stage 7.2 model) | 1.00 | 58% | 35% | 100% (42%) | 35% | 100% | 0% |

Wide ±20% in the calibrated 0.97 run: 52% / 38% / 100% / Net 38% / agreement 100%.

At the default flow on 1s blocks, every curator beats full range, so "gross charges 100%" is not a contrast. That is a calibration artefact: fees ≫ LVR at low σ. The reasons:
- On 5bp/1s blocks, arb fees alone pay ≈ 0.83× LVR, so fees ≈ 0.8× LVR is about the floor.
- Thinning noise flow to p = 0.02 gives 0.86.
- p = 0.12 gives ≈ 1.0.

**Demo line (calibrated, fees ≈ LVR):** "A gross-fee performance fee charges the curator in 100% of runs. The curator truly beat a full-range position in 52%, and a fair fee (a true win and a gain vs HODL) was owed in 33%. Net v2 charged in 33%, matching the fair decision in 100% of runs." In the 0.86 calibration the gap widens (100% vs 8%). Net charges 12%, with 4% charged without a true win.

## 4. What must be fuzzed in Foundry (Python scripts above as the oracle, via `ffi`)

1. **Increment arithmetic.** Check `mulDivRoundingUp(dm·K15_X128, sAvg, Q96<<16)` against an 80-digit `decimal` reference across the full tick range and Δmean range (including ±2·887272·256). It must be ≥ exact. Overflow: dm·K15 < 2^160, and the product with sAvg needs 512-bit.
2. **Window accumulator.** Check `cum` (int56) bounds at W = 3600 and `_floorDiv` for negative `cum` and Q8 values. Window-crossing cases: gap inside a window, gap exactly to the boundary, gap of 1 window, gap of k ≫ 1 windows, two touches in one second, and repeated timestamps (sub-second blocks). Differential: the on-chain `lvrGrowthGlobal` sequence must equal `est_A` on the reconstructed per-second series for random touch patterns.
3. **Bitmap and outside values.** Register/deregister refcounts. Outside initialisation at registration. Flips when the mean lands exactly on a registered tick. `lvrInside`/`secondsInside` for lo/hi below, inside and above the mean, mod 2^256 wrap. Bitmap walk across word boundaries and the max tick span.
4. **Exit stub.** `max(partial, rate)` at τ = 0 and τ = W−1; the (τ + W/3) division; rate EWMA update bounds; the in-range test uses the mean tick, not `lastTick`.
5. **Exit fee.** Signed int256 composition. Rounding directions per term. `excess = net_c − max(net_f,0)`. `min` with H. H ≤ dust ⇒ fee 0. HWM carry across partial withdrawals. fee ≤ PERF·H. fee ≤ withdrawn amounts. A remove never returns a hook delta. A never-in-range position pays 0.
6. **Benchmark index.** Φ_G accrual with ΔFG0·P̂ rounding up; signed wrap; ℓ_f resizing on multiple deposits and fractional withdrawals. Equivalence with a real full-range position under the same flows (`attribution_benchmark.py`).
7. **Short-hold switch.** Correct at the `MIN_HOLD` boundary. Same-block add + remove does not revert and pays 0.
8. **First-touch guard.** Exactly one `_touch` per block across swap, add and remove. No reentrancy via hook-originated calls.
9. **Gas bounds.** Ordinary first touch ≤ ~7k. Window close with `MAX_RANGES_PER_CURATOR` × curators registered, and with a griefed bitmap.
10. **Invariant run.** Random swaps, adds, removes and time jumps. Σ fees taken ≤ PERF × Σ max(0, H). The meter never reverts a swap. The hook never takes tokens.

## 5. Remaining risks

1. **Sequencer censorship** (§1.2) is a trust assumption, not a mitigated risk.
2. **12-second chains.** W = 600s is only 50 blocks there. The 20% held-push break-even is 9% (self-revert) / 926% (arbs revert), so use W ≥ 3600s off Unichain.
3. **Fee-tier calibration.** At 30bp, W = 3600s leaves −14 / +6 bps narrow bias across the noise regimes tested. W should be validated per pair before enabling Net on a new tier.
4. **Sparse pools on 12s** under-read at 0.92× (stale pool price; it favours the curator). On 1s at 5% activity the ratio is 1.00.
5. **Model limits.** Single pair; i.i.d. noise; arbs every touched block; infinitesimal LPs; no gas in P&L; 7-day horizon. The pooled-vault accounting (per-account H, HWM, rebalance-cost booking) is specified, but has not been simulated end to end.
