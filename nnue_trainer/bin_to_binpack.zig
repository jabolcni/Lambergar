/// Convert Lambergar .bin (bin40) to Nodchip .binpack format.
///
/// Build: zig build-exe bin_to_binpack.zig -O ReleaseFast
/// Usage: ./bin_to_binpack <input.bin> <output.binpack>

const std = @import("std");

const BIN_ENTRY_SIZE: usize = 40;
const CHUNK_SIZE: usize = 1 << 20; // 1 MiB, matches suggestedChunkSize

// Piece type constants (Lambergar Huffman order)
const PT_EMPTY: u8 = 0;
const PT_PAWN: u8 = 1;
const PT_KNIGHT: u8 = 2;
const PT_BISHOP: u8 = 3;
const PT_ROOK: u8 = 4;
const PT_QUEEN: u8 = 5;
const PT_KING: u8 = 6;

const C_WHITE: u8 = 0;
const C_BLACK: u8 = 1;
const NO_SQ: u8 = 0xFF;

// Decoded position (everything needed for CompressedPosition + CompressedMove)
const Pos = struct {
    pt: [64]u8 = [_]u8{0} ** 64, // piece type per square, 0 = empty
    col: [64]u8 = undefined, // piece color per square (only valid when pt != 0)
    turn: u8 = C_WHITE,
    wk_sq: u8 = NO_SQ,
    bk_sq: u8 = NO_SQ,
    ep_sq: u8 = NO_SQ, // NO_SQ if none
    rule50: u8 = 0,
    // Castling rook squares; NO_SQ means no right for that side
    crook_wk: u8 = NO_SQ, // white kingside rook sq (standard = h1=7)
    crook_wq: u8 = NO_SQ, // white queenside rook sq (standard = a1=0)
    crook_bk: u8 = NO_SQ, // black kingside rook sq  (standard = h8=63)
    crook_bq: u8 = NO_SQ, // black queenside rook sq (standard = a8=56)
    is_frc: bool = false,
};

// ---------------------------------------------------------------------------
// Bit reader (LSB-first, matching the sfen32 encoding)
// ---------------------------------------------------------------------------

const BitReader = struct {
    data: [*]const u8,
    cursor: usize = 0,

    fn readBit(self: *BitReader) u1 {
        const b: u1 = @intCast((self.data[self.cursor >> 3] >> @as(u3, @intCast(self.cursor & 7))) & 1);
        self.cursor += 1;
        return b;
    }

    fn readU6(self: *BitReader) u8 {
        var v: u8 = 0;
        for (0..6) |i| v |= @as(u8, self.readBit()) << @intCast(i);
        return v;
    }

    fn readU8(self: *BitReader) u8 {
        var v: u8 = 0;
        for (0..8) |i| v |= @as(u8, self.readBit()) << @intCast(i);
        return v;
    }
};

// ---------------------------------------------------------------------------
// sfen32 decoder
// ---------------------------------------------------------------------------

/// Map 4-bit Huffman code → piece type. Code is always odd (first bit = 1).
fn huffmanPT(code: u8) u8 {
    return switch (code) {
        1 => PT_PAWN,
        3 => PT_KNIGHT,
        5 => PT_BISHOP,
        7 => PT_ROOK,
        9 => PT_QUEEN,
        else => PT_EMPTY,
    };
}

fn decodeSfen32(raw: *const [32]u8, pos: *Pos) void {
    var r = BitReader{ .data = raw };

    pos.pt = [_]u8{0} ** 64;
    pos.ep_sq = NO_SQ;
    pos.crook_wk = NO_SQ;
    pos.crook_wq = NO_SQ;
    pos.crook_bk = NO_SQ;
    pos.crook_bq = NO_SQ;
    pos.is_frc = false;

    pos.turn = r.readBit();
    pos.wk_sq = r.readU6();
    pos.bk_sq = r.readU6();
    pos.pt[pos.wk_sq] = PT_KING;
    pos.col[pos.wk_sq] = C_WHITE;
    pos.pt[pos.bk_sq] = PT_KING;
    pos.col[pos.bk_sq] = C_BLACK;

    // Pieces: rank 8→1, file A→H (skipping king squares)
    var rank: i8 = 7;
    while (rank >= 0) : (rank -= 1) {
        for (0..8) |file| {
            const sq: u8 = @as(u8, @intCast(rank)) * 8 + @as(u8, @intCast(file));
            if (sq == pos.wk_sq or sq == pos.bk_sq) continue;
            if (r.readBit() == 0) {
                pos.pt[sq] = PT_EMPTY;
                continue;
            }
            // Read 3 more bits → 4-bit code (always odd because first bit = 1)
            const code: u8 = 1 | (@as(u8, r.readBit()) << 1) |
                (@as(u8, r.readBit()) << 2) |
                (@as(u8, r.readBit()) << 3);
            pos.pt[sq] = huffmanPT(code);
            pos.col[sq] = r.readBit();
        }
    }

    // Castling rights (4 bits)
    const c_wk = r.readBit();
    const c_wq = r.readBit();
    const c_bk = r.readBit();
    const c_bq = r.readBit();

    // White castling rook squares
    const wk_file: u8 = pos.wk_sq & 7;
    if (c_wk == 1) {
        // Kingside: closest rook to the RIGHT of white king on rank 1
        var f: u8 = wk_file + 1;
        while (f < 8) : (f += 1) {
            if (pos.pt[f] == PT_ROOK and pos.col[f] == C_WHITE) {
                pos.crook_wk = f;
                if (pos.wk_sq != 4 or f != 7) pos.is_frc = true;
                break;
            }
        }
    }
    if (c_wq == 1 and wk_file > 0) {
        // Queenside: closest rook to the LEFT of white king on rank 1
        var f: i8 = @intCast(wk_file - 1);
        while (f >= 0) : (f -= 1) {
            const sf: u8 = @intCast(f);
            if (pos.pt[sf] == PT_ROOK and pos.col[sf] == C_WHITE) {
                pos.crook_wq = sf;
                if (pos.wk_sq != 4 or sf != 0) pos.is_frc = true;
                break;
            }
        }
    }

    // Black castling rook squares (rank 8, squares 56-63)
    const bk_file: u8 = pos.bk_sq - 56;
    if (c_bk == 1) {
        var f: u8 = bk_file + 1;
        while (f < 8) : (f += 1) {
            const sq: u8 = 56 + f;
            if (pos.pt[sq] == PT_ROOK and pos.col[sq] == C_BLACK) {
                pos.crook_bk = sq;
                if (pos.bk_sq != 60 or sq != 63) pos.is_frc = true;
                break;
            }
        }
    }
    if (c_bq == 1 and bk_file > 0) {
        var f: i8 = @intCast(bk_file - 1);
        while (f >= 0) : (f -= 1) {
            const sq: u8 = 56 + @as(u8, @intCast(f));
            if (pos.pt[sq] == PT_ROOK and pos.col[sq] == C_BLACK) {
                pos.crook_bq = sq;
                if (pos.bk_sq != 60 or sq != 56) pos.is_frc = true;
                break;
            }
        }
    }

    // En passant
    if (r.readBit() == 1) pos.ep_sq = r.readU6();

    // Rule50 low (6 bits), fullmove lo+hi (skip 16 bits), rule50 high bit
    const rule50_lo = r.readU6();
    _ = r.readU8(); // fullmove lo
    _ = r.readU8(); // fullmove hi
    const rule50_hi = r.readBit();
    pos.rule50 = rule50_lo | (@as(u8, rule50_hi) << 6);
}

// ---------------------------------------------------------------------------
// CompressedPosition encoder (24 bytes: 8 occupied + 16 nibble-packed pieces)
// ---------------------------------------------------------------------------

fn pieceNibble(pos: *const Pos, sq: u8) u8 {
    const pt = pos.pt[sq];
    const col = pos.col[sq];
    return switch (pt) {
        PT_PAWN => blk: {
            // Nibble 12: the pawn that can be captured en passant
            if (col == C_WHITE and (sq >> 3) == 3) {
                if (pos.ep_sq != NO_SQ and pos.ep_sq == sq - 8) break :blk @as(u8, 12);
            } else if (col == C_BLACK and (sq >> 3) == 4) {
                if (pos.ep_sq != NO_SQ and pos.ep_sq == sq + 8) break :blk @as(u8, 12);
            }
            break :blk if (col == C_WHITE) @as(u8, 0) else 1;
        },
        PT_KNIGHT => if (col == C_WHITE) @as(u8, 2) else 3,
        PT_BISHOP => if (col == C_WHITE) @as(u8, 4) else 5,
        PT_ROOK => blk: {
            if (col == C_WHITE) {
                // Nibble 13: standard castling rook (a1 or h1 only)
                if (sq == 0 and pos.crook_wq == 0) break :blk @as(u8, 13);
                if (sq == 7 and pos.crook_wk == 7) break :blk @as(u8, 13);
                break :blk @as(u8, 6);
            } else {
                // Nibble 14: standard castling rook (a8 or h8 only)
                if (sq == 56 and pos.crook_bq == 56) break :blk @as(u8, 14);
                if (sq == 63 and pos.crook_bk == 63) break :blk @as(u8, 14);
                break :blk @as(u8, 7);
            }
        },
        PT_QUEEN => if (col == C_WHITE) @as(u8, 8) else 9,
        PT_KING => blk: {
            if (col == C_WHITE) break :blk @as(u8, 10);
            // Nibble 15: black king when it is black's turn
            break :blk if (pos.turn == C_BLACK) @as(u8, 15) else 11;
        },
        else => 0,
    };
}

fn encodeCompressedPosition(pos: *const Pos, out: *[24]u8) void {
    // Compute occupied bitboard
    var occupied: u64 = 0;
    for (0..64) |sq| {
        if (pos.pt[sq] != PT_EMPTY) occupied |= @as(u64, 1) << @intCast(sq);
    }
    std.mem.writeInt(u64, out[0..8], occupied, .big);

    // Nibble-pack pieces in square order (LSB of occupied first)
    @memset(out[8..24], 0);
    var nibble_idx: usize = 0;
    var tmp = occupied;
    while (tmp != 0) {
        const sq: u8 = @intCast(@ctz(tmp));
        tmp &= tmp - 1;
        const nibble = pieceNibble(pos, sq);
        const byte = 8 + (nibble_idx >> 1);
        if (nibble_idx & 1 == 1) {
            out[byte] |= nibble << 4;
        } else {
            out[byte] = nibble;
        }
        nibble_idx += 1;
    }
}

// ---------------------------------------------------------------------------
// CompressedMove encoder (2 bytes big-endian)
//   [15:14] type: 0=Normal 1=Promotion 2=Castle 3=EnPassant
//   [13:8]  from_sq
//   [7:2]   to_sq
//   [1:0]   promo piece
// ---------------------------------------------------------------------------

fn encodeCompressedMove(move16: u16, pos: *const Pos) u16 {
    var to_sq: u8 = @intCast(move16 & 0x3F);
    const from_sq: u8 = @intCast((move16 >> 6) & 0x3F);
    const promo: u8 = @intCast((move16 >> 12) & 0x03);
    const flags: u8 = @intCast(move16 >> 14);

    // Lambergar flags → binpack MoveType: 0→0 1→1 2→3 3→2
    const move_type: u8 = switch (flags) {
        0 => 0,
        1 => 1,
        2 => 3,
        3 => 2,
        else => unreachable,
    };

    if (flags == 3 and !pos.is_frc) {
        // Standard chess: move stores king→king-dest; convert to king→rook
        const rank: u8 = from_sq >> 3;
        const rook_file: u8 = if ((to_sq & 7) == 6) 7 else 0; // g→h, c→a
        to_sq = rank * 8 + rook_file;
    }
    // FRC: to_sq is already the rook-start square, keep as-is

    return (@as(u16, move_type) << 14) | (@as(u16, from_sq) << 8) |
        (@as(u16, to_sq) << 2) | @as(u16, promo);
}

// ---------------------------------------------------------------------------
// Zig-zag signedToUnsigned (matches nnue_data_binpack_format.h)
// ---------------------------------------------------------------------------

fn signedToUnsigned(v: i16) u16 {
    var r: u16 = @bitCast(v);
    if (r & 0x8000 != 0) r ^= 0x7FFF;
    return (r << 1) | (r >> 15);
}

// ---------------------------------------------------------------------------
// Chunk writer
// ---------------------------------------------------------------------------

fn writeChunk(file: std.fs.File, payload: []const u8) !void {
    var header: [8]u8 = undefined;
    @memcpy(header[0..4], "BINP");
    std.mem.writeInt(u32, header[4..8], @intCast(payload.len), .little);
    try file.writeAll(&header);
    try file.writeAll(payload);
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 3) {
        std.debug.print("Usage: bin_to_binpack <input.bin> <output.binpack>\n", .{});
        std.process.exit(1);
    }

    const input_file = try std.fs.cwd().openFile(args[1], .{});
    defer input_file.close();

    const file_size = try input_file.getEndPos();
    const total: usize = file_size / BIN_ENTRY_SIZE;

    std.debug.print("Input:  {s}  ({d} entries)\nOutput: {s}\n",
        .{ args[1], total, args[2] });

    // Memory-map input for zero-copy sequential reads
    const data = try std.posix.mmap(
        null, file_size,
        std.posix.PROT.READ,
        .{ .TYPE = .PRIVATE },
        input_file.handle, 0,
    );
    defer std.posix.munmap(data);

    const output_file = try std.fs.cwd().createFile(args[2], .{ .truncate = true });
    defer output_file.close();

    // Static chunk buffer; extra headroom avoids bounds check in hot loop
    var chunk_buf: [CHUNK_SIZE + 64]u8 = undefined;
    var chunk_len: usize = 0;

    var pos: Pos = undefined;
    var written: usize = 0;
    const progress_interval = 1_000_000;

    for (0..total) |i| {
        const off = i * BIN_ENTRY_SIZE;
        const e = data[off .. off + BIN_ENTRY_SIZE];

        const score = std.mem.readInt(i16, e[32..34], .little);
        const move16 = std.mem.readInt(u16, e[34..36], .little);
        const ply = std.mem.readInt(u16, e[36..38], .little);
        const result: i8 = @bitCast(e[38]);

        decodeSfen32(e[0..32], &pos);

        var out: *[34]u8 = @ptrCast(chunk_buf[chunk_len..][0..34]);
        encodeCompressedPosition(&pos, out[0..24]);
        std.mem.writeInt(u16, out[24..26], encodeCompressedMove(move16, &pos), .big);
        std.mem.writeInt(u16, out[26..28], signedToUnsigned(score), .big);
        const result_u = signedToUnsigned(@as(i16, result));
        const pr: u16 = (ply & 0x3FFF) | (@as(u16, result_u) << 14);
        std.mem.writeInt(u16, out[28..30], pr, .big);
        std.mem.writeInt(u16, out[30..32], @as(u16, pos.rule50), .big);
        out[32] = 0;
        out[33] = 0; // numPlies = 0 (standalone entry)

        chunk_len += 34;
        written += 1;

        if (chunk_len >= CHUNK_SIZE) {
            try writeChunk(output_file, chunk_buf[0..chunk_len]);
            chunk_len = 0;
        }

        if (written % progress_interval == 0) {
            std.debug.print("  {d} / {d}\n", .{ written, total });
        }
    }

    if (chunk_len > 0) try writeChunk(output_file, chunk_buf[0..chunk_len]);

    const out_size = try output_file.getEndPos();
    std.debug.print("Done: {d} entries written ({d:.1} MB)\n",
        .{ written, @as(f64, @floatFromInt(out_size)) / (1024.0 * 1024.0) });
}
