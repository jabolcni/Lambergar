#!/usr/bin/env python3
"""
NNUE quality test: Pearson r, MAE, bias vs SF-d18 ground truth.
Samples N positions from a binpack file (seed-controlled), runs SF and the
Lambergar engine at multiple depths, reports the metrics used in the
engine_diagnostic_2026_06.md test series.

Usage:
  python3 automation/eval_quality.py \
    --net src/savsek.nnue \
    --engine ./lamb \
    --sf /path/to/stockfish \
    --binpack data/validation.binpack \
    --count 1000 --seed 42 \
    --depths 0 10 12
"""

import argparse
import ctypes
import glob
import math
import os
import random
import re
import subprocess
import sys

# ──────────────────────────────────────────────────────────
# Load the Sopel97 data loader .so for FEN extraction
# ──────────────────────────────────────────────────────────
_SO_DIR = os.path.join(os.path.dirname(__file__),
                       '../../nnue-pytorch-nodchip_ft_init')
_so_paths = glob.glob(os.path.join(_SO_DIR, '*training_data_loader*.so'))
if not _so_paths:
    sys.exit('Cannot find libtraining_data_loader.so')
_dll = ctypes.cdll.LoadLibrary(os.path.abspath(_so_paths[0]))

class _Fen(ctypes.Structure):
    _fields_ = [('size', ctypes.c_int), ('fen', ctypes.c_char_p)]

class _FenBatch(ctypes.Structure):
    _fields_ = [('size', ctypes.c_int), ('fens', ctypes.POINTER(_Fen))]

_dll.create_fen_batch_stream.restype  = ctypes.c_void_p
_dll.create_fen_batch_stream.argtypes = [
    ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_char_p),
    ctypes.c_int, ctypes.c_bool, ctypes.c_bool, ctypes.c_int,
    ctypes.c_bool, ctypes.c_int, ctypes.c_int]
_dll.destroy_fen_batch_stream.argtypes = [ctypes.c_void_p]
_dll.fetch_next_fen_batch.restype     = ctypes.POINTER(_FenBatch)
_dll.fetch_next_fen_batch.argtypes    = [ctypes.c_void_p]
_dll.destroy_fen_batch.argtypes       = [ctypes.POINTER(_FenBatch)]


def _fen_ply(fen):
    """Compute half-move ply from FEN string."""
    parts = fen.split()
    fullmove = int(parts[5])
    stm = parts[1]
    return (fullmove - 1) * 2 + (1 if stm == 'b' else 0)

def _fen_in_check(fen):
    """Return True if the side-to-move is in check (needs python-chess)."""
    try:
        import chess
        b = chess.Board(fen)
        return b.is_check()
    except Exception:
        return False

def fetch_fens(binpack, count, seed=42, ply_min=20, ply_max=60):
    """Sample positions from a binpack: ply in [ply_min, ply_max], not in check."""
    rng = random.Random(seed)
    fnames = (ctypes.c_char_p * 1)()
    fnames[0] = binpack.encode()
    # early_fen_skipping=ply_min skips first N positions of each game
    stream = _dll.create_fen_batch_stream(
        4, 1, fnames, 512, True, False, 0, False, ply_min, 0)

    collected = []
    while len(collected) < count * 20:
        v = _dll.fetch_next_fen_batch(stream)
        if not v:
            break
        b = v.contents
        for i in range(b.size):
            fen = b.fens[i].fen.decode()
            ply = _fen_ply(fen)
            if ply < ply_min or ply > ply_max:
                continue
            if _fen_in_check(fen):
                continue
            collected.append(fen)
        _dll.destroy_fen_batch(v)
        if len(collected) >= count * 30:
            break

    _dll.destroy_fen_batch_stream(stream)
    rng.shuffle(collected)
    return collected[:count]


# ──────────────────────────────────────────────────────────
# Engine runners — interactive UCI session (stdin kept open during search)
# ──────────────────────────────────────────────────────────
_CP_RE   = re.compile(r'score cp (-?\d+)')
_MATE_RE = re.compile(r'score mate (-?\d+)')
_LAMB_STATIC_RE = re.compile(r'(-?\d+) \(from white')


class _UCISession:
    """Keeps an engine process alive, sends commands, reads until a sentinel."""
    def __init__(self, binary, options=None):
        self._proc = subprocess.Popen(
            [binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self._send('uci')
        self._wait_for('uciok')
        for opt in (options or []):
            self._send(opt)
        self._send('isready')
        self._wait_for('readyok')

    def _send(self, cmd):
        self._proc.stdin.write(cmd + '\n')
        self._proc.stdin.flush()

    def _wait_for(self, keyword):
        while True:
            line = self._proc.stdout.readline().rstrip()
            if keyword in line:
                return line

    def eval_static_lamb(self, fen):
        """Lambergar 'eval' command → cp (white POV)."""
        self._send(f'position fen {fen}')
        self._send('eval')
        line = self._wait_for('from white')
        m = _LAMB_STATIC_RE.search(line)
        return int(m.group(1)) if m else None

    def search(self, fen, depth):
        """go depth N → cp (side-to-move POV, engine convention)."""
        self._send(f'position fen {fen}')
        self._send(f'go depth {depth}')
        cur_score = None
        while True:
            line = self._proc.stdout.readline().rstrip()
            m = _CP_RE.search(line)
            if m:
                cur_score = int(m.group(1))
                continue
            m = _MATE_RE.search(line)
            if m:
                cur_score = 30000 * (1 if int(m.group(1)) > 0 else -1)
                continue
            if line.startswith('bestmove'):
                return cur_score

    def close(self):
        try:
            self._send('quit')
            self._proc.wait(timeout=5)
        except Exception:
            self._proc.kill()


def _run_engine(binary, fens, depth, options=None, white_pov=True):
    """Return list of scores. white_pov=True: flip score if black to move."""
    sess = _UCISession(binary, options)
    scores = []
    for fen in fens:
        if depth == 0:
            s = sess.eval_static_lamb(fen)
        else:
            s = sess.search(fen, depth)
        if s is None:
            scores.append(None)
            continue
        # Convert to white-POV if requested (engine returns side-to-move POV)
        if white_pov and depth > 0:
            stm = fen.split()[1]  # 'w' or 'b'
            if stm == 'b':
                s = -s
        scores.append(s)
    sess.close()
    return scores


# ──────────────────────────────────────────────────────────
# Statistics
# ──────────────────────────────────────────────────────────
def pearson_r(xs, ys):
    n = len(xs)
    mx, my = sum(xs)/n, sum(ys)/n
    num   = sum((x-mx)*(y-my) for x,y in zip(xs,ys))
    den   = math.sqrt(sum((x-mx)**2 for x in xs) * sum((y-my)**2 for y in ys))
    return num/den if den else 0.0

def mae(xs, ys):
    return sum(abs(x-y) for x,y in zip(xs,ys)) / len(xs)

def bias(xs, ys):
    return sum(x-y for x,y in zip(xs,ys)) / len(xs)


# ──────────────────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────────────────
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--net',     required=True,  help='Path to .nnue file')
    ap.add_argument('--engine',  required=True,  help='Path to Lambergar binary')
    ap.add_argument('--sf',      required=True,  help='Path to Stockfish binary')
    ap.add_argument('--binpack', required=True,  help='Path to .binpack for position sampling')
    ap.add_argument('--count',   type=int, default=1000)
    ap.add_argument('--seed',    type=int, default=42)
    ap.add_argument('--depths',  type=int, nargs='+', default=[0, 10, 12])
    ap.add_argument('--sf-depth', type=int, default=18, dest='sf_depth')
    ap.add_argument('--max-score', type=int, default=400, dest='max_score',
                    help='Discard positions where |SF score| exceeds this (cp)')
    args = ap.parse_args()

    print(f'Sampling {args.count} positions from {args.binpack} (seed={args.seed})...')
    fens = fetch_fens(args.binpack, args.count, seed=args.seed)
    print(f'  Got {len(fens)} positions.')

    lamb_opts = [f'setoption name EvalFile value {args.net}']
    sf_opts   = [f'setoption name Threads value 1']

    print(f'Running SF depth {args.sf_depth} (ground truth)...')
    sf_scores = _run_engine(args.sf, fens, args.sf_depth, options=sf_opts, white_pov=True)
    valid = [(i, s) for i, s in enumerate(sf_scores)
             if s is not None and abs(s) <= args.max_score]
    print(f'  Got {len(valid)} SF scores (|score|<={args.max_score} cp).')

    sf_idx = [i for i, _ in valid]
    sf_vals = [s for _, s in valid]
    fens_v  = [fens[i] for i in sf_idx]

    print()
    print(f'{"Depth":>8}  {"r":>7}  {"MAE":>8}  {"Bias":>8}  {"n":>5}')
    print('-' * 48)

    for depth in args.depths:
        label = 'static' if depth == 0 else f'd{depth}'
        print(f'Running Lambergar {label}...', flush=True)
        raw = _run_engine(args.engine, fens_v, depth, options=lamb_opts, white_pov=True)
        pairs = [(lv, sv) for lv, sv in zip(raw, sf_vals) if lv is not None]
        if not pairs:
            print(f'  No valid scores at depth {depth}.')
            continue
        lv = [p[0] for p in pairs]
        sv = [p[1] for p in pairs]
        r  = pearson_r(lv, sv)
        ma = mae(lv, sv)
        bi = bias(lv, sv)
        print(f'  {label:>8}  r={r:.4f}  MAE={ma:.0f} cp  Bias={bi:+.0f} cp  (n={len(pairs)})')


if __name__ == '__main__':
    main()
