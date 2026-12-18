/// Sampler for deep-rescoring prep: selects up to n_total
/// positions from a Lambergar-generated .binpack file, split as evenly as
/// possible across the 8 output-layer-stack piece-count buckets (matching
/// src/nnue.zig's get_layer_stack_bucket exactly), restricted to positions
/// with |stored_score| <= max_abs_score. Uses reservoir sampling (Algorithm
/// R) per bucket in a single pass, so memory is bounded by the sample size,
/// not the corpus size, and every eligible position has equal probability
/// of selection regardless of how many candidates exist.
///
/// If a bucket has fewer eligible positions than its target share, it is
/// simply exhausted (all of its eligible positions are taken) — reported
/// clearly rather than silently under-filled or duplicated.
///
/// Each selected position is decoded back to a full FEN (reversing
/// bin_to_binpack.zig's CompressedPosition encoding) plus the raw 24-byte
/// position hex (so the exact original position can be reconstructed into a
/// new binpack record later without any FEN round-trip risk).
///
/// Output CSV: fen,pos_hex,stored_score,result,ply,rule50,bucket
///
/// Build: zig build-exe binpack_sample_fen.zig -O ReleaseFast
/// Usage: ./binpack_sample_fen <in.binpack> <n_total> <max_abs_score> <out.csv> [seed]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const POS_SIZE: usize = 24;
const SCORE_OFFSET: usize = 26;
const PR_OFFSET: usize = 28;
const RULE50_OFFSET: usize = 30;
const N_LS_BUCKETS: usize = 8;

const ChunkInfo = struct {
    payload_offset: u64,
    record_count: u64,
};

fn indexChunks(allocator: std.mem.Allocator, data: []const u8) ![]ChunkInfo {
    var list: std.ArrayList(ChunkInfo) = .empty;
    var offset: u64 = 0;
    while (offset < data.len) {
        const header = data[offset..][0..8];
        if (!std.mem.eql(u8, header[0..4], "BINP")) return error.BadMagic;
        const size = std.mem.readInt(u32, header[4..8], .little);
        if (size % RECORD_SIZE != 0) return error.UnexpectedRecordSize;
        try list.append(allocator, .{
            .payload_offset = offset + HEADER_SIZE,
            .record_count = size / RECORD_SIZE,
        });
        offset += HEADER_SIZE + size;
    }
    return list.toOwnedSlice(allocator);
}

fn buildPrefix(allocator: std.mem.Allocator, chunks: []const ChunkInfo) ![]u64 {
    var prefix = try allocator.alloc(u64, chunks.len + 1);
    prefix[0] = 0;
    for (chunks, 0..) |c, i| prefix[i + 1] = prefix[i] + c.record_count;
    return prefix;
}

fn chunkForRecord(prefix: []const u64, global_idx: u64) usize {
    var lo: usize = 0;
    var hi: usize = prefix.len - 1;
    while (lo + 1 < hi) {
        const mid = (lo + hi) / 2;
        if (prefix[mid] <= global_idx) lo = mid else hi = mid;
    }
    return lo;
}

fn recordOffset(chunks: []const ChunkInfo, prefix: []const u64, global_idx: u64) u64 {
    const c = chunkForRecord(prefix, global_idx);
    const local = global_idx - prefix[c];
    return chunks[c].payload_offset + local * RECORD_SIZE;
}

fn unsignedToSigned(r_in: u16) i16 {
    var r: u16 = (r_in << 15) | (r_in >> 1);
    if (r & 0x8000 != 0) r ^= 0x7FFF;
    return @bitCast(r);
}

fn bucketOf(piece_count: u32) usize {
    if (piece_count == 0) return 0;
    return @min((piece_count - 1) / 4, N_LS_BUCKETS - 1);
}

// ---------------------------------------------------------------------------
// CompressedPosition -> board decode (reverses bin_to_binpack.zig's
// encodeCompressedPosition / pieceNibble)
// ---------------------------------------------------------------------------

const Board = struct {
    pt: [64]u8 = [_]u8{0} ** 64,
    color: [64]u8 = undefined,
    turn_black: bool = false,
    ep_sq: u8 = 0xFF,
    castle_wk: bool = false,
    castle_wq: bool = false,
    castle_bk: bool = false,
    castle_bq: bool = false,
};

fn decodeCompressedPosition(bytes: *const [POS_SIZE]u8) Board {
    var b: Board = .{};
    const occupied = std.mem.readInt(u64, bytes[0..8], .big);

    var nibble_idx: usize = 0;
    var tmp = occupied;
    while (tmp != 0) {
        const sq: u8 = @intCast(@ctz(tmp));
        tmp &= tmp - 1;
        const byte_idx = 8 + (nibble_idx >> 1);
        const raw = bytes[byte_idx];
        const nib: u8 = if (nibble_idx & 1 == 1) (raw >> 4) else (raw & 0xF);
        nibble_idx += 1;

        switch (nib) {
            0 => {
                b.pt[sq] = 1;
                b.color[sq] = 0;
            },
            1 => {
                b.pt[sq] = 1;
                b.color[sq] = 1;
            },
            2 => {
                b.pt[sq] = 2;
                b.color[sq] = 0;
            },
            3 => {
                b.pt[sq] = 2;
                b.color[sq] = 1;
            },
            4 => {
                b.pt[sq] = 3;
                b.color[sq] = 0;
            },
            5 => {
                b.pt[sq] = 3;
                b.color[sq] = 1;
            },
            6 => {
                b.pt[sq] = 4;
                b.color[sq] = 0;
            },
            7 => {
                b.pt[sq] = 4;
                b.color[sq] = 1;
            },
            8 => {
                b.pt[sq] = 5;
                b.color[sq] = 0;
            },
            9 => {
                b.pt[sq] = 5;
                b.color[sq] = 1;
            },
            10 => {
                b.pt[sq] = 6;
                b.color[sq] = 0;
            },
            11 => {
                b.pt[sq] = 6;
                b.color[sq] = 1;
            },
            12 => {
                const rank_idx = sq >> 3;
                if (rank_idx == 3) {
                    b.pt[sq] = 1;
                    b.color[sq] = 0;
                    b.ep_sq = sq - 8;
                } else {
                    b.pt[sq] = 1;
                    b.color[sq] = 1;
                    b.ep_sq = sq + 8;
                }
            },
            13 => {
                b.pt[sq] = 4;
                b.color[sq] = 0;
                if (sq == 0) b.castle_wq = true else if (sq == 7) b.castle_wk = true;
            },
            14 => {
                b.pt[sq] = 4;
                b.color[sq] = 1;
                if (sq == 56) b.castle_bq = true else if (sq == 63) b.castle_bk = true;
            },
            15 => {
                b.pt[sq] = 6;
                b.color[sq] = 1;
                b.turn_black = true;
            },
            else => unreachable,
        }
    }
    return b;
}

fn pieceChar(pt: u8, color: u8) u8 {
    const white_chars = "PNBRQK";
    const black_chars = "pnbrqk";
    return if (color == 0) white_chars[pt - 1] else black_chars[pt - 1];
}

fn squareName(sq: u8, out: *[2]u8) void {
    out[0] = 'a' + (sq & 7);
    out[1] = '1' + (sq >> 3);
}

fn writeFen(buf: []u8, b: *const Board, rule50: u16, ply: u16) ![]u8 {
    var w = std.io.fixedBufferStream(buf);
    const writer = w.writer();

    var rank: i8 = 7;
    while (rank >= 0) : (rank -= 1) {
        var empty_run: u8 = 0;
        var file: u8 = 0;
        while (file < 8) : (file += 1) {
            const sq: u8 = @as(u8, @intCast(rank)) * 8 + file;
            if (b.pt[sq] == 0) {
                empty_run += 1;
            } else {
                if (empty_run > 0) {
                    try writer.print("{d}", .{empty_run});
                    empty_run = 0;
                }
                try writer.writeByte(pieceChar(b.pt[sq], b.color[sq]));
            }
        }
        if (empty_run > 0) try writer.print("{d}", .{empty_run});
        if (rank > 0) try writer.writeByte('/');
    }

    try writer.writeByte(' ');
    try writer.writeByte(if (b.turn_black) 'b' else 'w');
    try writer.writeByte(' ');

    var any_castle = false;
    if (b.castle_wk) {
        try writer.writeByte('K');
        any_castle = true;
    }
    if (b.castle_wq) {
        try writer.writeByte('Q');
        any_castle = true;
    }
    if (b.castle_bk) {
        try writer.writeByte('k');
        any_castle = true;
    }
    if (b.castle_bq) {
        try writer.writeByte('q');
        any_castle = true;
    }
    if (!any_castle) try writer.writeByte('-');

    try writer.writeByte(' ');
    if (b.ep_sq == 0xFF) {
        try writer.writeByte('-');
    } else {
        var name: [2]u8 = undefined;
        squareName(b.ep_sq, &name);
        try writer.writeAll(&name);
    }

    const fullmove = ply / 2 + 1;
    try writer.print(" {d} {d}", .{ rule50, fullmove });

    return w.getWritten();
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 5) {
        std.debug.print("Usage: binpack_sample_fen <in.binpack> <n_total> <max_abs_score> <out.csv> [seed]\n", .{});
        return;
    }

    const in_path = args[1];
    const n_total = try std.fmt.parseInt(u64, args[2], 10);
    const max_abs_score = try std.fmt.parseInt(i32, args[3], 10);
    const out_path = args[4];
    const seed: u64 = if (args.len > 5) try std.fmt.parseInt(u64, args[5], 10) else 42;

    const per_bucket_target: u64 = (n_total + N_LS_BUCKETS - 1) / N_LS_BUCKETS;

    const in_file = try std.fs.cwd().openFile(in_path, .{});
    defer in_file.close();
    const file_size = try in_file.getEndPos();
    const data = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    defer std.posix.munmap(data);

    const chunks = try indexChunks(allocator, data);
    const prefix = try buildPrefix(allocator, chunks);
    const total_records = prefix[prefix.len - 1];
    std.debug.print("  {d} records in file. Target: {d}/bucket, |score|<={d}\n", .{ total_records, per_bucket_target, max_abs_score });

    // Per-bucket reservoirs (Algorithm R) + running "eligible seen" counts.
    var reservoirs: [N_LS_BUCKETS][]u64 = undefined;
    for (&reservoirs) |*r| r.* = try allocator.alloc(u64, per_bucket_target);
    var seen: [N_LS_BUCKETS]u64 = [_]u64{0} ** N_LS_BUCKETS;

    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();

    std.debug.print("Scanning (single pass, reservoir sampling)...\n", .{});
    var gidx: u64 = 0;
    for (chunks) |c| {
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = data[off..][0..RECORD_SIZE];
            const occupied = std.mem.readInt(u64, rec[0..8], .big);
            const piece_count: u32 = @popCount(occupied);
            const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
            const score = unsignedToSigned(score_u);

            if (@abs(@as(i32, score)) <= max_abs_score) {
                const b = bucketOf(piece_count);
                const s = seen[b];
                if (s < per_bucket_target) {
                    reservoirs[b][s] = gidx;
                } else {
                    const j = rnd.uintLessThan(u64, s + 1);
                    if (j < per_bucket_target) reservoirs[b][j] = gidx;
                }
                seen[b] += 1;
            }
            gidx += 1;
        }
    }

    var total_selected: u64 = 0;
    std.debug.print("\nBucket fill report:\n", .{});
    for (0..N_LS_BUCKETS) |b| {
        const got = @min(seen[b], per_bucket_target);
        total_selected += got;
        const short_flag: []const u8 = if (seen[b] < per_bucket_target) "  <-- EXHAUSTED (fewer eligible than target)" else "";
        std.debug.print("  bucket {d}: eligible={d:>12}  selected={d:>10}{s}\n", .{ b, seen[b], got, short_flag });
    }
    std.debug.print("Total selected: {d} (requested {d})\n\n", .{ total_selected, n_total });

    std.debug.print("Decoding FENs...\n", .{});
    const out_file = try std.fs.cwd().createFile(out_path, .{ .truncate = true });
    defer out_file.close();

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(allocator);
    const writer = out_buf.writer(allocator);

    try writer.writeAll("fen,pos_hex,stored_score,result,ply,rule50,bucket\n");

    var fen_buf: [128]u8 = undefined;
    var hex_buf: [POS_SIZE * 2]u8 = undefined;

    for (0..N_LS_BUCKETS) |b| {
        const count = @min(seen[b], per_bucket_target);
        for (reservoirs[b][0..count]) |idx| {
            const off = recordOffset(chunks, prefix, idx);
            const rec = data[off..][0..RECORD_SIZE];
            const board = decodeCompressedPosition(rec[0..POS_SIZE]);
            const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
            const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
            const ply: u16 = pr & 0x3FFF;
            const result_u: u16 = pr >> 14;
            const rule50 = std.mem.readInt(u16, rec[RULE50_OFFSET..][0..2], .big);
            const score = unsignedToSigned(score_u);
            const result = unsignedToSigned(result_u);

            const fen = try writeFen(&fen_buf, &board, rule50, ply);
            _ = try std.fmt.bufPrint(&hex_buf, "{x}", .{rec[0..POS_SIZE]});
            try writer.print("{s},{s},{d},{d},{d},{d},{d}\n", .{ fen, hex_buf, score, result, ply, rule50, b });
        }
    }

    try out_file.writeAll(out_buf.items);
    std.debug.print("Done: wrote {d} samples to {s}\n", .{ total_selected, out_path });
}
