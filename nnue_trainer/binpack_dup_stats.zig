/// Diagnostic: measures exact-duplicate position redundancy in a
/// Lambergar-generated .binpack file. "Position" identity is the 24-byte
/// CompressedPosition (board + turn + castling + ep encoded together, per
/// bin_to_binpack.zig's nibble scheme) — score, move, result, rule50, and
/// ply are ignored. Order-independent: works on shuffled or unshuffled
/// files alike.
///
/// Method: hash every position (Wyhash64), sort the hash array, then scan
/// for runs of equal hashes. At this scale (~1.6B items into a 64-bit
/// hash), the birthday-bound spurious-collision probability is ~7% for
/// AT MOST ONE incidental collision across the whole file — negligible
/// next to any real redundancy signal.
///
/// ASSUMPTION: every 34-byte record has numPlies == 0. Validated, aborts if
/// violated.
///
/// Build: zig build-exe binpack_dup_stats.zig -O ReleaseFast
/// Usage: ./binpack_dup_stats <in.binpack> [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const POS_SIZE: usize = 24;
const SCORE_OFFSET: usize = 26;
const PR_OFFSET: usize = 28;
const NUMPLIES_OFFSET: usize = 32;
const TOP_K: usize = 8;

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

const HashCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    prefix: []const u64,
    hashes: []u64,
    next_chunk: std.atomic.Value(usize),
    bad: std.atomic.Value(bool),
};

fn unsignedToSigned(r_in: u16) i16 {
    var r: u16 = (r_in << 15) | (r_in >> 1);
    if (r & 0x8000 != 0) r ^= 0x7FFF;
    return @bitCast(r);
}

const FindCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    targets: []const u64, // TOP_K hash values to locate
    found: []std.atomic.Value(u64), // 0 = not found yet, else global_idx+1
    next_chunk: std.atomic.Value(usize),
};

fn findWorker(ctx: *FindCtx) void {
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const pos_bytes = rec[0..POS_SIZE];
            const h = std.hash.Wyhash.hash(0, pos_bytes);
            for (ctx.targets, 0..) |t, ti| {
                if (t == h) {
                    _ = ctx.found[ti].cmpxchgStrong(0, off + 1, .monotonic, .monotonic);
                }
            }
        }
    }
}

fn hashWorker(ctx: *HashCtx) void {
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        const base = ctx.prefix[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const num_plies = std.mem.readInt(u16, rec[NUMPLIES_OFFSET..][0..2], .big);
            if (num_plies != 0) {
                ctx.bad.store(true, .monotonic);
                return;
            }
            const pos_bytes = rec[0..POS_SIZE];
            ctx.hashes[base + r] = std.hash.Wyhash.hash(0, pos_bytes);
        }
        if (ctx.bad.load(.monotonic)) return;
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 2) {
        std.debug.print("Usage: binpack_dup_stats <in.binpack> [threads]\n", .{});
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
    const prefix = try buildPrefix(allocator, chunks);
    const total_records = prefix[prefix.len - 1];
    std.debug.print("  {d} chunks, {d} records\n", .{ chunks.len, total_records });

    std.debug.print("Hashing positions with {d} threads ({d:.1} GB)...\n", .{ threads, @as(f64, @floatFromInt(total_records * 8)) / 1e9 });
    const hashes = try allocator.alloc(u64, total_records);

    var ctx = HashCtx{
        .data = data,
        .chunks = chunks,
        .prefix = prefix,
        .hashes = hashes,
        .next_chunk = std.atomic.Value(usize).init(0),
        .bad = std.atomic.Value(bool).init(false),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |_| {
            try handles.append(allocator, try std.Thread.spawn(.{}, hashWorker, .{&ctx}));
        }
        for (handles.items) |h| h.join();
    }
    if (ctx.bad.load(.monotonic)) return error.ChainedRecordsFound;

    std.debug.print("Sorting {d} hashes...\n", .{total_records});
    std.mem.sortUnstable(u64, hashes, {}, std.sort.asc(u64));

    std.debug.print("Scanning for duplicate runs...\n", .{});
    var unique_count: u64 = 0;
    var dup_excess: u64 = 0;
    // buckets: [1, 2, 3-5, 6-10, 11-50, 51-1000, 1000+] group counts
    var group_buckets = [_]u64{0} ** 7;
    var excess_buckets = [_]u64{0} ** 7;
    var max_run: u64 = 0;

    // top-K (run_len, hash) tracked via simple insertion — TOP_K is tiny
    var top_run = [_]u64{0} ** TOP_K;
    var top_hash = [_]u64{0} ** TOP_K;

    var i: usize = 0;
    while (i < hashes.len) {
        var j = i + 1;
        while (j < hashes.len and hashes[j] == hashes[i]) : (j += 1) {}
        const run_len: u64 = j - i;
        unique_count += 1;
        const excess = run_len - 1;
        dup_excess += excess;
        if (run_len > max_run) max_run = run_len;
        const bi: usize = if (run_len == 1) 0 else if (run_len <= 2) 1 else if (run_len <= 5) 2 else if (run_len <= 10) 3 else if (run_len <= 50) 4 else if (run_len <= 1000) 5 else 6;
        group_buckets[bi] += 1;
        excess_buckets[bi] += excess;

        if (run_len > top_run[TOP_K - 1]) {
            var pos: usize = TOP_K - 1;
            while (pos > 0 and run_len > top_run[pos - 1]) : (pos -= 1) {
                top_run[pos] = top_run[pos - 1];
                top_hash[pos] = top_hash[pos - 1];
            }
            top_run[pos] = run_len;
            top_hash[pos] = hashes[i];
        }

        i = j;
    }

    const total_f: f64 = @floatFromInt(total_records);
    std.debug.print("\nTotal records:        {d}\n", .{total_records});
    std.debug.print("Distinct positions:   {d}\n", .{unique_count});
    std.debug.print("Duplicate excess:     {d} ({d:.3}% of all records are a 2nd+ copy)\n", .{ dup_excess, 100.0 * @as(f64, @floatFromInt(dup_excess)) / total_f });
    std.debug.print("Largest identical-position group: {d}\n\n", .{max_run});

    const labels = [_][]const u8{ "1 (unique)", "2", "3-5", "6-10", "11-50", "51-1000", "1000+" };
    std.debug.print("{s:>12} {s:>14} {s:>14} {s:>8}\n", .{ "group size", "num groups", "excess recs", "pct" });
    for (labels, 0..) |label, k| {
        const pct = 100.0 * @as(f64, @floatFromInt(excess_buckets[k])) / total_f;
        std.debug.print("{s:>12} {d:>14} {d:>14} {d:>7.3}%\n", .{ label, group_buckets[k], excess_buckets[k], pct });
    }

    std.debug.print("\nLocating one example record per top-{d} duplicate group...\n", .{TOP_K});
    var found = try allocator.alloc(std.atomic.Value(u64), TOP_K);
    for (found) |*f| f.* = std.atomic.Value(u64).init(0);

    var fctx = FindCtx{
        .data = data,
        .chunks = chunks,
        .targets = &top_hash,
        .found = found,
        .next_chunk = std.atomic.Value(usize).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |_| {
            try handles.append(allocator, try std.Thread.spawn(.{}, findWorker, .{&fctx}));
        }
        for (handles.items) |h| h.join();
    }

    for (0..TOP_K) |k| {
        const off_plus1 = found[k].load(.monotonic);
        if (off_plus1 == 0) continue;
        const off = off_plus1 - 1;
        const rec = data[off..][0..RECORD_SIZE];
        const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
        const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
        const ply: u16 = pr & 0x3FFF;
        const result_u: u16 = pr >> 14;
        const score = unsignedToSigned(score_u);
        const result = unsignedToSigned(result_u);
        var hex_buf: [POS_SIZE * 2]u8 = undefined;
        _ = std.fmt.bufPrint(&hex_buf, "{x}", .{rec[0..POS_SIZE]}) catch unreachable;
        std.debug.print("  run={d:>10}  ply={d:<4} score={d:<6} result={d:<3}  pos_hex={s}\n", .{
            top_run[k], ply, score, result, hex_buf,
        });
    }
}
