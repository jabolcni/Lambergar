/// Diagnostic tool: sweeps a range of thresholds for filter_binpack.zig's
/// two filters (eval/result disagreement, extreme score) from a SINGLE pass
/// over a Lambergar-generated .binpack file, so you can pick thresholds
/// without repeatedly re-running the (slow, write-heavy) filter itself.
/// Read-only; writes nothing.
///
/// ASSUMPTION: every 34-byte record has numPlies == 0, same as
/// filter_binpack.zig / shuffle_binpack_fast.zig. Validated, aborts if
/// violated.
///
/// Build: zig build-exe binpack_stats.zig -O ReleaseFast
/// Usage: ./binpack_stats <in.binpack> [threads]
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
    result: i16,
    num_plies: u16,
};

fn decodeMeta(rec: *const [RECORD_SIZE]u8) Meta {
    const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
    const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
    const result_u: u16 = pr >> 14;
    const num_plies = std.mem.readInt(u16, rec[NUMPLIES_OFFSET..][0..2], .big);
    return .{
        .score = unsignedToSigned(score_u),
        .result = unsignedToSigned(result_u),
        .num_plies = num_plies,
    };
}

const ThreadHist = struct {
    all_mag: []u64, // count of records with |score| == mag
    mismatch_mag: []u64, // subset where sign(score) strictly contradicts result
};

const StatsCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    hists: []ThreadHist,
    next_chunk: std.atomic.Value(usize),
    bad: std.atomic.Value(bool),
};

fn statsWorker(ctx: *StatsCtx, tid: usize) void {
    const h = ctx.hists[tid];
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const meta = decodeMeta(rec);
            if (meta.num_plies != 0) {
                ctx.bad.store(true, .monotonic);
                return;
            }
            const mag: usize = @abs(meta.score);
            h.all_mag[mag] += 1;
            const mismatch = (meta.score > 0 and meta.result == -1) or (meta.score < 0 and meta.result == 1);
            if (mismatch) h.mismatch_mag[mag] += 1;
        }
        if (ctx.bad.load(.monotonic)) return;
    }
}

const DISAGREE_THRESHOLDS = [_]u32{ 25, 50, 75, 100, 125, 150, 175, 200, 250, 300, 350, 400, 500, 600, 800, 1000 };
const EXTREME_THRESHOLDS = [_]u32{ 400, 500, 600, 700, 800, 900, 1000, 1100, 1200, 1500, 2000, 5000, 32768 };

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.debug.print("Usage: binpack_stats <in.binpack> [threads]\n", .{});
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
        h.all_mag = try allocator.alloc(u64, MAG_BUCKETS);
        h.mismatch_mag = try allocator.alloc(u64, MAG_BUCKETS);
        @memset(h.all_mag, 0);
        @memset(h.mismatch_mag, 0);
    }

    var ctx = StatsCtx{
        .data = data,
        .chunks = chunks,
        .hists = hists,
        .next_chunk = std.atomic.Value(usize).init(0),
        .bad = std.atomic.Value(bool).init(false),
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

    // Merge per-thread histograms
    var all_mag = try allocator.alloc(u64, MAG_BUCKETS);
    var mismatch_mag = try allocator.alloc(u64, MAG_BUCKETS);
    @memset(all_mag, 0);
    @memset(mismatch_mag, 0);
    for (hists) |h| {
        for (0..MAG_BUCKETS) |m| {
            all_mag[m] += h.all_mag[m];
            mismatch_mag[m] += h.mismatch_mag[m];
        }
    }

    // Suffix sums: cum_all[k] = count of records with mag >= k
    var cum_all = try allocator.alloc(u64, MAG_BUCKETS + 1);
    var cum_mismatch = try allocator.alloc(u64, MAG_BUCKETS + 1);
    cum_all[MAG_BUCKETS] = 0;
    cum_mismatch[MAG_BUCKETS] = 0;
    var idx: usize = MAG_BUCKETS;
    while (idx > 0) {
        idx -= 1;
        cum_all[idx] = cum_all[idx + 1] + all_mag[idx];
        cum_mismatch[idx] = cum_mismatch[idx + 1] + mismatch_mag[idx];
    }

    const total_f: f64 = @floatFromInt(total_records);

    std.debug.print("\nEval/result disagreement: drop when |score| > cp AND result sign contradicts score sign\n", .{});
    std.debug.print("{s:>8} {s:>14} {s:>8}\n", .{ "cp", "dropped", "pct" });
    for (DISAGREE_THRESHOLDS) |t| {
        const dropped = cum_mismatch[t + 1];
        const pct = 100.0 * @as(f64, @floatFromInt(dropped)) / total_f;
        std.debug.print("{d:>8} {d:>14} {d:>7.3}%\n", .{ t, dropped, pct });
    }

    std.debug.print("\nExtreme score (in isolation): drop when |score| > cp\n", .{});
    std.debug.print("{s:>8} {s:>14} {s:>8}\n", .{ "cp", "dropped", "pct" });
    for (EXTREME_THRESHOLDS) |t| {
        const dropped = cum_all[t + 1];
        const pct = 100.0 * @as(f64, @floatFromInt(dropped)) / total_f;
        std.debug.print("{d:>8} {d:>14} {d:>7.3}%\n", .{ t, dropped, pct });
    }
}
