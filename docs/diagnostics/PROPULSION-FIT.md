# Main propulsion chain: fit and braking evidence

Date: 28 November 2026. Reproduce with:

```
python tools/propulsion_fit.py --brake diagnostics/2026-11-28/propulsion-fit/0-1795709962162.csv \
    diagnostics/2026-11-28/propulsion-fit/0-1795874433509.csv \
    diagnostics/2026-11-28/propulsion-fit/0-1795875910958.csv
```

The constants in `source/core/avionics/propulsion_model.lua` (and the planar test
plant in `tools/flight_model.py`) describe:

```
applied output u -> bearing thrust T: first-order lag toward C*u, RISE s while |T| grows, DECAY s while it falls
                 -> hull acceleration a = K*T - v/DRAG
endpoints release forward output at RUNDOWN per second
```

## Recordings

All three are core debug-recorder runs (0.5 s samples). The `diagnostics/` copies
are byte-identical to the save originals (local only; the folder is gitignored).

| Run ID | Build | Original location (save / disk) | Content | Bearing thrust |
| --- | --- | --- | --- | --- |
| `0-1795709962162` | v145-lift-ack-priority | `New World (5)`, disk 2 | selected-zero stop from 29.0 b/s | no |
| `0-1795874433509` | v152-qualified-recapture | `Amaryllis Tuning World 1`, disk 1 | stops from 4.9, 9.5 and 20.4 b/s | no |
| `0-1795875910958` | v158-prop-readings | `Amaryllis Tuning World 1`, disk 3 | ramp and stops from 9.9 and 20.4 b/s | yes (450 samples) |

Only the v158 run carries main-bearing thrust (`prop_left_thrust_raw`,
`prop_right_thrust_raw`), so the thrust gain and lags rest on that one run. All
three contribute speed, output and release-rate data.

## What each constant rests on (tool output)

| Constant | Shipped | Fit from the recordings | Data |
| --- | ---: | ---: | --- |
| C, thrust per unit output | 1.22e6 | 1.247e6 | 41 settled v158 samples (output steady over 4 samples, thrust within 5%) |
| RISE / DECAY lag | 1.5 s / 2.5 s | 2.1 s / 2.3 s | grid search on all 450 v158 thrust samples (thrust RMS 17,839) |
| K, acceleration per thrust | 5.04e-6 | 4.46e-6 | least squares on a = K*T - v/DRAG, 1,103 samples from all three runs (measured thrust where present, simulated otherwise) |
| DRAG | 4.8 s | 5.37 s | same regression |
| RUNDOWN | 0.08 /s | 0.078 /s | median of 47 release samples |
| Steady speed at 0.32 output (K*C*DRAG*0.32) | 9.44 b/s | 9.55 b/s | v158 cruise holds 9.9 b/s at 0.32 |

The steady gain (K*C*DRAG) and release rate agree closely. The lags are the least
certain part: a whole-run grid search gives 2.1 / 2.3 s, while the shipped
1.5 / 2.5 s came from an earlier fit on the same v158 run whose script was not
kept. Replaying all six stops, the two sets are equivalent (mean
speed RMS 0.84 b/s shipped, 0.83 b/s fitted), so the shipped constants stand.

## Replay of the recorded stops (shipped constants)

Recorded applied output drives the chain open loop for 30 s from each
selected-zero stop.

| Run | From | Speed RMS | Lowest speed: model / recorded | Thrust RMS |
| --- | ---: | ---: | --- | ---: |
| 0-1795709962162 | 29.0 b/s | 2.17 b/s | -1.96 / -1.37 | n/a |
| 0-1795874433509 | 9.5 b/s | 0.54 b/s | -0.82 / -0.28 | n/a |
| 0-1795874433509 | 4.9 b/s | 0.11 b/s | 0.00 / 0.00 | n/a |
| 0-1795874433509 | 20.4 b/s | 1.02 b/s | -0.72 / -1.66 | n/a |
| 0-1795875910958 | 9.9 b/s | 0.68 b/s | -0.37 / -0.93 | 24,222 |
| 0-1795875910958 | 20.4 b/s | 0.52 b/s | -1.82 / -1.37 | 40,522 |

Thrust RMS is 6-10% of the roughly 400,000 thrust units at 10 b/s cruise. Every
recorded stop backs up after the brake releases (lowest speeds above).

## Braking emulation

`--brake` emulates closed-loop selected-zero stops on the shipped constants:
forward output winds down at RUNDOWN, a 1 s gearshift dwell, then reverse output
toward -0.06 x (v - 0.3) at 0.25/s, decided every 0.25 s. The output forecast is
`Thrust.primaryBrakeReleaseLoss` (8 x (l^2 + r^2) / (4 x 0.08) + 2.5); the measured
thrust forecast releases once releasing after the next increment ends at or
below 0.3 b/s.

| From | Output forecast: distance, backup | Measured thrust: distance, backup |
| ---: | --- | --- |
| 10 b/s | 65 blocks, 0.55 b/s | 75 blocks, 0.00 b/s |
| 15 b/s | 115 blocks, 1.26 b/s | 138 blocks, 0.00 b/s |
| 20 b/s | 189 blocks, 0.93 b/s | 201 blocks, 0.11 b/s |
| 29 b/s | 333 blocks, 2.03 b/s | 359 blocks, 0.05 b/s |

These are emulated on a fitted model. A recorded v159 stop confirms or corrects
them: `brake_model` reads THRUST once the thrust sign is verified at cruise.
