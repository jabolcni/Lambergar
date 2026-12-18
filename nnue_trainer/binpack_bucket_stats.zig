/// Diagnostic: reports the output-layer-stack bucket distribution of a
/// Lambergar-generated .binpack file, matching src/nnue.zig's
/// get_layer_stack_bucket exactly: bucket = min((piece_count - 1) / 4, 7),
/// where piece_count is the popcount of the occupied-squares bitboard
/// (first 8 bytes of the 24-byte CompressedPosition, kings included).
/// Read-only.
///
/// Build: zig build-exe binpack_bucket_stats.zig -O ReleaseFast
/// Usage: ./binpack_bucket_stats <in.binpack> [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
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

fn bucketOf(piece_count: u32) usize {
    if (piece_count == 0) return 0;
    return @min((piece_count - 1) / 4, N_LS_BUCKETS - 1);
}

const StatsCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    bucket_hist: [][N_LS_BUCKETS]u64, // per-thread
    piece_hist: [][33]u64, // per-thread, exact piece_count 0..32
    next_chunk: std.atomic.Value(usize),
};

fn statsWorker(ctx: *StatsCtx, tid: usize) void {
    const bh = &ctx.bucket_hist[tid];
    const ph = &ctx.piece_hist[tid];
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const occupied = std.mem.readInt(u64, rec[0..8], .big);
            const piece_count: u32 = @popCount(occupied);
            ph[@min(piece_count, 32)] += 1;
            bh[bucketOf(piece_count)] += 1;
        }
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.debug.print("Usage: binpack_bucket_stats <in.binpack> [threads]\n", .{});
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
    const bucket_hist = try allocator.alloc([N_LS_BUCKETS]u64, threads);
    const piece_hist = try allocator.alloc([33]u64, threads);
    for (bucket_hist) |*h| @memset(h, 0);
    for (piece_hist) |*h| @memset(h, 0);

    var ctx = StatsCtx{
        .data = data,
        .chunks = chunks,
        .bucket_hist = bucket_hist,
        .piece_hist = piece_hist,
        .next_chunk = std.atomic.Value(usize).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |tid| {
            try handles.append(allocator, try std.Thread.spawn(.{}, statsWorker, .{ &ctx, tid }));
        }
        for (handles.items) |h| h.join();
    }

    var bucket_total: [N_LS_BUCKETS]u64 = [_]u64{0} ** N_LS_BUCKETS;
    var piece_total: [33]u64 = [_]u64{0} ** 33;
    for (bucket_hist) |h| for (0..N_LS_BUCKETS) |b| {
        bucket_total[b] += h[b];
    };
    for (piece_hist) |h| for (0..33) |p| {
        piece_total[p] += h[p];
    };

    const total_f: f64 = @floatFromInt(total_records);
    std.debug.print("\nLayer-stack bucket distribution (bucket = min((piece_count-1)/4, 7)):\n", .{});
    std.debug.print("{s:>7} {s:>12} {s:>14} {s:>8}\n", .{ "bucket", "piece_range", "records", "pct" });
    for (0..N_LS_BUCKETS) |b| {
        const lo = b * 4 + 1;
        const hi = if (b == N_LS_BUCKETS - 1) @as(usize, 32) else (b + 1) * 4;
        const pct = 100.0 * @as(f64, @floatFromInt(bucket_total[b])) / total_f;
        std.debug.print("{d:>7} {d:>5}-{d:<6} {d:>14} {d:>7.3}%\n", .{ b, lo, hi, bucket_total[b], pct });
    }

    std.debug.print("\nExact piece-count distribution:\n", .{});
    std.debug.print("{s:>6} {s:>14} {s:>8}\n", .{ "pieces", "records", "pct" });
    for (0..33) |p| {
        if (piece_total[p] == 0) continue;
        const pct = 100.0 * @as(f64, @floatFromInt(piece_total[p])) / total_f;
        std.debug.print("{d:>6} {d:>14} {d:>7.3}%\n", .{ p, piece_total[p], pct });
    }
}
