/// Position-level shuffle for Lambergar-generated .binpack files.
///
/// ASSUMPTION: every 34-byte record has numPlies == 0 (standalone position,
/// no move-chain), exactly as written by bin_to_binpack.zig. This lets us
/// shuffle at record granularity instead of chunk/game granularity.
/// The program validates this assumption and aborts if violated.
///
/// Build: zig build-exe shuffle_binpack_fast.zig -O ReleaseFast
/// Usage: ./shuffle_binpack_fast <in.binpack> <out.binpack> [threads]
const std = @import("std");

const RECORD_SIZE: usize = 34;
const HEADER_SIZE: usize = 8;
const NUMPLIES_OFFSET: usize = 32; // last 2 bytes of each record
const CHUNK_RECORDS: usize = 30_000; // ~1.02 MiB payload per output chunk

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
// Parallel validation: every record must have numPlies == 0
// ---------------------------------------------------------------------------

const ValidateCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    next_chunk: std.atomic.Value(usize),
    bad: std.atomic.Value(bool),
};

fn validateWorker(ctx: *ValidateCtx) void {
    while (true) {
        const i = ctx.next_chunk.fetchAdd(1, .monotonic);
        if (i >= ctx.chunks.len) return;
        const c = ctx.chunks[i];
        var r: u64 = 0;
        while (r < c.record_count) : (r += 1) {
            const off = c.payload_offset + r * RECORD_SIZE;
            const rec = ctx.data[off..][0..RECORD_SIZE];
            const num_plies = std.mem.readInt(u16, rec[NUMPLIES_OFFSET..][0..2], .big);
            if (num_plies != 0) {
                ctx.bad.store(true, .monotonic);
                return;
            }
        }
        if (ctx.bad.load(.monotonic)) return;
    }
}

fn validateAll(data: []const u8, chunks: []const ChunkInfo, threads: usize) !void {
    var ctx = ValidateCtx{
        .data = data,
        .chunks = chunks,
        .next_chunk = std.atomic.Value(usize).init(0),
        .bad = std.atomic.Value(bool).init(false),
    };
    var handles: std.ArrayList(std.Thread) = .empty;
    defer handles.deinit(std.heap.page_allocator);
    for (0..threads) |_| {
        try handles.append(std.heap.page_allocator, try std.Thread.spawn(.{}, validateWorker, .{&ctx}));
    }
    for (handles.items) |h| h.join();
    if (ctx.bad.load(.monotonic)) return error.ChainedRecordsFound;
}

// ---------------------------------------------------------------------------
// Fisher-Yates shuffle (sequential — fast enough, O(n))
// ---------------------------------------------------------------------------

fn shuffleIndices(indices: []u64, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var i: usize = indices.len;
    while (i > 1) {
        i -= 1;
        const j = rnd.uintLessThan(usize, i + 1);
        const tmp = indices[i];
        indices[i] = indices[j];
        indices[j] = tmp;
    }
}

// ---------------------------------------------------------------------------
// Output layout + parallel writer
// ---------------------------------------------------------------------------

const Job = struct {
    chunk_start: u64, // starting global record index for this chunk
    record_count: u64, // records in this chunk
    byte_offset: u64, // where to pwrite in the output file
};

const WriteCtx = struct {
    data: []const u8,
    chunks: []const ChunkInfo,
    prefix: []const u64,
    shuffled: []const u64,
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
            const global_record_idx = ctx.shuffled[job.chunk_start + m];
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
        std.debug.print("Usage: shuffle_binpack_fast <in.binpack> <out.binpack> [threads]\n", .{});
        return;
    }

    const in_path = args[1];
    const out_path = args[2];
    const threads: usize = if (args.len > 3)
        try std.fmt.parseInt(usize, args[3], 10)
    else
        try std.Thread.getCpuCount();

    if (std.fs.cwd().access(out_path, .{})) |_| {
        std.debug.print("Output path {s} already exists.\n", .{out_path});
        return;
    } else |_| {}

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

    std.debug.print("Validating (numPlies == 0 for all records)...\n", .{});
    try validateAll(data, chunks, threads);

    std.debug.print("Shuffling...\n", .{});
    const shuffled = try allocator.alloc(u64, total_records);
    for (shuffled, 0..) |*v, i| v.* = i;
    shuffleIndices(shuffled, @intCast(std.time.milliTimestamp()));

    std.debug.print("Writing output with {d} threads...\n", .{threads});

    var out_file = try std.fs.cwd().createFile(out_path, .{ .truncate = true });

    const num_chunks = (total_records + CHUNK_RECORDS - 1) / CHUNK_RECORDS;
    var jobs = try allocator.alloc(Job, num_chunks);
    var byte_off: u64 = 0;
    var k: u64 = 0;
    while (k < num_chunks) : (k += 1) {
        const start = k * CHUNK_RECORDS;
        const rec_count = @min(CHUNK_RECORDS, total_records - start);
        jobs[k] = .{
            .chunk_start = start,
            .record_count = rec_count,
            .byte_offset = byte_off,
        };
        byte_off += HEADER_SIZE + rec_count * RECORD_SIZE;
    }
    try out_file.setEndPos(byte_off);

    var ctx = WriteCtx{
        .data = data,
        .chunks = chunks,
        .prefix = prefix,
        .shuffled = shuffled,
        .jobs = jobs,
        .out_file = &out_file,
        .next_job = std.atomic.Value(usize).init(0),
        .done_records = std.atomic.Value(u64).init(0),
        .total_records = total_records,
    };

    var handles: std.ArrayList(std.Thread) = .empty;
    defer handles.deinit(allocator);
    for (0..threads) |_| {
        try handles.append(allocator, try std.Thread.spawn(.{}, writeWorker, .{&ctx}));
    }
    for (handles.items) |h| h.join();

    out_file.close();
    std.debug.print("Done.\n", .{});
}
