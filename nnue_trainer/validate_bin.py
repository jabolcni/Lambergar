#!/usr/bin/env python3
"""
Validate a .bin training data file (sfen32 format, 40 bytes per entry).

Entry layout (40 bytes):
  [0:32]  sfen32  – Huffman-encoded position
  [32:34] score   – int16, centipawns (side-to-move relative)
  [34:36] move    – uint16, encoded move
  [36:38] ply     – uint16
  [38]    result  – int8: 1=white win, 0=draw, -1=black win
  [39]    padding – uint8

Move encoding (16-bit):
  bits  5:0  – to_sq
  bits 11:6  – from_sq
  bits 13:12 – promotion piece (0=N,1=B,2=R,3=Q)
  bits 15:14 – flags (0=normal,1=promotion,2=en-passant,3=castling)
"""

import argparse
import re
import struct
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

import chess
import numpy as np


# ---------------------------------------------------------------------------
# Position decoder (sfen32 Huffman encoding, shared with binhce2plain.py)
# ---------------------------------------------------------------------------

REVERSE_HUFFMAN = {
    (0, 1): 0,  # empty
    (1, 4): 1,  # Pawn
    (3, 4): 2,  # Knight
    (5, 4): 3,  # Bishop
    (7, 4): 4,  # Rook
    (9, 4): 5,  # Queen
}


def _bit(data: np.ndarray, pos: int):
    return int((data[pos >> 3] >> (pos & 7)) & 1), pos + 1


def _bits(data: np.ndarray, pos: int, n: int):
    v = 0
    for i in range(n):
        b, pos = _bit(data, pos)
        v |= b << i
    return v, pos


def _piece_at(data: np.ndarray, pos: int):
    b, pos = _bit(data, pos)
    if b == 0:
        return None, None, pos
    code = b
    for i in range(3):
        b, pos = _bit(data, pos)
        code |= b << (i + 1)
    piece_type = REVERSE_HUFFMAN.get((code, 4))
    if piece_type is None:
        return None, None, pos
    color_bit, pos = _bit(data, pos)
    color = chess.WHITE if color_bit == 0 else chess.BLACK
    return piece_type, color, pos


def _find_rooks(board: chess.Board, color: chess.Color):
    rank = 0 if color == chess.WHITE else 7
    king_file = chess.square_file(board.king(color))
    left, right = [], []
    for f in range(8):
        sq = chess.square(f, rank)
        p = board.piece_at(sq)
        if p and p.piece_type == chess.ROOK and p.color == color:
            (right if f > king_file else left).append(f)
    return sorted(left), sorted(right)


def decode_position(raw: bytes) -> chess.Board:
    data = np.frombuffer(raw, dtype=np.uint8)
    board = chess.Board(None)
    board.chess960 = False
    pos = 0

    side, pos = _bit(data, pos)
    board.turn = chess.WHITE if side == 0 else chess.BLACK

    wk_sq, pos = _bits(data, pos, 6)
    bk_sq, pos = _bits(data, pos, 6)
    board.set_piece_at(wk_sq, chess.Piece(chess.KING, chess.WHITE))
    board.set_piece_at(bk_sq, chess.Piece(chess.KING, chess.BLACK))

    for r in reversed(range(8)):
        for f in range(8):
            sq = r * 8 + f
            if sq not in (wk_sq, bk_sq):
                pt, color, pos = _piece_at(data, pos)
                if pt:
                    board.set_piece_at(sq, chess.Piece(pt, color))

    wk, pos = _bit(data, pos)
    wq, pos = _bit(data, pos)
    bk, pos = _bit(data, pos)
    bq, pos = _bit(data, pos)

    castling = 0
    w_left, w_right = _find_rooks(board, chess.WHITE)
    b_left, b_right = _find_rooks(board, chess.BLACK)

    def _assign(color, kingside, enabled, left_r, right_r):
        nonlocal castling
        if not enabled:
            return
        king_sq = board.king(color)
        if king_sq is None:
            return
        rank = 0 if color == chess.WHITE else 7
        king_file = chess.square_file(king_sq)
        rooks = right_r if kingside else left_r
        rook_file = rooks[0] if (kingside and rooks) else (rooks[-1] if rooks else None)
        if rook_file is None:
            return
        rook_sq = chess.square(rook_file, rank)
        classical_king = chess.E1 if color == chess.WHITE else chess.E8
        classical_rook_ks = chess.H1 if color == chess.WHITE else chess.H8
        classical_rook_qs = chess.A1 if color == chess.WHITE else chess.A8
        if kingside and king_sq == classical_king and rook_sq == classical_rook_ks:
            castling |= chess.BB_H1 if color == chess.WHITE else chess.BB_H8
        elif not kingside and king_sq == classical_king and rook_sq == classical_rook_qs:
            castling |= chess.BB_A1 if color == chess.WHITE else chess.BB_A8
        else:
            castling |= chess.BB_SQUARES[rook_sq]
            board.chess960 = True

    _assign(chess.WHITE, True,  wk, w_left, w_right)
    _assign(chess.WHITE, False, wq, w_left, w_right)
    _assign(chess.BLACK, True,  bk, b_left, b_right)
    _assign(chess.BLACK, False, bq, b_left, b_right)
    board.castling_rights = castling

    ep_flag, pos = _bit(data, pos)
    if ep_flag:
        ep_sq, pos = _bits(data, pos, 6)
        board.ep_square = ep_sq
    else:
        board.ep_square = None

    hmc, pos = _bits(data, pos, 6)
    fml_lo, pos = _bits(data, pos, 8)
    fml_hi, pos = _bits(data, pos, 8)
    hmc_hi, pos = _bit(data, pos)
    board.halfmove_clock = hmc | (hmc_hi << 6)
    board.fullmove_number = fml_lo | (fml_hi << 8)

    return board


# ---------------------------------------------------------------------------
# Move decoder
# ---------------------------------------------------------------------------

_PROMO_MAP = {0: 'n', 1: 'b', 2: 'r', 3: 'q'}
_PROMO_PIECE = {0: chess.KNIGHT, 1: chess.BISHOP, 2: chess.ROOK, 3: chess.QUEEN}


def decode_move_obj(move_int: int, board: chess.Board) -> chess.Move:
    """Decode 16-bit move integer to a chess.Move object."""
    to_sq   =  move_int        & 0x3F
    from_sq = (move_int >>  6) & 0x3F
    promo   = (move_int >> 12) & 0x03
    flags   = (move_int >> 14) & 0x03

    if flags == 3:  # castling – normalise to king→rook-start
        if not board.chess960:
            rank = chess.square_rank(from_sq)
            target_file = chess.square_file(to_sq)
            rook_file = 7 if target_file == 6 else 0
            to_sq = chess.square(rook_file, rank)

    promotion = _PROMO_PIECE[promo] if flags == 1 else None
    return chess.Move(from_sq, to_sq, promotion=promotion)


def decode_move_uci(move_int: int, board: chess.Board) -> str:
    """
    Decode 16-bit move integer to UCI string in chess960 format.

    The engine's legality checker always runs with UCI_Chess960=true so it
    outputs castling as king→rook-start for every position.  Storage format:
      - chess960 position: stored as king→rook-start (use as-is)
      - standard position: stored as king→king-target (g1/c1); convert back
        to king→rook-start so it matches engine output.
    """
    to_sq   =  move_int        & 0x3F
    from_sq = (move_int >>  6) & 0x3F
    promo   = (move_int >> 12) & 0x03
    flags   = (move_int >> 14) & 0x03

    if flags == 3:  # castling – normalise to chess960 king→rook-start format
        if not board.chess960:
            # Stored as king→king-target (g1=6 or c1=2 for white).
            # For standard chess the rooks are always on h- or a-file.
            rank = chess.square_rank(from_sq)
            target_file = chess.square_file(to_sq)
            rook_file = 7 if target_file == 6 else 0   # g→h (kingside), c→a (queenside)
            to_sq = chess.square(rook_file, rank)
        # chess960: to_sq is already the rook-start square – use as-is

    from_name = chess.square_name(from_sq)
    to_name   = chess.square_name(to_sq)

    if flags == 1:  # promotion
        return from_name + to_name + _PROMO_MAP.get(promo, 'q')
    return from_name + to_name


# ---------------------------------------------------------------------------
# Entry layout
# ---------------------------------------------------------------------------

ENTRY_SIZE  = 40
SCORE_LIMIT = 30_000
SCORE_WARN  = 10_000


@dataclass
class Entry:
    index: int
    raw_pos: bytes
    score: int
    move: int
    ply: int
    result: int


def read_entries(path: Path) -> list[Entry]:
    data = path.read_bytes()
    remainder = len(data) % ENTRY_SIZE
    if remainder:
        print(f"  WARNING: file size {len(data)} is not a multiple of {ENTRY_SIZE} "
              f"({remainder} trailing bytes ignored)")
    entries = []
    for i in range(len(data) // ENTRY_SIZE):
        off = i * ENTRY_SIZE
        chunk = data[off: off + ENTRY_SIZE]
        score,  = struct.unpack_from("<h", chunk, 32)
        move,   = struct.unpack_from("<H", chunk, 34)
        ply,    = struct.unpack_from("<H", chunk, 36)
        result, = struct.unpack_from("<b", chunk, 38)
        entries.append(Entry(i, chunk[0:32], score, move, ply, result))
    return entries


# ---------------------------------------------------------------------------
# Validation checks
# ---------------------------------------------------------------------------

def validate_entries(entries: list[Entry], verbose: bool, max_decode: Optional[int],
                     error_on_check: bool = False, error_on_noisy: bool = False):
    """
    Run structural checks and decode positions.
    Returns (error_count, warning_count, per-entry stats, decoded_boards).
    """
    errors = 0
    warnings = 0
    decode_errors = 0
    invalid_results = 0
    score_outliers = 0
    score_suspicious = 0
    in_check_count = 0
    noisy_count = 0
    decode_limit = max_decode if max_decode is not None else len(entries)

    boards: list[Optional[chess.Board]] = []

    for e in entries:
        if e.result not in (-1, 0, 1):
            errors += 1
            invalid_results += 1
            if verbose:
                print(f"  [E] entry {e.index}: invalid result={e.result}")

        if abs(e.score) > SCORE_LIMIT:
            errors += 1
            score_outliers += 1
            if verbose:
                print(f"  [E] entry {e.index}: score={e.score} exceeds ±{SCORE_LIMIT}")
        elif abs(e.score) > SCORE_WARN:
            warnings += 1
            score_suspicious += 1
            if verbose:
                print(f"  [W] entry {e.index}: score={e.score} is large (>±{SCORE_WARN})")

        board = None
        if e.index < decode_limit:
            try:
                board = decode_position(e.raw_pos)
                if board.king(chess.WHITE) is None or board.king(chess.BLACK) is None:
                    errors += 1
                    decode_errors += 1
                    board = None
                    if verbose:
                        print(f"  [E] entry {e.index}: missing king after decode")
            except Exception as exc:
                errors += 1
                decode_errors += 1
                if verbose:
                    print(f"  [E] entry {e.index}: decode failed — {exc}")

        if board is not None:
            if board.is_check():
                in_check_count += 1
                if error_on_check:
                    errors += 1
                if verbose:
                    tag = "[E]" if error_on_check else "[W]"
                    print(f"  {tag} entry {e.index}: side to move is in check  (ply={e.ply})")

            if e.move != 0:
                try:
                    mv = decode_move_obj(e.move, board)
                    is_noisy = board.is_capture(mv) or mv.promotion is not None
                    if is_noisy:
                        noisy_count += 1
                        if error_on_noisy:
                            errors += 1
                        if verbose:
                            tag = "[E]" if error_on_noisy else "[W]"
                            kind = "promotion" if mv.promotion else "capture"
                            print(f"  {tag} entry {e.index}: noisy move ({kind}) {mv.uci()}  (ply={e.ply})")
                except Exception:
                    pass

        boards.append(board)

    return (errors, warnings, decode_errors, invalid_results, score_outliers,
            score_suspicious, in_check_count, noisy_count, boards)


# ---------------------------------------------------------------------------
# Engine-based legality check
# ---------------------------------------------------------------------------

def _query_engine_legal_moves(engine_path: Path, fens: list[str], timeout: int = 120) -> list[set[str]]:
    """
    Send a batch of FENs to the engine via the 'moves' UCI command.
    Returns a list of legal-move sets (one per FEN), in order.
    The engine marks each 'moves' response with an 'is_chess960:' prefix line
    which serves as the per-position delimiter.
    """
    # Force chess960 mode for the whole session so the engine always outputs
    # castling as king→rook-start regardless of whether earlier positions
    # triggered sync_position_chess960_state (which would permanently flip
    # the global uci_chess960 flag anyway).
    lines = ["setoption name UCI_Chess960 value true"]
    for fen in fens:
        lines.append(f"position fen {fen}")
        lines.append("moves")
    lines.append("quit")

    proc = subprocess.Popen(
        [str(engine_path)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    stdout, _ = proc.communicate("\n".join(lines) + "\n", timeout=timeout)

    # Each 'moves' block is preceded by 'is_chess960: ...' on its own line.
    blocks = re.split(r'is_chess960:[^\n]*\n', stdout)
    # blocks[0] is any preamble before the first moves command; skip it.
    move_sets = []
    move_re = re.compile(r'^\d+\.\s+(\S+)')
    for block in blocks[1:]:
        legal: set[str] = set()
        for line in block.splitlines():
            m = move_re.match(line.strip())
            if m:
                legal.add(m.group(1))
        move_sets.append(legal)
    return move_sets


def check_legality(
    entries: list[Entry],
    boards: list[Optional[chess.Board]],
    engine_path: Path,
    verbose: bool,
    batch_size: int = 500,
) -> tuple[int, int]:
    """
    For every entry with a successfully decoded board, ask the engine for the
    legal move list and verify the stored move is in it.
    Returns (illegal_count, skipped_count).
    """
    # Pair entries with their decoded boards; skip those that failed to decode.
    valid = [(e, b) for e, b in zip(entries, boards) if b is not None]
    skipped = len(entries) - len(valid)

    illegal = 0
    checked = 0

    for chunk_start in range(0, len(valid), batch_size):
        chunk = valid[chunk_start: chunk_start + batch_size]
        fens  = [b.fen(shredder=False) for _, b in chunk]

        try:
            move_sets = _query_engine_legal_moves(engine_path, fens)
        except subprocess.TimeoutExpired:
            print(f"  [E] engine timeout on batch starting at entry {chunk[0][0].index}")
            illegal += len(chunk)
            continue
        except Exception as exc:
            print(f"  [E] engine error: {exc}")
            illegal += len(chunk)
            continue

        for i, (entry, board) in enumerate(chunk):
            if i >= len(move_sets):
                # Engine returned fewer blocks than expected — parsing mismatch.
                if verbose:
                    print(f"  [E] entry {entry.index}: no engine response block")
                illegal += 1
                continue

            if entry.move == 0:
                # Null/empty move stored; skip without counting as error.
                skipped += 1
                continue

            move_uci   = decode_move_uci(entry.move, board)
            legal_moves = move_sets[i]
            checked += 1

            if move_uci not in legal_moves:
                illegal += 1
                if verbose:
                    print(f"  [E] entry {entry.index}: illegal move {move_uci} "
                          f"(ply={entry.ply}, score={entry.score})")
                    if legal_moves:
                        sample = sorted(legal_moves)[:8]
                        print(f"       legal moves: {' '.join(sample)}{'...' if len(legal_moves) > 8 else ''}")

    print(f"  Checked {checked} moves  ({skipped} skipped: decode failure or null move)")
    return illegal, skipped


# ---------------------------------------------------------------------------
# Statistics
# ---------------------------------------------------------------------------

def print_stats(entries: list[Entry]):
    total = len(entries)
    if total == 0:
        return

    scores  = [e.score for e in entries]
    plies   = [e.ply   for e in entries]
    white_w = sum(1 for e in entries if e.result ==  1)
    draws   = sum(1 for e in entries if e.result ==  0)
    black_w = sum(1 for e in entries if e.result == -1)
    opening = sum(1 for e in entries if e.ply < 20)
    mid     = sum(1 for e in entries if 20 <= e.ply < 60)
    endgame = sum(1 for e in entries if e.ply >= 60)

    def pct(n): return 100 * n / total

    print(f"\n--- Score distribution (cp, side-to-move relative) ---")
    print(f"  min={min(scores)}  max={max(scores)}  mean={sum(scores)/total:.1f}")
    print(f"  > +{SCORE_WARN}: {sum(1 for s in scores if s >  SCORE_WARN)}")
    print(f"  < -{SCORE_WARN}: {sum(1 for s in scores if s < -SCORE_WARN)}")

    print(f"\n--- Game result distribution ---")
    print(f"  White wins: {white_w:5d}  ({pct(white_w):.1f}%)")
    print(f"  Draws:      {draws:5d}  ({pct(draws):.1f}%)")
    print(f"  Black wins: {black_w:5d}  ({pct(black_w):.1f}%)")

    print(f"\n--- Ply distribution ---")
    print(f"  min={min(plies)}  max={max(plies)}  mean={sum(plies)/total:.1f}")
    print(f"  Opening  (< 20):  {opening:5d}  ({pct(opening):.1f}%)")
    print(f"  Midgame  (20-59): {mid:5d}  ({pct(mid):.1f}%)")
    print(f"  Endgame  (>= 60): {endgame:5d}  ({pct(endgame):.1f}%)")


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description="Validate a .bin NNUE training file")
    parser.add_argument("bin_file", help="Path to .bin file")
    parser.add_argument("--max-decode", type=int, default=None,
                        help="Limit position decoding to first N entries (default: all)")
    parser.add_argument("--check-legality", action="store_true",
                        help="Verify every stored move is legal (requires --engine)")
    parser.add_argument("--engine", default=None,
                        help="Path to Lambergar engine binary (required for --check-legality)")
    parser.add_argument("--batch-size", type=int, default=500,
                        help="Positions per engine batch call (default: 500)")
    parser.add_argument("--check-in-check", action="store_true",
                        help="Report positions where side to move is in check (as errors)")
    parser.add_argument("--check-noisy", action="store_true",
                        help="Report positions where best move is a capture or promotion (as errors)")
    parser.add_argument("--no-stats", action="store_true", help="Skip statistics output")
    parser.add_argument("-v", "--verbose", action="store_true",
                        help="Print details for every error/warning")
    args = parser.parse_args()

    if args.check_legality and not args.engine:
        print("Error: --check-legality requires --engine PATH", file=sys.stderr)
        sys.exit(1)

    engine_path = None
    if args.engine:
        engine_path = Path(args.engine)
        if not engine_path.exists():
            print(f"Error: engine not found: {engine_path}", file=sys.stderr)
            sys.exit(1)

    path = Path(args.bin_file)
    if not path.exists():
        print(f"Error: file not found: {path}", file=sys.stderr)
        sys.exit(1)

    size_bytes = path.stat().st_size
    n_entries  = size_bytes // ENTRY_SIZE
    print(f"File:    {path}")
    print(f"Size:    {size_bytes:,} bytes")
    print(f"Entries: {n_entries:,}  (entry size: {ENTRY_SIZE} bytes)")

    entries = read_entries(path)

    (errors, warnings, decode_err, inv_result, score_out, score_sus,
     in_check, noisy, boards) = validate_entries(
        entries, verbose=args.verbose, max_decode=args.max_decode,
        error_on_check=args.check_in_check, error_on_noisy=args.check_noisy,
    )

    if not args.no_stats:
        print_stats(entries)

    illegal_moves = 0
    legal_skipped = 0
    if args.check_legality:
        print(f"\n--- Move legality check (engine: {engine_path}) ---")
        illegal_moves, legal_skipped = check_legality(
            entries, boards, engine_path,
            verbose=args.verbose,
            batch_size=args.batch_size,
        )
        errors += illegal_moves
        print(f"  Illegal moves found: {illegal_moves}")

    print(f"\n--- Validation summary ---")
    print(f"  Errors:              {errors}")
    print(f"    Decode failures:   {decode_err}")
    print(f"    Invalid results:   {inv_result}")
    print(f"    Score outliers:    {score_out}  (|score| > {SCORE_LIMIT})")
    if args.check_legality:
        print(f"    Illegal moves:     {illegal_moves}")
    if args.check_in_check:
        print(f"    In-check pos:      {in_check}")
    if args.check_noisy:
        print(f"    Noisy moves:       {noisy}")
    print(f"  Warnings:            {warnings}")
    print(f"    Suspicious scores: {score_sus}  (|score| > {SCORE_WARN})")
    print(f"  In-check positions:  {in_check}{'  (counted as errors)' if args.check_in_check else ''}")
    print(f"  Noisy moves:         {noisy}{'  (counted as errors)' if args.check_noisy else ''}")

    if errors == 0 and warnings == 0:
        print("\nOK — all checks passed.")
        sys.exit(0)
    elif errors == 0:
        print(f"\nOK with {warnings} warning(s).")
        sys.exit(0)
    else:
        print(f"\nFAILED — {errors} error(s) found.")
        sys.exit(1)


if __name__ == "__main__":
    main()
