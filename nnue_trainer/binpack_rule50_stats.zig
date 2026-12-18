/// Diagnostic: cross-tabulates eval/result disagreement rate against the
/// rule50 (halfmove clock) bucket, to check whether grindy/near-50-move-rule
/// positions are more often mislabeled than fresh ones — a failure mode
/// distinct from redundancy or source heterogeneity.
///
/// Build: zig build-exe binpack_rule50_stats.zig -O ReleaseFast
/// Usage: ./binpack_rule50_stats <in.binpack> [confident_cp=150] [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const SCORE_OFFSET: usize = 26;
const PR_OFFSET: usize = 28;
const RULE50_OFFSET: usize = 30;
const N_BUCKETS: usize = 41; // 0,1,2,...,39,40+ (per-value resolution for the low end)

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

fn bucketOf(rule50: u16) usize {
    return @min(rule50, N_BUCKETS - 1);
}

const ThreadHist = struct {
    total: [N_BUCKETS]u64 = [_]u64{0} ** N_BUCKETS,
    disagree: [N_BUCKETS]u64 = [_]u64{0} ** N_BUCKETS,
};

const Ctx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    hists: []ThreadHist,
    confident_cp: i16,
    next_chunk: std.atomic.Value(usize),
};

fn worker(ctx: *Ctx, tid: usize) void {
    const h = &ctx.hists[tid];
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
            const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
            const rule50 = std.mem.readInt(u16, rec[RULE50_OFFSET..][0..2], .big);
            const result_u: u16 = pr >> 14;
            const score = unsignedToSigned(score_u);
            const result = unsignedToSigned(result_u);

            const b = bucketOf(rule50);
            h.total[b] += 1;
            if ((score > ctx.confident_cp and result == -1) or (score < -ctx.confident_cp and result == 1)) {
                h.disagree[b] += 1;
            }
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
        std.debug.print("Usage: binpack_rule50_stats <in.binpack> [confident_cp=150] [threads]\n", .{});
        return;
    }

    const in_path = args[1];
    const confident_cp: i16 = if (args.len > 2) try std.fmt.parseInt(i16, args[2], 10) else 150;
    const threads: usize = if (args.len > 3)
        try std.fmt.parseInt(usize, args[3], 10)
    else
        try std.Thread.getCpuCount();

    const in_file = try std.fs.cwd().openFile(in_path, .{});
    defer in_file.close();
    const file_size = try in_file.getEndPos();
    const data = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    defer std.posix.munmap(data);

    const chunks = try indexChunks(allocator, data);
    const hists = try allocator.alloc(ThreadHist, threads);
    for (hists) |*h| h.* = .{};

    var ctx = Ctx{
        .data = data,
        .chunks = chunks,
        .hists = hists,
        .confident_cp = confident_cp,
        .next_chunk = std.atomic.Value(usize).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |tid| {
            try handles.append(allocator, try std.Thread.spawn(.{}, worker, .{ &ctx, tid }));
        }
        for (handles.items) |h| h.join();
    }

    var total: [N_BUCKETS]u64 = [_]u64{0} ** N_BUCKETS;
    var disagree: [N_BUCKETS]u64 = [_]u64{0} ** N_BUCKETS;
    for (hists) |h| {
        for (0..N_BUCKETS) |b| {
            total[b] += h.total[b];
            disagree[b] += h.disagree[b];
        }
    }

    std.debug.print("confident_cp={d}\n", .{confident_cp});
    std.debug.print("{s:>7} {s:>14} {s:>12} {s:>8}\n", .{ "rule50", "records", "disagree", "rate" });
    for (0..N_BUCKETS) |b| {
        if (total[b] == 0) continue;
        const rate = 100.0 * @as(f64, @floatFromInt(disagree[b])) / @as(f64, @floatFromInt(total[b]));
        if (b == N_BUCKETS - 1) {
            std.debug.print("{d:>6}+ {d:>14} {d:>12} {d:>7.3}%\n", .{ b, total[b], disagree[b], rate });
        } else {
            std.debug.print("{d:>7} {d:>14} {d:>12} {d:>7.3}%\n", .{ b, total[b], disagree[b], rate });
        }
    }
}
