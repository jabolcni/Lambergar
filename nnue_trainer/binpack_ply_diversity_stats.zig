/// Diagnostic: for each low ply value, reports how many total records exist
/// vs. how many DISTINCT positions (by 24-byte CompressedPosition hash)
/// exist. This directly measures the true diversity ceiling of the random-
/// opening generator at each depth — exact-duplicate dedup fixes the case
/// where the SAME position recurs millions of times, but it can't create
/// diversity that was never generated in the first place. If, say, ply=5
/// has 50M total records but only 3,000 distinct positions, that's a hard
/// structural ceiling no amount of per-record filtering can lift — it
/// would need a datagen-side fix (deeper/wider random opening selection).
///
/// Order-independent — works on shuffled or unshuffled, filtered or
/// unfiltered files alike.
///
/// Build: zig build-exe binpack_ply_diversity_stats.zig -O ReleaseFast
/// Usage: ./binpack_ply_diversity_stats <in.binpack> [ply_limit=60] [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const POS_SIZE: usize = 24;
const PR_OFFSET: usize = 28;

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

// Per-thread: one ArrayList(u64) per ply value (0..ply_limit), collected
// with a plain (non-atomic) allocator since each thread owns its own set.
const ThreadPly = struct {
    lists: []std.ArrayList(u64), // indexed by ply
    allocator: std.mem.Allocator,
};

fn scanWorker(ctx: *ScanCtxV2, tid: usize) void {
    const tp = &ctx.thread_ply[tid];
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
            const ply: u16 = pr & 0x3FFF;
            if (ply > ctx.ply_limit) continue;
            const h = std.hash.Wyhash.hash(0, rec[0..POS_SIZE]);
            tp.lists[ply].append(tp.allocator, h) catch @panic("OOM");
        }
    }
}

const ScanCtxV2 = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    ply_limit: u16,
    thread_ply: []ThreadPly,
    next_chunk: std.atomic.Value(usize),
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.debug.print("Usage: binpack_ply_diversity_stats <in.binpack> [ply_limit=60] [threads]\n", .{});
        return;
    }

    const in_path = args[1];
    const ply_limit: u16 = if (args.len > 2) try std.fmt.parseInt(u16, args[2], 10) else 60;
    const threads: usize = if (args.len > 3)
        try std.fmt.parseInt(usize, args[3], 10)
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
    std.debug.print("  {d} chunks, {d} records, ply_limit={d}\n", .{ chunks.len, total_records, ply_limit });

    std.debug.print("Scanning with {d} threads (collecting ply <= {d})...\n", .{ threads, ply_limit });
    const thread_ply = try allocator.alloc(ThreadPly, threads);
    for (thread_ply) |*tp| {
        tp.allocator = allocator;
        tp.lists = try allocator.alloc(std.ArrayList(u64), ply_limit + 1);
        for (tp.lists) |*l| l.* = .empty;
    }

    var ctx = ScanCtxV2{
        .data = data,
        .chunks = chunks,
        .ply_limit = ply_limit,
        .thread_ply = thread_ply,
        .next_chunk = std.atomic.Value(usize).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |tid| {
            try handles.append(allocator, try std.Thread.spawn(.{}, scanWorker, .{ &ctx, tid }));
        }
        for (handles.items) |h| h.join();
    }

    std.debug.print("\nMerging + counting distinct positions per ply...\n\n", .{});
    std.debug.print("{s:>5} {s:>14} {s:>14} {s:>10}\n", .{ "ply", "total_recs", "distinct_pos", "avg_dup" });

    var p: u16 = 0;
    while (p <= ply_limit) : (p += 1) {
        var merged: std.ArrayList(u64) = .empty;
        defer merged.deinit(allocator);
        for (thread_ply) |tp| {
            try merged.appendSlice(allocator, tp.lists[p].items);
        }
        const total_at_ply = merged.items.len;
        if (total_at_ply == 0) continue;
        std.mem.sortUnstable(u64, merged.items, {}, std.sort.asc(u64));
        var distinct: u64 = 0;
        var i: usize = 0;
        while (i < merged.items.len) {
            distinct += 1;
            var j = i + 1;
            while (j < merged.items.len and merged.items[j] == merged.items[i]) : (j += 1) {}
            i = j;
        }
        const avg_dup: f64 = @as(f64, @floatFromInt(total_at_ply)) / @as(f64, @floatFromInt(distinct));
        std.debug.print("{d:>5} {d:>14} {d:>14} {d:>9.1}x\n", .{ p, total_at_ply, distinct, avg_dup });
    }
}
