# Flight controller refactor baseline

Revision `15d42b2`, measured on Python 3.14.7. CI validates Python 3.12.

| Measurement | Baseline |
|---|---:|
| Flight controller bytes | 380,234 |
| Physical lines | 6,408 |
| Lines containing non-comment Lua tokens | 5,630 |
| Core bundle bytes | 1,696,328 |
| Core payload bytes | 1,726,917 |
| State bundle bytes | 544,612 |
| Editor fields / registry entries | 129 / 93 |
| Vessel / UI / installer / build tests | 250 / 95 / 130 / 100 |

Source checks and all 575 combined tests passed on the base revision. The original Cobalt runner referenced a removed display test class. Its information scenarios also initialized an unused navigation renderer and lacked a logging function in the standalone Lua environment.
