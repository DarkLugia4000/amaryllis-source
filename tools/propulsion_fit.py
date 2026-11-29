"""Fit and check Amaryllis's main propulsion chain from debug recordings.

The chain in source/core/avionics/propulsion_model.lua is
    applied output u -> bearing thrust T (first-order lag toward C*u,
                        RISE s while |T| grows, DECAY s while it falls)
                     -> hull acceleration a = K*T - v/DRAG
and the endpoints release forward output at RUNDOWN per second.

Usage:
    python tools/propulsion_fit.py RECORDING.csv [RECORDING.csv ...]
    python tools/propulsion_fit.py --brake

--brake emulates selected-zero stops on the model constants (no recordings
needed) and compares thrust.lua's two release rules: the output forecast
(Thrust.primaryBrakeReleaseLoss) and the measured-thrust forecast.

Each argument is a debug-recorder run (<core>-<epochMs>.csv; the .json beside it
supplies the build). Thrust gain and lags need recorder build v158 or later,
which records main-bearing thrust (prop_left_thrust_raw / prop_right_thrust_raw);
earlier runs contribute speed, output and release-rate data only. The report
prints each fitted value, how many samples it rests on, and a replay of every
selected-zero stop through the model's constants, so the numbers in
propulsion_model.lua can be checked against the recordings.
"""
import argparse
import csv
import json
import math
import os
import statistics
import sys

# The constants propulsion_model.lua ships, replayed for comparison with the fit.
MODEL = dict(C=1.22e6, RISE=1.5, DECAY=2.5, K=5.04e-6, DRAG=4.8, RUNDOWN=.08)


def number(text):
    try:
        value = float(text)
    except (TypeError, ValueError):
        return None
    return value if math.isfinite(value) else None


def load(path):
    """Rows as dicts of time t (s), speed v, mean applied output u, summed thrust T (or None)."""
    with open(path, newline='') as handle:
        rows = list(csv.DictReader(handle))
    meta = os.path.splitext(path)[0] + '.json'
    build = None
    if os.path.isfile(meta):
        with open(meta) as handle:
            build = json.load(handle).get('build')
    out = []
    for row in rows:
        t, v = number(row.get('epoch_ms')), number(row.get('forward_speed'))
        left, right = number(row.get('applied_left')), number(row.get('applied_right'))
        if t is None or v is None or left is None or right is None:
            continue
        tl, tr = number(row.get('prop_left_thrust_raw')), number(row.get('prop_right_thrust_raw'))
        out.append(dict(t=t / 1000, v=v, u=(left + right) / 2, T=tl + tr if tl is not None and tr is not None else None,
                        selected=number(row.get('selected_speed'))))
    return os.path.basename(path)[:-4], build, out


def thrust_track(samples, C, rise, decay, h=.05):
    """Simulated thrust at each sample time from the applied output, starting at the first reading."""
    T = samples[0]['T'] if samples[0]['T'] is not None else C * samples[0]['u']
    track = [T]
    for a, b in zip(samples, samples[1:]):
        dt = b['t'] - a['t']
        if dt <= 0 or dt > 3:
            T = b['T'] if b['T'] is not None else C * b['u']
        else:
            n = max(1, int(dt / h))
            for _ in range(n):
                goal = C * a['u']
                tau = decay if abs(goal) < abs(T) or goal * T < 0 else rise
                T = goal + (T - goal) * math.exp(-(dt / n) / tau)
        track.append(T)
    return track


def fit_gain(runs):
    """C from settled samples: output unchanged over the last 3 samples and thrust within 5% of its mean."""
    num = den = 0.0
    count = 0
    for _, _, samples in runs:
        for i in range(3, len(samples)):
            window = samples[i - 3:i + 1]
            if any(s['T'] is None for s in window) or abs(window[-1]['u']) < .1:
                continue
            if max(s['u'] for s in window) - min(s['u'] for s in window) > .01:
                continue
            mean = statistics.fmean(s['T'] for s in window)
            if mean == 0 or max(abs(s['T'] - mean) for s in window) > .05 * abs(mean):
                continue
            num += window[-1]['u'] * window[-1]['T']
            den += window[-1]['u'] ** 2
            count += 1
    return (num / den if den else None), count


def fit_lags(runs, C):
    """RISE and DECAY by grid search, minimizing simulated-minus-measured thrust over thrust-bearing samples."""
    best = None
    grid = [x / 10 for x in range(3, 61)]
    tracked = [(samples, [s['T'] for s in samples]) for _, _, samples in runs if any(s['T'] is not None for s in samples)]
    for rise in grid:
        for decay in grid:
            err = n = 0
            for samples, measured in tracked:
                for sim, real in zip(thrust_track(samples, C, rise, decay), measured):
                    if real is not None:
                        err += (sim - real) ** 2
                        n += 1
            rms = math.sqrt(err / n) if n else None
            if rms is not None and (best is None or rms < best[2]):
                best = (rise, decay, rms, n)
    return best


def fit_hull(runs, C, rise, decay):
    """K and DRAG by least squares on a = K*T - v/DRAG (central-difference acceleration).

    Uses measured thrust where the run has it, otherwise thrust simulated from output."""
    sxx = sxy = syy = sxa = sya = 0.0
    n = 0
    for _, _, samples in runs:
        sim = thrust_track(samples, C, rise, decay)
        for i in range(1, len(samples) - 1):
            a, b = samples[i - 1], samples[i + 1]
            dt = b['t'] - a['t']
            if not .5 <= dt <= 2.5:
                continue
            T = samples[i]['T'] if samples[i]['T'] is not None else sim[i]
            x, y, acc = T, -samples[i]['v'], (b['v'] - a['v']) / dt
            sxx += x * x; sxy += x * y; syy += y * y; sxa += x * acc; sya += y * acc
            n += 1
    det = sxx * syy - sxy * sxy
    if n < 10 or det == 0:
        return None
    K = (sxa * syy - sya * sxy) / det
    inv_drag = (sya * sxx - sxa * sxy) / det
    return K, (1 / inv_drag if inv_drag > 0 else None), n


def fit_rundown(runs):
    """Median rate at which positive output falls while the selected speed is below the current speed."""
    rates = []
    for _, _, samples in runs:
        for a, b in zip(samples, samples[1:]):
            dt = b['t'] - a['t']
            if not .2 <= dt <= 1.5 or a['u'] <= .02 or b['u'] >= a['u'] or b['u'] <= 0:
                continue
            if a['selected'] is None or a['selected'] > a['v'] - .5:
                continue
            rate = (a['u'] - b['u']) / dt
            if 0 < rate < .5:
                rates.append(rate)
    return (statistics.median(rates) if rates else None), len(rates)


def stops(samples):
    """Selected-zero stops from above 4.5 b/s, each followed for 30 s."""
    out = []
    for i in range(1, len(samples)):
        a, b = samples[i - 1], samples[i]
        if a['selected'] and a['selected'] > .5 and b['selected'] is not None and b['selected'] <= .01 and b['v'] > 4.5:
            start = max(0, i - 2)
            seg = [s for s in samples[start:] if s['t'] - b['t'] <= 30]
            out.append(seg)
    return out


def replay(seg, p):
    """Open-loop replay of one stop: recorded output through the chain, compared with recorded speed."""
    T = seg[0]['T'] if seg[0]['T'] is not None else p['C'] * seg[0]['u']
    v = seg[0]['v']
    err, terr, vmin, rmin = [], [], 0.0, 0.0
    for a, b in zip(seg, seg[1:]):
        dt = b['t'] - a['t']
        n = max(1, int(dt / .05))
        for _ in range(n):
            goal = p['C'] * a['u']
            tau = p['DECAY'] if abs(goal) < abs(T) or goal * T < 0 else p['RISE']
            T = goal + (T - goal) * math.exp(-(dt / n) / tau)
            v += (p['K'] * T - v / p['DRAG']) * (dt / n)
        err.append(v - b['v'])
        vmin, rmin = min(vmin, v), min(rmin, b['v'])
        if b['T'] is not None:
            terr.append(T - b['T'])
    rms = math.sqrt(sum(e * e for e in err) / len(err))
    trms = math.sqrt(sum(e * e for e in terr) / len(terr)) if terr else None
    return seg[0]['v'], rms, vmin, rmin, trms


def end_speed(v, u, T, p=MODEL, h=.1):
    """Speed after releasing now: output winds to zero at RUNDOWN, thrust lags, drag acts."""
    t = 0.0
    while t < 30:
        u = min(0.0, u + p['RUNDOWN'] * h) if u < 0 else max(0.0, u - p['RUNDOWN'] * h)
        goal = p['C'] * u
        tau = p['DECAY'] if abs(goal) < abs(T) or goal * T < 0 else p['RISE']
        T = goal + (T - goal) * math.exp(-h / tau)
        v += (p['K'] * T - v / p['DRAG']) * h
        t += h
        if u == 0 and abs(T) < 2e4:
            break
    return v


def emulate_stop(v0, rule, p=MODEL, gain=.06, band=.3, tick=.25, slew=.25, h=.05):
    """Closed-loop selected-zero stop from v0 cruise on the model chain.

    Core's loop as emulated: forward output winds down at RUNDOWN, a 1 s gearshift
    dwell, then reverse output toward -gain*(v-band) at `slew` per second, decided
    every `tick` seconds. 'output' releases when speed falls to thrust.lua's output
    forecast, PRIMARY_RESPONSE acceleration 8 * (l^2+r^2) / (4 * 0.08) + 2.5 with
    l = r = reverse output. 'thrust' releases once releasing after the next
    increment ends at or below `band` (end_speed). Returns distance, lowest speed."""
    u = v0 / (p['K'] * p['C'] * p['DRAG'])
    T = p['C'] * u
    v, phase, dwell, t, next_tick, distance, lowest, coast, target = v0, 'wind', 0.0, 0.0, 0.0, 0.0, 0.0, False, 0.0
    while t < 60:
        if t >= next_tick:
            next_tick += tick
            if phase == 'reverse' and not coast:
                goal = -min(1.0, gain * max(0.0, v - band))
                if rule == 'output':
                    rev = max(0.0, -u)
                    loss = 0.0 if rev == 0 else 8 * (2 * rev * rev) / (4 * .08) + 2.5
                    coast = v <= max(band, loss)
                else:
                    coast = end_speed(v, max(goal, u - slew * tick), T, p) <= band
                if not coast:
                    target = goal
        if phase == 'wind':
            u = max(0.0, u - p['RUNDOWN'] * h)
            if u == 0:
                phase = 'dwell'
        elif phase == 'dwell':
            dwell += h
            if dwell >= 1:
                phase = 'reverse'
        elif coast:
            u = min(0.0, u + p['RUNDOWN'] * h)
        else:
            u = max(target, u - slew * h) if target < u else min(target, u + p['RUNDOWN'] * h)
        goal = p['C'] * u
        tau = p['DECAY'] if abs(goal) < abs(T) or goal * T < 0 else p['RISE']
        T = goal + (T - goal) * math.exp(-h / tau)
        before = v
        v += (p['K'] * T - v / p['DRAG']) * h
        t += h
        distance += (before + v) / 2 * h
        lowest = min(lowest, v)
    return distance, lowest


def brake_table():
    print('Selected-zero stops emulated on the model constants:')
    print('  from     | output forecast: distance, backup | measured thrust: distance, backup')
    for v0 in (10, 15, 20, 29):
        a, b = emulate_stop(v0, 'output'), emulate_stop(v0, 'thrust')
        print(f'  {v0:3d} b/s  |   {a[0]:4.0f} blocks, {max(0.0, -a[1]):4.2f} b/s       |   {b[0]:4.0f} blocks, {max(0.0, -b[1]):4.2f} b/s')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('recordings', nargs='*', help='debug-recorder .csv runs (the .json beside each gives its build)')
    parser.add_argument('--brake', action='store_true', help='emulate selected-zero stops with both release rules')
    args = parser.parse_args(argv)
    if args.brake:
        brake_table()
        if not args.recordings:
            return 0
        print()
    if not args.recordings:
        parser.error('give recordings to fit, or --brake')
    runs = [load(p) for p in args.recordings]
    print('Recordings:')
    for run_id, build, samples in runs:
        thrust = sum(s['T'] is not None for s in samples)
        span = samples[-1]['t'] - samples[0]['t'] if samples else 0
        print(f'  {run_id}  {build or "build unknown"}  {len(samples)} samples, {span:.0f} s, '
              f'{thrust} with bearing thrust, max {max((s["v"] for s in samples), default=0):.1f} b/s')
    C, c_n = fit_gain(runs)
    print('\nFit:')
    if C is None:
        print('  thrust gain C: no settled thrust samples (needs a v158+ recording)')
        return 1
    lags = fit_lags(runs, C)
    hull = fit_hull(runs, C, lags[0], lags[1])
    rundown, r_n = fit_rundown(runs)
    print(f'  C (thrust per unit output)   {C:.4g}   from {c_n} settled samples')
    print(f'  RISE / DECAY lag             {lags[0]:.1f} s / {lags[1]:.1f} s   thrust RMS {lags[2]:.0f} over {lags[3]} samples')
    if hull:
        print(f'  K (b/s^2 per thrust unit)    {hull[0]:.3g}   DRAG {hull[1]:.2f} s   from {hull[2]} samples')
    print(f'  RUNDOWN (output release /s)  {rundown:.3f}   median of {r_n} samples' if rundown else '  RUNDOWN: no release samples')
    if hull and hull[1]:
        print(f'  steady speed at 0.32 output  {hull[0] * C * hull[1] * .32:.2f} b/s')
    print('\nModel constants (propulsion_model.lua):', ', '.join(f'{k} {v:g}' for k, v in MODEL.items()))
    print('\nSelected-zero stops replayed with the model constants:')
    for run_id, _, samples in runs:
        for seg in stops(samples):
            v0, rms, vmin, rmin, trms = replay(seg, MODEL)
            extra = f', thrust RMS {trms:.0f}' if trms is not None else ''
            print(f'  {run_id} from {v0:5.2f} b/s: speed RMS {rms:.2f} b/s; lowest speed model {vmin:.2f} / recorded {rmin:.2f}{extra}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
