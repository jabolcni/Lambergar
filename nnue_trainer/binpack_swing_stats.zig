/// Diagnostic tool: sweeps thresholds for a LOCAL eval-swing filter over an
/// UNSHUFFLED Lambergar-generated .binpack file (per-game sequential order
/// must still be intact — run this before shuffle_binpack_fast.zig, not
/// after).
///
/// Signal detected: within the same game, position i's score confidently
/// favors the side to move (|score_i| > t), but by the very next SAVED
/// position in the same game (same-perspective-normalized via ply-parity)
/// the sign has flipped and is again confidently unfavorable (magnitude >
/// t). That sign flip is the signature of a local blunder/tactic that
/// invalidates position i's eval as a training target — as opposed to a
/// same-sign magnitude change, which is normal (evals sharpen as forced
/// sequences resolve) and NOT noise.
///
/// Game boundaries are detected purely from ply: within a game, ply is
/// strictly increasing across saved positions; a ply that does not increase
/// signals a new game started. Each chunk is scanned independently (its
/// first record has no predecessor for swing purposes) — this
/// underdetects by at most one pair per chunk boundary, negligible given
/// ~50K chunks vs ~1B+ records.
///
/// ASSUMPTION: every 34-byte record has numPlies == 0. Validated, aborts if
/// violated.
///
/// Build: zig build-exe binpack_swing_stats.zig -O ReleaseFast
/// Usage: ./binpack_swing_stats <in.binpack> [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const SCORE_OFFSET: usize = 26;
const PR_OFFSET: usize = 28;
const NUMPLIES_OFFSET: usize = 32;
const MAG_BUCKETS: usize = 32769; // |i16| domain, 0..32768 inclusive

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

fn unsignedToSigned(r_in: u16) i16 {
    var r: u16 = (r_in << 15) | (r_in >> 1);
    if (r & 0x8000 != 0) r ^= 0x7FFF;
    return @bitCast(r);
}

const Meta = struct {
    score: i16,
    ply: u16,
    num_plies: u16,
};

fn decodeMeta(rec: *const [RECORD_SIZE]u8) Meta {
    const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
    const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
    const ply: u16 = pr & 0x3FFF;
    const num_plies = std.mem.readInt(u16, rec[NUMPLIES_OFFSET..][0..2], .big);
    return .{
        .score = unsignedToSigned(score_u),
        .ply = ply,
        .num_plies = num_plies,
    };
}

const ThreadHist = struct {
    flip_min_mag: []u64, // symmetric: histogram of min(|score_i|, |normalized_next|) for sign-flip pairs
    flip_prev_mag: []u64, // asymmetric: histogram of |score_i| alone for sign-flip pairs (any magnitude on the next side)
};

const StatsCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    hists: []ThreadHist,
    next_chunk: std.atomic.Value(usize),
    bad: std.atomic.Value(bool),
    pairs_seen: std.atomic.Value(u64),
};

fn statsWorker(ctx: *StatsCtx, tid: usize) void {
    const h = ctx.hists[tid];
    var local_pairs: u64 = 0;
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) break;
        const c = ctx.chunks[i];
        var prev_ply: u16 = 0;
        var prev_score: i16 = 0;
        var have_prev = false;
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const meta = decodeMeta(rec);
            if (meta.num_plies != 0) {
                ctx.bad.store(true, .monotonic);
                return;
            }

            if (have_prev and meta.ply > prev_ply) {
                const diff = meta.ply - prev_ply;
                const flipped_perspective = (diff % 2) == 1;
                const normalized: i32 = if (flipped_perspective) -@as(i32, meta.score) else @as(i32, meta.score);
                const prev_i32: i32 = prev_score;
                local_pairs += 1;
                // sign flip: prev one way, normalized-next the other way (strict; a flip to
                // exactly 0 — a drawish outcome — does not count, same as the whole-game filter)
                if ((prev_i32 > 0 and normalized < 0) or (prev_i32 < 0 and normalized > 0)) {
                    const mag_prev: u32 = @intCast(@abs(prev_i32));
                    const mag_next: u32 = @intCast(@abs(normalized));
                    const min_mag: usize = @intCast(@min(mag_prev, mag_next));
                    h.flip_min_mag[min_mag] += 1;
                    h.flip_prev_mag[mag_prev] += 1;
                }
            }

            prev_ply = meta.ply;
            prev_score = meta.score;
            have_prev = true;
        }
        if (ctx.bad.load(.monotonic)) return;
    }
    _ = ctx.pairs_seen.fetchAdd(local_pairs, .monotonic);
}

const SWING_THRESHOLDS = [_]u32{ 50, 75, 100, 125, 150, 175, 200, 250, 300, 350, 400, 500, 600, 800 };

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.debug.print("Usage: binpack_swing_stats <in.binpack> [threads]\n", .{});
        return;
    }

    const in_path = args[1];
    const threads: usize = if (args.len > 2)
        try std.fmt.parseInt(usize, args[2], 10)
    else
        try std.Thread.getCpuCount();

    std.debug.print("Indexing...\n", .{});
    const in_file = try std.fs.cwd().openFile(in_path, .{});
    defer in_file.close();
    const file_size = try in_file.getEndPos();
    const data = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    defer std.posix.munmap(data);

    const chunks = try indexChunks(allocator, data);
    var total_records: u64 = 0;
    for (chunks) |c| total_records += c.record_count;
    std.debug.print("  {d} chunks, {d} records\n", .{ chunks.len, total_records });

    std.debug.print("Scanning with {d} threads...\n", .{threads});
    const hists = try allocator.alloc(ThreadHist, threads);
    for (hists) |*h| {
        h.flip_min_mag = try allocator.alloc(u64, MAG_BUCKETS);
        h.flip_prev_mag = try allocator.alloc(u64, MAG_BUCKETS);
        @memset(h.flip_min_mag, 0);
        @memset(h.flip_prev_mag, 0);
    }

    var ctx = StatsCtx{
        .data = data,
        .chunks = chunks,
        .hists = hists,
        .next_chunk = std.atomic.Value(usize).init(0),
        .bad = std.atomic.Value(bool).init(false),
        .pairs_seen = std.atomic.Value(u64).init(0),
    };

    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |tid| {
            try handles.append(allocator, try std.Thread.spawn(.{}, statsWorker, .{ &ctx, tid }));
        }
        for (handles.items) |h| h.join();
    }
    if (ctx.bad.load(.monotonic)) return error.ChainedRecordsFound;

    var flip_min_mag = try allocator.alloc(u64, MAG_BUCKETS);
    var flip_prev_mag = try allocator.alloc(u64, MAG_BUCKETS);
    @memset(flip_min_mag, 0);
    @memset(flip_prev_mag, 0);
    for (hists) |h| {
        for (0..MAG_BUCKETS) |m| {
            flip_min_mag[m] += h.flip_min_mag[m];
            flip_prev_mag[m] += h.flip_prev_mag[m];
        }
    }

    var cum_min = try allocator.alloc(u64, MAG_BUCKETS + 1);
    var cum_prev = try allocator.alloc(u64, MAG_BUCKETS + 1);
    cum_min[MAG_BUCKETS] = 0;
    cum_prev[MAG_BUCKETS] = 0;
    var idx: usize = MAG_BUCKETS;
    while (idx > 0) {
        idx -= 1;
        cum_min[idx] = cum_min[idx + 1] + flip_min_mag[idx];
        cum_prev[idx] = cum_prev[idx + 1] + flip_prev_mag[idx];
    }

    const pairs = ctx.pairs_seen.load(.monotonic);
    const total_f: f64 = @floatFromInt(total_records);

    std.debug.print("\nAdjacent same-game pairs examined: {d}\n", .{pairs});

    std.debug.print("\nSYMMETRIC: drop when BOTH sides of the flip exceed cp\n", .{});
    std.debug.print("{s:>8} {s:>14} {s:>8}\n", .{ "cp", "flagged", "pct" });
    for (SWING_THRESHOLDS) |t| {
        const flagged = cum_min[t + 1];
        const pct = 100.0 * @as(f64, @floatFromInt(flagged)) / total_f;
        std.debug.print("{d:>8} {d:>14} {d:>7.3}%\n", .{ t, flagged, pct });
    }

    std.debug.print("\nASYMMETRIC: drop when |score_i| alone exceeds cp and the next ply flips sign (any magnitude)\n", .{});
    std.debug.print("{s:>8} {s:>14} {s:>8}\n", .{ "cp", "flagged", "pct" });
    for (SWING_THRESHOLDS) |t| {
        const flagged = cum_prev[t + 1];
        const pct = 100.0 * @as(f64, @floatFromInt(flagged)) / total_f;
        std.debug.print("{d:>8} {d:>14} {d:>7.3}%\n", .{ t, flagged, pct });
    }
}
