# MT5 HFT Grid Stop EA

The EA places a stop-order ladder on a fixed grid and uses a tight trailing stop with sync-reverse orders. It runs on XAUUSD and US30 in MetaTrader 5.

| Path | What |
|---|---|
| `HFT_GridStop_EA3333333.mq5` | EA source (v3.31). Installed in MT5 as `HFT_GridStop_EA_v331` |
| `sets/live_2026-12-03.set` | Settings that produced the demo report below (v3.2) |
| `sets/nov25_reconstructed.set` | Settings from the profitable Nov 25–26 runs, rebuilt from the MT5 journal (each line marked log / inferred / unknown) |
| `sets/v33_live_optimized.set` | Recommended live settings for v3.3 |
| `sets/v33_tester_optimization.set` | Strategy Tester optimisation ranges |
| `reports/` | Zipped MT5 trade history report and the balance curve |

## Demo run, 2026-12-03 05:20 to 2026-12-04 05:15 (XAUUSD, 1 lot, MetaQuotes-Demo)

The run made 9,432 trades for a net profit of +$65,690. Profit factor was 1.33, the win rate 40.7%, and the maximum balance drawdown 4.07%.
Almost all of the profit came on day 1. Day 2 was flat, with 1,713 trades netting +$18.

| Finding | Evidence | Change |
|---|---|---|
| Late and overnight hours lose | Server hours 19, 20 and 22 lost −$5,130 and hour 01 lost −$2,990, all with PF 0.6–0.8. Hours 12–18 made +$61,800 at PF 1.5–2.0. | Session changed to `02:00`–`19:00` |
| Market-order "virtual reverse" entries lose | `_vrev` made 2,208 trades for −$6,013 (PF 0.89). The `_rev` stop entries made +$40,260 (PF 1.42) and the plain grid entries made +$31,443 (PF 1.69). | `InpReverseOnVirtual=false` |
| Quiet markets lose | Entries with 0–2 other entries in the prior 60 s lost on average, and expectancy rose with activity. | New optional filter `InpMinActivityRange` / `InpActivitySecs` (off by default; tune it in the tester) |
| Whipsaw is the main cost | Trades lasting under 3 s lost −$76,300 in total. Trades lasting 5–60 s made +$145,000. | The trail is too tight for gold noise: optimise `InpStopBuffer` and `InpTrailDistance` |
| Spread cap was loose | Normal spread is about 15–20 points, so `InpMaxSpread=150` let entries through during spread spikes. | `InpMaxSpread=50` |
| No daily stop | All equity guards were 0. | `InpDailyLossPct=3.0` |

**Caveat:** this is about 24 hours of data from a single trend day. Treat these changes as hypotheses and confirm them in the Strategy Tester ("Every tick based on real ticks") over at least 1–3 months before using them live.

## How to optimise

1. Copy `HFT_GridStop_EA3333333.mq5` to `MQL5/Experts/` and compile it. A compiled copy named `HFT_GridStop_EA_v33` is already installed.
2. In the Strategy Tester, choose XAUUSD, M1, "Every tick based on real ticks" and the last 1–3 months. Set the deposit to match your account.
3. Open the Inputs tab, then Load and choose `v33_tester_optimization.set`. Optimisation: "Fast genetic based algorithm". Criterion: "Balance + max Profit Factor" or "Complex Criterion max".
4. Set a forward period of 1/3 to check that the best settings hold up on unseen data. Prefer stable parameter regions over the single best pass.

## Settings record (v3.31)

Each time the EA starts, it prints every input to the Experts log as `SETTINGS ...` lines. On a live chart it also saves them to `MQL5\Files\HFT_settings\<symbol>_<magic>_<date_time>.set`. To get back the settings from any past date, load the file from that date in the Inputs tab.
