#!/usr/bin/env python3
"""
Convert Lambergar .bin (bin40 format) to Nodchip .binpack format.

bin40 input (40 bytes per entry):
  [0:32]  sfen32  – Huffman-encoded position
  [32:34] score   – int16 cp (side-to-move relative)
  [34:36] move    – uint16, Lambergar encoding
  [36:38] ply     – uint16
  [38]    result  – int8: 1=STM win, 0=draw, -1=STM loss (side-to-move relative)
  [39]    padding

binpack output (34 bytes per entry):
  [0:8]   occupied bitboard (uint64, big-endian)
  [8:24]  nibble-packed pieces (16 bytes, 2 pieces/byte, LSB nibble first)
  [24:26] CompressedMove (uint16, big-endian)
  [26:28] signedToUnsigned(score), big-endian
  [28:30] ply (bits 0-13) | signedToUnsigned(result) << 14, big-endian
  [30:32] rule50 counter, big-endian
  [32:34] numPlies = 0x0000 (standalone entry, no continuation chain)

Note on FRC/DFRC castling rights:
  CompressedPosition can only represent castling rooks on a1/h1/a8/h8 (standard
  squares). FRC rooks on non-standard squares are encoded as regular rooks and
  the castling right is dropped. This is acceptable for NNUE training because
  the HalfKP/HalfKAv2 feature sets do not include castling rights.
"""

import argparse
import struct
import sys
from pathlib import Path

import chess
import numpy as np


# ---------------------------------------------------------------------------
# sfen32 position decoder (identical to validate_bin.py)
# ---------------------------------------------------------------------------

REVERSE_HUFFMAN = {
    (0, 1): 0,
    (1, 4): 1,
    (3, 4): 2,
    (5, 4): 3,
    (7, 4): 4,
    (9, 4): 5,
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


def decode_sfen32(raw: bytes) -> chess.Board:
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
# binpack CompressedPosition encoder
# ---------------------------------------------------------------------------

def _piece_nibble(board: chess.Board, sq: int, piece: chess.Piece) -> int:
    """Return the 4-bit nibble value for a piece on the given square."""
    pt    = piece.piece_type
    color = piece.color

    if pt == chess.PAWN:
        # Nibble 12: pawn that has an en-passant square directly behind it.
        # White pawn on rank 4 (0-indexed rank 3): ep square is sq-8.
        # Black pawn on rank 5 (0-indexed rank 4): ep square is sq+8.
        if color == chess.WHITE and chess.square_rank(sq) == 3:
            if board.ep_square is not None and board.ep_square == sq - 8:
                return 12
        elif color == chess.BLACK and chess.square_rank(sq) == 4:
            if board.ep_square is not None and board.ep_square == sq + 8:
                return 12
        return 0 if color == chess.WHITE else 1

    if pt == chess.KNIGHT:
        return 2 if color == chess.WHITE else 3

    if pt == chess.BISHOP:
        return 4 if color == chess.WHITE else 5

    if pt == chess.ROOK:
        # Nibble 13/14: rook with standard castling rights (a1/h1/a8/h8 only).
        # FRC rooks on non-standard squares fall through to 6/7 (regular rook).
        if color == chess.WHITE:
            if sq == chess.A1 and board.has_queenside_castling_rights(chess.WHITE):
                return 13
            if sq == chess.H1 and board.has_kingside_castling_rights(chess.WHITE):
                return 13
            return 6
        else:
            if sq == chess.A8 and board.has_queenside_castling_rights(chess.BLACK):
                return 14
            if sq == chess.H8 and board.has_kingside_castling_rights(chess.BLACK):
                return 14
            return 7

    if pt == chess.QUEEN:
        return 8 if color == chess.WHITE else 9

    if pt == chess.KING:
        if color == chess.WHITE:
            return 10
        # Nibble 15: black king and black is the side to move.
        return 15 if board.turn == chess.BLACK else 11

    return 0  # unreachable


def encode_compressed_position(board: chess.Board) -> bytes:
    """
    Encode a chess.Board into the 24-byte CompressedPosition format.

    Layout:
      bytes [0:8]  – occupied bitboard, big-endian uint64
      bytes [8:24] – nibble-packed piece values, 2 pieces per byte,
                     LSB nibble = first piece in occupancy iteration order
    """
    occupied = int(board.occupied)
    packed_state = bytearray(16)

    nibble_idx = 0
    for sq in chess.SquareSet(occupied):
        piece = board.piece_at(sq)
        nibble = _piece_nibble(board, sq, piece)
        byte_idx = nibble_idx >> 1
        if nibble_idx & 1:
            packed_state[byte_idx] |= nibble << 4   # high nibble
        else:
            packed_state[byte_idx] = nibble          # low nibble
        nibble_idx += 1

    return struct.pack(">Q", occupied) + bytes(packed_state)


# ---------------------------------------------------------------------------
# binpack CompressedMove encoder
# ---------------------------------------------------------------------------

# Lambergar flags → binpack MoveType
# 0 = Quiet/Capture → Normal (0)
# 1 = Promotion     → Promotion (1)
# 2 = En passant    → EnPassant (3)
# 3 = Castling      → Castle (2)
_FLAGS_TO_TYPE = {0: 0, 1: 1, 2: 3, 3: 2}

# Lambergar promo bits → binpack promo (both use Knight=0, Bishop=1, Rook=2, Queen=3)
# so no mapping needed — values are identical


def encode_compressed_move(move16: int, board: chess.Board) -> bytes:
    """
    Encode a Lambergar move16 into the 2-byte big-endian CompressedMove.

    Bit layout (from MSB):
      [15:14] move type (0=Normal, 1=Promotion, 2=Castle, 3=EnPassant)
      [13:8]  from_sq
      [7:2]   to_sq
      [1:0]   promo piece (0=Knight, 1=Bishop, 2=Rook, 3=Queen)
    """
    to_sq   =  move16        & 0x3F
    from_sq = (move16 >>  6) & 0x3F
    promo   = (move16 >> 12) & 0x03
    flags   = (move16 >> 14) & 0x03

    move_type = _FLAGS_TO_TYPE[flags]

    if flags == 3:  # castling: normalise to king→rook format
        if not board.chess960:
            # Stored as king→king-target; convert to king→rook.
            rank       = chess.square_rank(from_sq)
            target_file = chess.square_file(to_sq)
            rook_file   = 7 if target_file == 6 else 0   # g→h, c→a
            to_sq       = chess.square(rook_file, rank)
        # chess960: to_sq is already the rook-start square

    packed = (move_type << 14) | (from_sq << 8) | (to_sq << 2) | promo
    return struct.pack(">H", packed)


# ---------------------------------------------------------------------------
# signedToUnsigned zig-zag encoding (from nnue_data_binpack_format.h)
# ---------------------------------------------------------------------------

def signed_to_unsigned(v: int) -> int:
    """Zig-zag encode a signed int16 to unsigned uint16."""
    r = v & 0xFFFF
    if r & 0x8000:
        r ^= 0x7FFF
    r = ((r << 1) | (r >> 15)) & 0xFFFF
    return r


# ---------------------------------------------------------------------------
# Main conversion
# ---------------------------------------------------------------------------

BIN_ENTRY_SIZE    = 40
BINPACK_ENTRY_SIZE  = 34            # 32 packed bytes + 2 numPlies
BINPACK_CHUNK_SIZE  = 1 << 20       # 1 MiB — matches suggestedChunkSize
BINPACK_CHUNK_MAGIC = b"BINP"


def _write_chunk(out, buf: bytearray) -> None:
    """Write a BINP chunk: 4-byte magic + 4-byte LE size + data."""
    out.write(BINPACK_CHUNK_MAGIC)
    out.write(struct.pack("<I", len(buf)))
    out.write(buf)


def convert(src: Path, dst: Path, skip_decode_errors: bool = False) -> tuple[int, int]:
    """
    Convert src (.bin) to dst (.binpack).
    Returns (entries_written, entries_skipped).
    """
    data  = src.read_bytes()
    total = len(data) // BIN_ENTRY_SIZE
    written = 0
    skipped = 0

    chunk_buf = bytearray()

    with open(dst, "wb") as out:
        for i in range(total):
            off   = i * BIN_ENTRY_SIZE
            chunk = data[off: off + BIN_ENTRY_SIZE]

            score,  = struct.unpack_from("<h", chunk, 32)
            move16, = struct.unpack_from("<H", chunk, 34)
            ply,    = struct.unpack_from("<H", chunk, 36)
            result, = struct.unpack_from("<b", chunk, 38)

            try:
                board = decode_sfen32(chunk[0:32])
            except Exception as exc:
                if skip_decode_errors:
                    skipped += 1
                    continue
                raise RuntimeError(f"entry {i}: decode failed — {exc}") from exc

            comp_pos  = encode_compressed_position(board)
            comp_move = encode_compressed_move(move16, board)

            score_u  = signed_to_unsigned(score)
            result_u = signed_to_unsigned(result)
            pr       = (ply & 0x3FFF) | (result_u << 14)
            rule50   = board.halfmove_clock & 0xFFFF

            # 32-byte packed entry
            entry = comp_pos + comp_move + struct.pack(">HHH", score_u, pr, rule50)
            assert len(entry) == 32

            # 2-byte numPlies = 0 (standalone, no continuation chain)
            chunk_buf += entry + b"\x00\x00"
            written += 1

            # Flush when the buffer reaches the chunk size
            if len(chunk_buf) >= BINPACK_CHUNK_SIZE:
                _write_chunk(out, chunk_buf)
                chunk_buf = bytearray()

            if written % 100_000 == 0:
                print(f"  {written:,} / {total:,} entries written...")

        # Flush remaining entries as a final chunk
        if chunk_buf:
            _write_chunk(out, chunk_buf)

    return written, skipped


def main():
    parser = argparse.ArgumentParser(
        description="Convert Lambergar .bin to Nodchip .binpack"
    )
    parser.add_argument("input",  help="Input .bin file")
    parser.add_argument("output", help="Output .binpack file")
    parser.add_argument("--skip-errors", action="store_true",
                        help="Skip entries that fail position decode (default: abort)")
    args = parser.parse_args()

    src = Path(args.input)
    dst = Path(args.output)

    if not src.exists():
        print(f"Error: input not found: {src}", file=sys.stderr)
        sys.exit(1)

    total_entries = src.stat().st_size // BIN_ENTRY_SIZE
    print(f"Input:   {src}  ({total_entries:,} entries)")
    print(f"Output:  {dst}")

    written, skipped = convert(src, dst, skip_decode_errors=args.skip_errors)

    out_mb = dst.stat().st_size / (1024 * 1024)
    print(f"Done: {written:,} entries written ({out_mb:.2f} MB)"
          + (f", {skipped} skipped" if skipped else ""))


if __name__ == "__main__":
    main()
