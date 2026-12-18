#!/usr/bin/env python3
"""
Measures the error of the CURRENT engine's static eval (whatever net is
embedded in the built binary — no EvalFile override) against two references:

  1. The binpack's stored score (a training-time label, itself usually a
     deeper/self-play search score) -> literal bias/std of
     (static_eval - stored_score).
  2. The actual game result (win/draw/loss, from the side-to-move
     perspective at save time) -> a binned logistic ("WDL") calibration fit
     P(score) = 1 / (1 + exp(-(score - bias) / scale)), done once for the
     live static eval and once for the stored score so the two calibrations
     can be compared directly.

Pipeline:
  1. Stratified sample from a .binpack via the existing Zig sampler
     (binpack_sample_fen), same tool rescore.py uses.
  2. N persistent engine workers (UCI "position fen ..." + "eval", no
     search) evaluate their slice of the sample.
  3. Combine, report bias/std and both sigmoid fits.

Usage:
  python3 eval_error_stats.py --n-positions 200000
"""
import argparse
from pathlib import Path
import os
import csv
import subprocess
import threading

import numpy as np
from scipy.optimize import curve_fit

ROOT = Path(__file__).resolve().parent.parent
ENGINE_CWD = str(ROOT)
ENGINE = os.environ.get("LAMBERGAR_ENGINE", str(ROOT / "zig-out/bin/lambergar"))
SAMPLER = os.environ.get("LAMBERGAR_SAMPLER", str(ROOT / "nnue_trainer/binpack_sample_fen"))
DEFAULT_SOURCE = str(ROOT / "data/validation.binpack")

SAMPLE_COLUMNS = ["fen", "pos_hex", "stored_score", "result", "ply", "rule50", "bucket"]


def sample_positions(source, n_total, max_abs_score, out_csv, seed):
    cmd = [SAMPLER, source, str(n_total), str(max_abs_score), out_csv, str(seed)]
    subprocess.run(cmd, cwd=ENGINE_CWD, check=True)


def mate_to_cp(mate):
    # Matches rescore.py's convention: forced-mate scores pushed far outside
    # the normal eval range so they don't masquerade as ordinary cp values.
    mag = 10000 - min(abs(mate), 900) * 10
    return mag if mate > 0 else -mag


def run_worker(rows, results, idx, deep_depth):
    proc = subprocess.Popen(
        [ENGINE], cwd=ENGINE_CWD,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, bufsize=1,
    )

    def send(cmd):
        proc.stdin.write(cmd + "\n")
        proc.stdin.flush()

    def read_until(token):
        lines = []
        while True:
            line = proc.stdout.readline()
            if not line:
                break
            lines.append(line)
            if token in line:
                break
        return lines

    send("uci")
    read_until("uciok")
    send("isready")
    read_until("readyok")

    out = []
    for row in rows:
        send(f"position fen {row['fen']}")

        send("eval")
        lines = read_until("perspective")
        eval_white = None
        for line in lines:
            parts = line.split()
            if len(parts) >= 1:
                try:
                    eval_white = int(parts[0])
                except ValueError:
                    continue
        if eval_white is None:
            continue
        side_to_move = row["fen"].split()[1]
        eval_stm = eval_white if side_to_move == "w" else -eval_white

        deep_score = float("nan")
        if deep_depth > 0:
            send(f"go depth {deep_depth}")
            lines = read_until("bestmove")
            for line in lines:
                if not line.startswith("info") or " score " not in line:
                    continue
                parts = line.split()
                if "cp" in parts:
                    deep_score = float(parts[parts.index("cp") + 1])
                elif "mate" in parts:
                    deep_score = float(mate_to_cp(int(parts[parts.index("mate") + 1])))
            deep_score = max(-32000.0, min(32000.0, deep_score))

        out.append((eval_stm, int(row["stored_score"]), int(row["result"]), int(row["bucket"]), deep_score))

    results[idx] = out
    send("quit")
    try:
        proc.wait(timeout=5)
    except Exception:
        proc.kill()


def sigmoid(x, bias, scale):
    return 1.0 / (1.0 + np.exp(-(x - bias) / scale))


def fit_calibration(scores, results, bin_width=25, bound=1000):
    # results: -1/0/1 (loss/draw/win) from side-to-move perspective ->
    # continuous game-score target in {0, 0.5, 1}.
    target = (results.astype(np.float64) + 1.0) / 2.0

    edges = np.arange(-bound, bound + bin_width, bin_width)
    bin_idx = np.digitize(scores, edges) - 1
    valid = (bin_idx >= 0) & (bin_idx < len(edges) - 1)

    centers, means, counts = [], [], []
    for b in range(len(edges) - 1):
        mask = valid & (bin_idx == b)
        n = mask.sum()
        if n < 20:
            continue
        centers.append((edges[b] + edges[b + 1]) / 2)
        means.append(target[mask].mean())
        counts.append(n)

    centers = np.array(centers)
    means = np.array(means)
    counts = np.array(counts)

    popt, _ = curve_fit(
        sigmoid, centers, means,
        p0=[0.0, 200.0],
        sigma=1.0 / np.sqrt(counts),
        absolute_sigma=False,
        maxfev=10000,
    )
    bias, scale = popt
    resid = means - sigmoid(centers, bias, scale)
    weighted_rms = np.sqrt(np.average(resid ** 2, weights=counts))
    return bias, scale, weighted_rms, len(centers)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", default=DEFAULT_SOURCE)
    ap.add_argument("--n-positions", type=int, default=200_000)
    ap.add_argument("--max-score", type=int, default=1000)
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--sample-csv", default=str(ROOT / "data/eval_error_sample.csv"))
    ap.add_argument("--skip-sample", action="store_true",
                     help="reuse an existing --sample-csv instead of resampling")
    ap.add_argument("--deep-depth", type=int, default=18,
                     help="fixed-depth search used as a deep reference score (0 to disable)")
    args = ap.parse_args()
    Path(args.sample_csv).parent.mkdir(parents=True, exist_ok=True)

    if args.skip_sample:
        print(f"Reusing existing sample at {args.sample_csv} ...")
    else:
        print(f"Sampling {args.n_positions} positions from {args.source} ...")
        sample_positions(args.source, args.n_positions, args.max_score, args.sample_csv, args.seed)

    with open(args.sample_csv, newline="") as f:
        rows = list(csv.DictReader(f))
    depth_note = f"depth-{args.deep_depth} search" if args.deep_depth > 0 else "no deep search"
    print(f"Loaded {len(rows)} sampled rows. Evaluating with {args.workers} engine workers ({depth_note}) ...")

    chunks = [rows[i::args.workers] for i in range(args.workers)]
    results = [None] * args.workers
    threads = [
        threading.Thread(target=run_worker, args=(chunks[i], results, i, args.deep_depth))
        for i in range(args.workers)
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    combined = [row for r in results for row in r]
    print(f"Got {len(combined)} evaluated positions (of {len(rows)} sampled).\n")

    arr = np.array(combined, dtype=np.float64)
    eval_stm, stored_score, result, bucket, deep_score = (
        arr[:, 0], arr[:, 1], arr[:, 2], arr[:, 3], arr[:, 4]
    )
    have_deep = args.deep_depth > 0

    err = eval_stm - stored_score
    print("=== Literal static-eval error vs. stored (label) score ===")
    print(f"  bias (mean error):   {err.mean():+.2f} cp")
    print(f"  deviation (std):     {err.std():.2f} cp")
    print()

    if have_deep:
        err_deep = eval_stm - deep_score
        label_vs_deep = stored_score - deep_score
        print(f"=== Literal static-eval error vs. depth-{args.deep_depth} search score ===")
        print(f"  bias (mean error):   {err_deep.mean():+.2f} cp")
        print(f"  deviation (std):     {err_deep.std():.2f} cp")
        print()
        print(f"=== Stored (label) score error vs. depth-{args.deep_depth} search score ===")
        print("  (sanity check: how far off was the training-time label itself?)")
        print(f"  bias (mean error):   {label_vs_deep.mean():+.2f} cp")
        print(f"  deviation (std):     {label_vs_deep.std():.2f} cp")
        print()

    print("=== Live static eval, conditioned on actual outcome ===")
    for label, mask_val in (("win", 1), ("draw", 0), ("loss", -1)):
        mask = result == mask_val
        if mask.any():
            print(f"  avg eval | {label:<5}: {eval_stm[mask].mean():+7.1f} cp  (n={mask.sum()})")
    print()

    print("=== WDL calibration fit: P(score) = sigmoid((score - bias) / scale) ===")
    fits = [("live static eval", eval_stm), ("stored (label) score", stored_score)]
    if have_deep:
        fits.append((f"depth-{args.deep_depth} search score", deep_score))
    for name, scores in fits:
        bias, scale, rms, nbins = fit_calibration(scores, result)
        print(f"  {name}:")
        print(f"    bias:            {bias:+.2f} cp  (0 = perfectly centered)")
        print(f"    scale:           {scale:.1f} cp  (cp for one e-fold change in odds)")
        print(f"    residual (RMS):  {rms:.4f}  (over {nbins} bins, win-rate units)")
    print()

    ref_name = f"vs depth-{args.deep_depth}" if have_deep else "vs stored label"
    ref_scores = deep_score if have_deep else stored_score
    print(f"=== Per-piece-count-bucket breakdown (live static eval, error {ref_name}) ===")
    print("  bucket  piece_count      n      bias(err)   std(err)    WDL-bias   WDL-scale   RMS")
    for b in range(8):
        mask = bucket == b
        n = int(mask.sum())
        lo, hi = 4 * b + 1, 4 * b + 4
        if n < 500:
            print(f"    {b}    {lo:>2}-{hi:<2}       {n:>7}   (too few samples)")
            continue
        e, s, r = eval_stm[mask], ref_scores[mask], result[mask]
        err_b = e - s
        try:
            wb, ws, rms_b, _ = fit_calibration(e, r, bin_width=25, bound=1000)
        except RuntimeError:
            wb, ws, rms_b = float("nan"), float("nan"), float("nan")
        print(f"    {b}    {lo:>2}-{hi:<2}       {n:>7}   {err_b.mean():+8.2f}   {err_b.std():7.2f}   "
              f"{wb:+8.2f}   {ws:8.1f}   {rms_b:.4f}")
    print()


if __name__ == "__main__":
    main()
