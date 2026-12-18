/// Data-quality filter for Lambergar-generated .binpack files.
///
/// ASSUMPTION: every 34-byte record has numPlies == 0 (standalone position,
/// no move-chain), exactly as written by bin_to_binpack.zig /
/// shuffle_binpack_fast.zig. The program validates this and aborts if
/// violated.
///
/// Filters applied (score/result are both stored from the side-to-move
/// perspective at the time the position was saved):
///
///   1. Eval/result disagreement: drop a position when the search score
///      confidently favored one side (|score| > confident_cp) but the
///      *opposite* side went on to win the game. A draw does not count as
///      disagreement — only a full sign flip does, since that is the
///      signature of a downstream blunder invalidating the eval as a
///      training target.
///
///   2. Extreme-score safety net: drop a position when |score| > extreme_cp.
///      datagen.zig already caps |score| <= 1000 at generation time, so this
///      is normally a no-op; it only matters if older/differently-configured
///      data is mixed in.
///
///   3. Position dedup cap: cap how many times the exact same position
///      (24-byte CompressedPosition: board + turn + castling + ep) may
///      appear, keeping at most dedup_cap copies. Self-play from random
///      (bookless) starts still converges heavily onto a small number of
///      common very-early-ply positions — measured at ~9% exact-duplicate
///      records overall, with some single positions appearing millions of
///      times. Positions under the cap are left untouched, preserving
///      legitimate same-position/different-outcome WDL variety.
///
///      Grouping is done by partitioning all surviving records into 4096
///      buckets by the top bits of a 64-bit position hash, then sorting
///      each bucket independently (in parallel). This keeps every single
///      sort operation small (~hundreds of KB–tens of MB, never the full
///      ~1.6B-record array) — a full single sort over the entire array was
///      empirically unreliable at this scale on this machine (repeated,
///      unexplained severe swap thrashing during the sort despite ample
///      free RAM going in; isolated reproductions of a plain large sort,
///      and of a large sort with a single multi-million-element duplicate
///      run, both ran cleanly, so the bucketed design is a robustness
///      measure that sidesteps the issue rather than a confirmed root-cause
///      fix). Grouping trusts the 64-bit hash alone (no byte-equality
///      re-verification against the file) — the birthday-bound spurious-
///      collision probability is ~7% for AT MOST ONE incidental collision
///      across the whole ~1.6B-record file, negligible next to the
///      imprecision already inherent in the cp thresholds, and avoiding a
///      second full pass over the file here is itself part of what keeps
///      peak memory bounded.
///
///   4. Local eval-swing (asymmetric): drop a position when its score
///      confidently favors its mover (|score| > swing_cp) but the very
///      next SAVED position in the same game — converted into the same
///      perspective via ply-parity — has flipped to the other side
///      entirely, at ANY magnitude. This is the same "confidently wrong"
///      signature as filter 1, but checked against the next few plies
///      instead of the final game result, so it also catches blunders in
///      games that were eventually drawn/won/lost by other means. Unlike
///      filter 1, it does NOT require the other side to also be
///      confident — a symmetric version (requiring both sides confident)
///      was tried first and caught ~5x too little to be worth the extra
///      pipeline stage. REQUIRES per-game sequential order intact in the
///      input (run this BEFORE shuffle_binpack_fast.zig, not after) —
///      game boundaries are detected purely from ply resets, and each
///      chunk is scanned independently, underdetecting by at most one
///      pair per chunk boundary (negligible: ~50K chunks vs ~1B+ records).
///
/// Build: zig build-exe filter_binpack.zig -O ReleaseFast
/// Usage: ./filter_binpack <in.binpack> <out.binpack> [confident_cp=150] [extreme_cp=1000] [dedup_cap=5] [swing_cp=100] [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const POS_SIZE: usize = 24;
const SCORE_OFFSET: usize = 26;
const PR_OFFSET: usize = 28;
const NUMPLIES_OFFSET: usize = 32;
const CHUNK_RECORDS: usize = 30_000; // ~1.02 MiB payload per output chunk

const BUCKET_BITS = 12;
const BUCKET_COUNT: usize = 1 << BUCKET_BITS;
const BUCKET_SHIFT: u6 = 64 - BUCKET_BITS;

fn bucketOf(hash: u64) usize {
    return @intCast(hash >> BUCKET_SHIFT);
}

const ChunkInfo = struct {
    payload_offset: u64,
    record_count: u64,
};

// ---------------------------------------------------------------------------
// Indexing: walk chunk headers only (cheap, no payload reads)
// ---------------------------------------------------------------------------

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
    // binary search: largest c such that prefix[c] <= global_idx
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

// ---------------------------------------------------------------------------
// Score/result decode (zigzag, matches nnue_training_data_formats.h)
// ---------------------------------------------------------------------------

fn unsignedToSigned(r_in: u16) i16 {
    var r: u16 = (r_in << 15) | (r_in >> 1);
    if (r & 0x8000 != 0) r ^= 0x7FFF;
    return @bitCast(r);
}

const Meta = struct {
    score: i16, // centipawns, side-to-move perspective
    result: i16, // -1 loss / 0 draw / 1 win, side-to-move perspective
    ply: u16,
    num_plies: u16,
};

fn decodeMeta(rec: *const [RECORD_SIZE]u8) Meta {
    const score_u = std.mem.readInt(u16, rec[SCORE_OFFSET..][0..2], .big);
    const pr = std.mem.readInt(u16, rec[PR_OFFSET..][0..2], .big);
    const ply: u16 = pr & 0x3FFF;
    const result_u: u16 = pr >> 14;
    const num_plies = std.mem.readInt(u16, rec[NUMPLIES_OFFSET..][0..2], .big);
    return .{
        .score = unsignedToSigned(score_u),
        .result = unsignedToSigned(result_u),
        .ply = ply,
        .num_plies = num_plies,
    };
}

const DropReason = enum { none, extreme, disagree, swing };

fn classify(meta: Meta, confident_cp: i16, extreme_cp: u16) DropReason {
    const mag = @abs(meta.score); // u16, overflow-safe
    if (mag > extreme_cp) return .extreme;
    if (meta.score > confident_cp and meta.result == -1) return .disagree;
    if (meta.score < -confident_cp and meta.result == 1) return .disagree;
    return .none;
}

// ---------------------------------------------------------------------------
// Pass 1: per-record individual filters + position hash, in one scan.
// Also accumulates thread-local bucket counts (only for survivors) so a
// separate counting pass over the data isn't needed.
// ---------------------------------------------------------------------------

const Pass1Ctx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    prefix: []const u64,
    individual_keep: []bool,
    hashes: []u64,
    thread_bucket_counts: [][BUCKET_COUNT]u32,
    confident_cp: i16,
    extreme_cp: u16,
    swing_cp: i16,
    next_chunk: std.atomic.Value(usize),
    bad: std.atomic.Value(bool),
    dropped_extreme: std.atomic.Value(u64),
    dropped_disagree: std.atomic.Value(u64),
    dropped_swing: std.atomic.Value(u64),
};

const Pair = struct {
    hash: u64,
    idx: u32,
};

fn lessThanPair(_: void, lhs: Pair, rhs: Pair) bool {
    return lhs.hash < rhs.hash;
}

fn finalizeRecord(ctx: *Pass1Ctx, local_counts: *[BUCKET_COUNT]u32, gidx: u64, hash: u64, reason: DropReason) void {
    const keep = reason == .none;
    ctx.individual_keep[gidx] = keep;
    if (keep) local_counts[bucketOf(hash)] += 1;
    switch (reason) {
        .extreme => _ = ctx.dropped_extreme.fetchAdd(1, .monotonic),
        .disagree => _ = ctx.dropped_disagree.fetchAdd(1, .monotonic),
        .swing => _ = ctx.dropped_swing.fetchAdd(1, .monotonic),
        .none => {},
    }
}

fn pass1Worker(ctx: *Pass1Ctx, tid: usize) void {
    const local_counts = &ctx.thread_bucket_counts[tid];
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        const base = ctx.prefix[i];

        // A record's final fate (for the swing filter) depends on its
        // successor within the same game, so finalization is deferred by
        // one record — each record is committed (individual_keep set,
        // bucket counted) only once we've looked at what comes right
        // after it, or determined nothing does (game/chunk boundary).
        var have_prev = false;
        var prev_gidx: u64 = undefined;
        var prev_hash: u64 = undefined;
        var prev_score: i16 = undefined;
        var prev_ply: u16 = undefined;
        var prev_reason: DropReason = .none;

        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const meta = decodeMeta(rec);
            if (meta.num_plies != 0) {
                ctx.bad.store(true, .monotonic);
                return;
            }
            const gidx = base + r;
            const reason = classify(meta, ctx.confident_cp, ctx.extreme_cp);
            const h = std.hash.Wyhash.hash(0, rec[0..POS_SIZE]);
            ctx.hashes[gidx] = h;

            if (have_prev and meta.ply > prev_ply) {
                // Same game continues. Local eval-swing sign flip: prev
                // confidently favored its mover (|prev_score| > swing_cp)
                // but the next saved position, normalized into prev's
                // perspective via ply-parity, has flipped to the other
                // side entirely — the signature of a blunder/tactic that
                // invalidates prev's eval as a training target. Only
                // overrides when prev wasn't already being dropped for
                // another reason, so the reported counts don't overlap.
                const diff = meta.ply - prev_ply;
                const flipped_perspective = (diff % 2) == 1;
                const normalized: i32 = if (flipped_perspective) -@as(i32, meta.score) else @as(i32, meta.score);
                const prev_i32: i32 = prev_score;
                const swing_cp32: i32 = ctx.swing_cp;
                if (prev_reason == .none and
                    ((prev_i32 > swing_cp32 and normalized < 0) or
                        (prev_i32 < -swing_cp32 and normalized > 0)))
                {
                    prev_reason = .swing;
                }
            }

            if (have_prev) finalizeRecord(ctx, local_counts, prev_gidx, prev_hash, prev_reason);

            prev_gidx = gidx;
            prev_hash = h;
            prev_score = meta.score;
            prev_ply = meta.ply;
            prev_reason = reason;
            have_prev = true;
        }
        if (have_prev) finalizeRecord(ctx, local_counts, prev_gidx, prev_hash, prev_reason);
        if (ctx.bad.load(.monotonic)) return;
    }
}

// ---------------------------------------------------------------------------
// Scatter: place each surviving (hash, idx) pair into its bucket's slice of
// the pairs array, then sort each bucket independently.
// ---------------------------------------------------------------------------

const ScatterCtx = struct {
    total_records: u64,
    individual_keep: []const bool,
    hashes: []const u64,
    bucket_cursor: []std.atomic.Value(u64),
    pairs: []Pair,
    next_block: std.atomic.Value(u64),
};

const SCATTER_BLOCK: u64 = 1 << 16;

fn scatterWorker(ctx: *ScatterCtx) void {
    while (true) {
        const start = ctx.next_block.fetchAdd(SCATTER_BLOCK, .monotonic);
        if (start >= ctx.total_records) return;
        const end = @min(start + SCATTER_BLOCK, ctx.total_records);
        var gidx = start;
        while (gidx < end) : (gidx += 1) {
            if (!ctx.individual_keep[gidx]) continue;
            const h = ctx.hashes[gidx];
            const b = bucketOf(h);
            const slot = ctx.bucket_cursor[b].fetchAdd(1, .monotonic);
            ctx.pairs[slot] = .{ .hash = h, .idx = @intCast(gidx) };
        }
    }
}

const SortCtx = struct {
    pairs: []Pair,
    bucket_offset: []const u64, // BUCKET_COUNT + 1 entries
    next_bucket: std.atomic.Value(usize),
};

fn sortBucketsWorker(ctx: *SortCtx) void {
    while (true) {
        const b = ctx.next_bucket.fetchAdd(1, .monotonic);
        if (b >= BUCKET_COUNT) return;
        const start = ctx.bucket_offset[b];
        const end = ctx.bucket_offset[b + 1];
        if (end > start) {
            std.mem.sortUnstable(Pair, ctx.pairs[start..end], {}, lessThanPair);
        }
    }
}

fn readRssKb() u64 {
    const f = std.fs.openFileAbsolute("/proc/self/status", .{}) catch return 0;
    defer f.close();
    var buf: [8192]u8 = undefined;
    const n = f.readAll(&buf) catch return 0;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:")) {
            var num_it = std.mem.tokenizeAny(u8, line["VmRSS:".len..], " \t");
            if (num_it.next()) |tok| return std.fmt.parseInt(u64, tok, 10) catch 0;
        }
    }
    return 0;
}

// After munmap, wait for RSS to actually reflect that before starting a
// memory-heavy phase — reclaim of a huge multi-threaded-touched mapping
// isn't guaranteed instantaneous, and racing it caused real thrashing.
fn waitForRssDrop(expected_bytes: u64) void {
    const threshold_kb = (expected_bytes / 1024) + (expected_bytes / 1024 / 4);
    var attempt: usize = 0;
    while (attempt < 50) : (attempt += 1) {
        const rss = readRssKb();
        if (rss <= threshold_kb) {
            std.debug.print("  RSS settled at {d} MB\n", .{rss / 1024});
            return;
        }
        std.Thread.sleep(200 * std.time.ns_per_ms);
    }
    std.debug.print("  WARNING: RSS did not settle after 10s, proceeding anyway\n", .{});
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    if (args.len < 3) {
        std.debug.print("Usage: filter_binpack <in.binpack> <out.binpack> [confident_cp=150] [extreme_cp=1000] [dedup_cap=5] [swing_cp=100] [threads]\n", .{});
        std.debug.print("  NOTE: swing_cp requires per-game sequential order intact (run BEFORE shuffle_binpack_fast).\n", .{});
        return;
    }

    const in_path = args[1];
    const out_path = args[2];
    const confident_cp: i16 = if (args.len > 3) try std.fmt.parseInt(i16, args[3], 10) else 150;
    const extreme_cp: u16 = if (args.len > 4) try std.fmt.parseInt(u16, args[4], 10) else 1000;
    const dedup_cap: u32 = if (args.len > 5) try std.fmt.parseInt(u32, args[5], 10) else 5;
    const swing_cp: i16 = if (args.len > 6) try std.fmt.parseInt(i16, args[6], 10) else 100;
    const threads: usize = if (args.len > 7)
        try std.fmt.parseInt(usize, args[7], 10)
    else
        try std.Thread.getCpuCount();

    if (std.fs.cwd().access(out_path, .{})) |_| {
        std.debug.print("Output path {s} already exists.\n", .{out_path});
        return;
    } else |_| {}

    std.debug.print("confident_cp={d}  extreme_cp={d}  dedup_cap={d}  swing_cp={d}  threads={d}\n", .{ confident_cp, extreme_cp, dedup_cap, swing_cp, threads });

    std.debug.print("Indexing...\n", .{});
    const in_file = try std.fs.cwd().openFile(in_path, .{});
    defer in_file.close();
    const file_size = try in_file.getEndPos();
    const data = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    std.posix.madvise(data.ptr, data.len, std.posix.MADV.SEQUENTIAL) catch {};

    const chunks = try indexChunks(allocator, data);
    const prefix = try buildPrefix(allocator, chunks);
    const total_records = prefix[prefix.len - 1];
    std.debug.print("  {d} chunks, {d} records\n", .{ chunks.len, total_records });
    if (total_records >= (1 << 32)) return error.TooManyRecordsForU32Index;

    std.debug.print("Pass 1: per-record filters + hashing ({d:.1} GB)...\n", .{@as(f64, @floatFromInt(total_records * 9)) / 1e9});
    const individual_keep = try allocator.alloc(bool, total_records);
    const hashes = try allocator.alloc(u64, total_records);
    const thread_bucket_counts = try allocator.alloc([BUCKET_COUNT]u32, threads);
    for (thread_bucket_counts) |*tc| @memset(tc, 0);

    var p1 = Pass1Ctx{
        .data = data,
        .chunks = chunks,
        .prefix = prefix,
        .individual_keep = individual_keep,
        .hashes = hashes,
        .thread_bucket_counts = thread_bucket_counts,
        .confident_cp = confident_cp,
        .extreme_cp = extreme_cp,
        .swing_cp = swing_cp,
        .next_chunk = std.atomic.Value(usize).init(0),
        .bad = std.atomic.Value(bool).init(false),
        .dropped_extreme = std.atomic.Value(u64).init(0),
        .dropped_disagree = std.atomic.Value(u64).init(0),
        .dropped_swing = std.atomic.Value(u64).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(std.heap.page_allocator);
        for (0..threads) |tid| {
            try handles.append(std.heap.page_allocator, try std.Thread.spawn(.{}, pass1Worker, .{ &p1, tid }));
        }
        for (handles.items) |h| h.join();
    }
    if (p1.bad.load(.monotonic)) return error.ChainedRecordsFound;

    const dropped_extreme = p1.dropped_extreme.load(.monotonic);
    const dropped_disagree = p1.dropped_disagree.load(.monotonic);
    const dropped_swing = p1.dropped_swing.load(.monotonic);
    const survivor_count = total_records - dropped_extreme - dropped_disagree - dropped_swing;
    std.debug.print("  individual filters: extreme={d} disagree={d} swing={d}  survivors={d}\n", .{ dropped_extreme, dropped_disagree, dropped_swing, survivor_count });

    // Pass 1 is done with the input file's pages. Fully unmap before the
    // scatter+sort phase (bucketing, scattering, and per-bucket sorting
    // never touch the file at all) so the ~55GB mapping isn't resident
    // alongside hashes+pairs. Re-mmap fresh afterward for the grouping
    // verification and final write, which only need it again.
    std.posix.munmap(data);
    waitForRssDrop(total_records * 9);

    std.debug.print("Pass 2: bucketing {d} survivors into {d} buckets...\n", .{ survivor_count, BUCKET_COUNT });
    var bucket_count: [BUCKET_COUNT]u64 = [_]u64{0} ** BUCKET_COUNT;
    for (thread_bucket_counts) |tc| {
        for (0..BUCKET_COUNT) |b| bucket_count[b] += tc[b];
    }
    allocator.free(thread_bucket_counts);

    var bucket_offset: [BUCKET_COUNT + 1]u64 = undefined;
    bucket_offset[0] = 0;
    for (0..BUCKET_COUNT) |b| bucket_offset[b + 1] = bucket_offset[b] + bucket_count[b];
    std.debug.assert(bucket_offset[BUCKET_COUNT] == survivor_count);

    const bucket_cursor = try allocator.alloc(std.atomic.Value(u64), BUCKET_COUNT);
    for (bucket_cursor, 0..) |*bc, b| bc.* = std.atomic.Value(u64).init(bucket_offset[b]);

    const pairs = try allocator.alloc(Pair, survivor_count);
    var sctx = ScatterCtx{
        .total_records = total_records,
        .individual_keep = individual_keep,
        .hashes = hashes,
        .bucket_cursor = bucket_cursor,
        .pairs = pairs,
        .next_block = std.atomic.Value(u64).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(std.heap.page_allocator);
        for (0..threads) |_| {
            try handles.append(std.heap.page_allocator, try std.Thread.spawn(.{}, scatterWorker, .{&sctx}));
        }
        for (handles.items) |h| h.join();
    }
    allocator.free(hashes);
    allocator.free(bucket_cursor);

    std.debug.print("Pass 2: sorting {d} buckets in parallel...\n", .{BUCKET_COUNT});
    var srtctx = SortCtx{
        .pairs = pairs,
        .bucket_offset = &bucket_offset,
        .next_bucket = std.atomic.Value(usize).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(std.heap.page_allocator);
        for (0..threads) |_| {
            try handles.append(std.heap.page_allocator, try std.Thread.spawn(.{}, sortBucketsWorker, .{&srtctx}));
        }
        for (handles.items) |h| h.join();
    }

    // No file access needed for grouping: pairs is already sorted by hash,
    // so equal-hash runs are already contiguous groups. We trust the
    // 64-bit hash alone here (no byte-verification) — birthday-bound
    // spurious-collision probability is ~7% for AT MOST ONE incidental
    // collision across the whole ~1.6B-record file, negligible next to
    // the imprecision already inherent in the cp thresholds. This also
    // avoids re-touching most of the 55GB file while `pairs` (~26GB) is
    // still resident, which is what caused the previous thrashing here.
    std.debug.print("Pass 2: grouping + capping duplicates...\n", .{});
    const dedup_keep = try allocator.alloc(bool, total_records);
    @memset(dedup_keep, false);

    var dropped_dedup: u64 = 0;
    var max_group: u64 = 0;

    var i: usize = 0;
    while (i < pairs.len) {
        var j = i + 1;
        while (j < pairs.len and pairs[j].hash == pairs[i].hash) : (j += 1) {}
        // [i, j) is one group. Bucketing guarantees a group can never span
        // two buckets, since it's keyed off the same hash.
        const run_len = j - i;
        if (run_len > max_group) max_group = run_len;
        var k = i;
        while (k < j) : (k += 1) {
            if (k - i < dedup_cap) {
                dedup_keep[pairs[k].idx] = true;
            } else {
                dropped_dedup += 1;
            }
        }
        i = j;
    }

    std.debug.print("  dedup dropped: {d}  largest true-duplicate group: {d}\n", .{ dropped_dedup, max_group });
    allocator.free(pairs);

    std.debug.print("Compacting final index...\n", .{});
    var kept_count: u64 = 0;
    for (0..total_records) |idx| {
        if (individual_keep[idx] and dedup_keep[idx]) kept_count += 1;
    }
    const kept = try allocator.alloc(u32, kept_count);
    {
        var w: u64 = 0;
        for (0..total_records) |idx| {
            if (individual_keep[idx] and dedup_keep[idx]) {
                kept[w] = @intCast(idx);
                w += 1;
            }
        }
    }
    std.debug.print("  kept {d} / {d} ({d:.3}%)\n", .{ kept_count, total_records, 100.0 * @as(f64, @floatFromInt(kept_count)) / @as(f64, @floatFromInt(total_records)) });

    // Done with these — free before re-mmapping so the write pass (which
    // touches nearly the whole file again, one record at a time) has
    // maximum headroom instead of competing with them.
    allocator.free(individual_keep);
    allocator.free(dedup_keep);

    const data2 = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    defer std.posix.munmap(data2);

    std.debug.print("Writing output with {d} threads...\n", .{threads});
    var out_file = try std.fs.cwd().createFile(out_path, .{ .truncate = true });

    const num_chunks = (kept_count + CHUNK_RECORDS - 1) / CHUNK_RECORDS;
    var jobs = try allocator.alloc(Job, num_chunks);
    var byte_off: u64 = 0;
    var k: u64 = 0;
    while (k < num_chunks) : (k += 1) {
        const start = k * CHUNK_RECORDS;
        const rec_count = @min(CHUNK_RECORDS, kept_count - start);
        jobs[k] = .{
            .kept_start = start,
            .record_count = rec_count,
            .byte_offset = byte_off,
        };
        byte_off += HEADER_SIZE + rec_count * RECORD_SIZE;
    }
    try out_file.setEndPos(byte_off);

    var wctx = WriteCtx{
        .data = data2,
        .chunks = chunks,
        .prefix = prefix,
        .kept = kept,
        .jobs = jobs,
        .out_file = &out_file,
        .next_job = std.atomic.Value(usize).init(0),
        .done_records = std.atomic.Value(u64).init(0),
        .total_records = kept_count,
    };

    var handles: std.ArrayList(std.Thread) = .empty;
    defer handles.deinit(allocator);
    for (0..threads) |_| {
        try handles.append(allocator, try std.Thread.spawn(.{}, writeWorker, .{&wctx}));
    }
    for (handles.items) |h| h.join();

    out_file.close();
    std.debug.print("Done.\n", .{});
}

// ---------------------------------------------------------------------------
// Output layout + parallel writer (order-preserving)
// ---------------------------------------------------------------------------

const Job = struct {
    kept_start: u64,
    record_count: u64,
    byte_offset: u64,
};

const WriteCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    prefix: []const u64,
    kept: []const u32,
    jobs: []const Job,
    out_file: *std.fs.File,
    next_job: std.atomic.Value(usize),
    done_records: std.atomic.Value(u64),
    total_records: u64,
};

fn writeWorker(ctx: *WriteCtx) !void {
    var buf = try std.heap.page_allocator.alloc(u8, HEADER_SIZE + CHUNK_RECORDS * RECORD_SIZE);
    defer std.heap.page_allocator.free(buf);

    while (true) {
        const ji = ctx.next_job.fetchAdd(1, .monotonic);
        if (ji >= ctx.jobs.len) return;
        const job = ctx.jobs[ji];

        const payload_len = job.record_count * RECORD_SIZE;
        std.mem.copyForwards(u8, buf[0..4], "BINP");
        std.mem.writeInt(u32, buf[4..8], @intCast(payload_len), .little);

        var m: u64 = 0;
        while (m < job.record_count) : (m += 1) {
            const global_record_idx: u64 = ctx.kept[job.kept_start + m];
            const src_off = recordOffset(ctx.chunks, ctx.prefix, global_record_idx);
            const src = ctx.data[src_off..][0..RECORD_SIZE];
            const dst = buf[HEADER_SIZE + m * RECORD_SIZE ..][0..RECORD_SIZE];
            @memcpy(dst, src);
        }

        try ctx.out_file.pwriteAll(buf[0 .. HEADER_SIZE + payload_len], job.byte_offset);

        const done = ctx.done_records.fetchAdd(job.record_count, .monotonic) + job.record_count;
        if (done % 5_000_000 < job.record_count) {
            std.debug.print("  wrote {d} / {d} records\n", .{ done, ctx.total_records });
        }
    }
}
