const std = @import("std");
const builtin = @import("builtin");
const position = @import("position.zig");
const search = @import("search.zig");
const uci = @import("uci.zig");

const Move = position.Move;

const MATE_VALUE = search.MATE_VALUE;
const MAX_PLY = search.MAX_PLY;

const MB: u64 = 1 << 20;

pub const perftEntry = packed struct {
    hash_key: u64,
    nodes: u60,
    depth: u4,

    pub fn new(k: u64, d: u4, c: u64) perftEntry {
        return perftEntry{
            .hash_key = k,
            .nodes = c,
            .depth = d,
        };
    }
};

pub const Bound = enum(u2) {
    BOUND_NONE = 0,
    BOUND_EXACT = 1,
    BOUND_UPPER = 2,
    BOUND_LOWER = 3,
};

// 16 bytes: 4(hash tag, u32) + 4(score) + 2(move) + 1(depth) + 1(flags) +
// 2(raw_eval) + 2(version) = 16. With BUCKET_SIZE=4: 4x16=64 bytes
// per bucket = exactly 1 cache line. hash_key stores only the low 32 bits of
// the position's 64-bit Zobrist hash
pub const scoreEntry = struct {
    hash_key: u32,
    score: i32,
    move: Move,
    depth: i8,
    // Packed flags: [7]=valid, [6:5]=bound(2), [4:0]=age(5).
    // valid=1 iff bound != BOUND_NONE (set by pack_flags, checked atomically in fetch).
    flags: u8,
    // Cached raw (pre correction-history, pre adjust_eval) NNUE output for this
    // exact position, so a TT hit can skip the NNUE forward pass. NO_EVAL if
    // absent (e.g. TB-probe stores, or stores made while UseNNUE was off).
    raw_eval: i16,
    // Even: stable; odd: a writer owns the slot. Saturates instead of wrapping
    // after 32767 writes, so a paused reader cannot observe the same version
    // around a complete cycle of writes.
    version: u16 = 0,

    pub const NO_EVAL: i16 = std.math.minInt(i16);

    pub fn new(k: u64, m: Move, s: i32, b: Bound, d: i8, a: u8, raw_eval: ?i32) scoreEntry {
        return scoreEntry{
            .hash_key = @truncate(k),
            .score = s,
            .move = m,
            .depth = d,
            .flags = pack_flags(b, a),
            .raw_eval = pack_eval(raw_eval),
            .version = 0,
        };
    }

    pub fn pack_flags(b: Bound, a: u8) u8 {
        const v: u8 = if (b == Bound.BOUND_NONE) 0 else 1;
        return (v << 7) | (@as(u8, @intFromEnum(b)) << 5) | (a & 0x1F);
    }

    pub fn unpack_valid(f: u8) bool {
        return (f >> 7) != 0;
    }

    pub fn unpack_bound(f: u8) Bound {
        return @as(Bound, @enumFromInt((f >> 5) & 3));
    }

    pub fn unpack_age(f: u8) u8 {
        return f & 0x1F;
    }

    pub fn pack_eval(raw_eval: ?i32) i16 {
        const v = raw_eval orelse return NO_EVAL;
        return @intCast(std.math.clamp(v, @as(i32, NO_EVAL) + 1, @as(i32, std.math.maxInt(i16))));
    }

    pub fn unpack_eval(e: i16) ?i32 {
        return if (e == NO_EVAL) null else @as(i32, e);
    }

    comptime {
        std.debug.assert(@sizeOf(scoreEntry) == 16);
    }
};

pub const BUCKET_SIZE = 4; // 4×16 = 64 bytes per bucket = exactly one cache line

comptime {
    std.debug.assert(@sizeOf([BUCKET_SIZE]scoreEntry) == 64);
}

// Windows large pages require SeLockMemoryPrivilege. The optional UCI setting
// tries them for the TT and falls back to the ordinary allocator on failure.
pub var tt_allocator = std.heap.smp_allocator;

extern fn lambergar_try_alloc_large_pages(bytes: usize) ?*anyopaque;
extern fn lambergar_free_large_pages(memory: *anyopaque) void;

fn hugepage_alloc(comptime T: type, n: usize) ![]T {
    if (comptime builtin.os.tag != .linux) {
        return try tt_allocator.alloc(T, n);
    }
    const len = n * @sizeOf(T);
    const mem = try std.posix.mmap(
        null,
        len,
        std.posix.PROT.READ | std.posix.PROT.WRITE,
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    std.posix.madvise(mem.ptr, mem.len, std.posix.MADV.HUGEPAGE) catch {};
    return @as([*]T, @ptrCast(@alignCast(mem.ptr)))[0..n];
}

fn hugepage_free(slice: anytype) void {
    if (comptime builtin.os.tag != .linux) {
        tt_allocator.free(slice);
        return;
    }
    const bytes = std.mem.sliceAsBytes(slice);
    if (bytes.len == 0) return; // matches allocator.free()'s safe no-op on an empty/undefined slice
    std.posix.munmap(@alignCast(bytes));
}

pub const TranspositionTable = struct {
    ttArray: [][BUCKET_SIZE]scoreEntry, // Array of buckets, each holding BUCKET_SIZE entries
    size: u64, // Number of buckets
    age: u8,
    windows_large_pages_requested: bool = false,
    windows_large_pages_active: bool = false,

    fn free_memory(self: *TranspositionTable) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.windows_large_pages_active) {
                lambergar_free_large_pages(@ptrCast(self.ttArray.ptr));
                self.windows_large_pages_active = false;
                return;
            }
        }
        hugepage_free(self.ttArray);
    }

    fn begin_write(version: *u16) ?u16 {
        while (true) {
            const seq = @atomicLoad(u16, version, .monotonic);
            if (seq & 1 != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            if (seq == 65534) return null;
            if (@cmpxchgWeak(u16, version, seq, seq + 1, .acquire, .monotonic) == null) return seq;
        }
    }

    fn write_payload(dst: *scoreEntry, entry: scoreEntry, write_move: bool) void {
        @atomicStore(u8, &dst.flags, 0, .monotonic);
        if (write_move) @atomicStore(u16, @as(*u16, @ptrCast(&dst.move)), @bitCast(entry.move), .monotonic);
        @atomicStore(u32, &dst.hash_key, entry.hash_key, .monotonic);
        @atomicStore(i32, &dst.score, entry.score, .monotonic);
        @atomicStore(i8, &dst.depth, entry.depth, .monotonic);
        @atomicStore(i16, &dst.raw_eval, entry.raw_eval, .monotonic);
        @atomicStore(u8, &dst.flags, entry.flags, .release);
    }

    fn read_payload(src: *scoreEntry, flags: u8) scoreEntry {
        return .{
            .hash_key = @atomicLoad(u32, &src.hash_key, .monotonic),
            .score = @atomicLoad(i32, &src.score, .monotonic),
            .move = @bitCast(@atomicLoad(u16, @as(*u16, @ptrCast(&src.move)), .monotonic)),
            .depth = @atomicLoad(i8, &src.depth, .monotonic),
            .flags = flags,
            .raw_eval = @atomicLoad(i16, &src.raw_eval, .monotonic),
            .version = 0,
        };
    }

    fn finish_payload_reads(self: *TranspositionTable) void {
        // Zig 0.15 has no atomic fence builtin. x86 preserves load order, so a
        // compiler barrier suffices; ARM needs a hardware load barrier too.
        if (comptime builtin.cpu.arch == .x86 or builtin.cpu.arch == .x86_64) {
            asm volatile ("" ::: .{ .memory = true });
        } else if (comptime builtin.cpu.arch == .aarch64) {
            asm volatile ("dmb ishld" ::: .{ .memory = true });
        } else {
            _ = @atomicRmw(u8, &self.age, .Or, 0, .acq_rel);
        }
    }

    pub fn init(self: *TranspositionTable, size_mb: u64) !void {
        self.free_memory();
        self.ttArray = &.{};
        const total_entries = size_mb * MB / @sizeOf(scoreEntry);
        var size = total_entries / BUCKET_SIZE; // Number of buckets
        if (size == 0) size = 1;
        if (uci.debug) {
            std.debug.print("Hash size in buckets: {}\n", .{size});
            std.debug.print("Total entries: {}\n", .{size * BUCKET_SIZE});
            std.debug.print("Hash size in MB: {}\n", .{size * BUCKET_SIZE * @sizeOf(scoreEntry) / MB});
        }
        if (comptime builtin.os.tag == .windows) {
            if (self.windows_large_pages_requested) {
                if (lambergar_try_alloc_large_pages(size * @sizeOf([BUCKET_SIZE]scoreEntry))) |memory| {
                    self.ttArray = @as([*][BUCKET_SIZE]scoreEntry, @ptrCast(@alignCast(memory)))[0..size];
                    self.windows_large_pages_active = true;
                }
            }
        }
        if (!self.windows_large_pages_active) {
            self.ttArray = try hugepage_alloc([BUCKET_SIZE]scoreEntry, size);
        }
        self.size = size;
        self.age = 0;
        self.clear();
    }

    fn zero_fill_fast(bytes: []u8) void {
        if (comptime builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) {
            const V = @Vector(32, u8);
            const zero: V = @splat(0);
            var i: usize = 0;
            const len = bytes.len;
            while (i < len and (@intFromPtr(bytes.ptr) + i) % 32 != 0) : (i += 1) bytes[i] = 0;
            while (i + 32 <= len) : (i += 32) {
                const ptr: *V = @ptrCast(@alignCast(bytes.ptr + i));
                asm volatile ("vmovntdq %[val], (%[dst])"
                    :
                    : [val] "x" (zero),
                      [dst] "r" (ptr),
                    : .{ .memory = true });
            }
            while (i < len) : (i += 1) bytes[i] = 0;
            asm volatile ("sfence" ::: .{ .memory = true });
        } else {
            @memset(bytes, 0);
        }
    }

    pub fn clear(self: *TranspositionTable) void {
        zero_fill_fast(std.mem.sliceAsBytes(self.ttArray));
        self.age = 0;
    }

    pub fn index(self: *TranspositionTable, hash: u64) u64 {
        return @as(u64, @truncate((@as(u128, hash) * @as(u128, self.size)) >> 64));
    }

    pub fn increase_age(self: *TranspositionTable) void {
        // Age has relaxed/eventually-consistent semantics for search heuristics.
        // The atomic RMW also prevents lost increments between threads.
        _ = @atomicRmw(u8, &self.age, .Add, 1, .monotonic);
    }

    pub fn clear_age(self: *TranspositionTable) void {
        @atomicStore(u8, &self.age, 0, .monotonic);
    }

    pub fn hash_full(self: *TranspositionTable) u16 {
        var count: u16 = 0;
        const cur_age: u8 = @atomicLoad(u8, &self.age, .monotonic) & 0x1F;
        for (0..1000) |idx| {
            const hash_idx = (idx * 1000) % self.size;
            for (&self.ttArray[hash_idx]) |entry| {
                const flags = @atomicLoad(u8, &entry.flags, .monotonic);
                if (scoreEntry.unpack_valid(flags) and scoreEntry.unpack_age(flags) == cur_age) {
                    count += 1;
                    break;
                }
            }
        }
        return count;
    }

    pub fn store(self: *TranspositionTable, full_hash: u64, entry: scoreEntry) void {
        // Index must come from the full hash, not the truncated tag in
        // entry.hash_key -- the tag only has 32 bits of entropy, not enough
        // to distribute buckets well on its own.
        const idx = self.index(full_hash);
        const key = entry.hash_key;
        const current_age: u8 = @atomicLoad(u8, &self.age, .monotonic);

        const bucket_ptr = &self.ttArray[idx];

        var tags: @Vector(BUCKET_SIZE, u32) = undefined;
        inline for (0..BUCKET_SIZE) |i| tags[i] = @atomicLoad(u32, &bucket_ptr.*[i].hash_key, .monotonic);
        const eq = tags == @as(@Vector(BUCKET_SIZE, u32), @splat(key));

        inline for (0..BUCKET_SIZE) |i| {
            if (eq[i]) {
                const e_ptr = &bucket_ptr.*[i];
                const seq = begin_write(&e_ptr.version) orelse return;
                // Preserve the existing move for a true same-key update with
                // no move; clear it if the pre-check raced with another key.
                write_payload(e_ptr, entry, !entry.move.is_empty() or @atomicLoad(u32, &e_ptr.hash_key, .monotonic) != key);
                @atomicStore(u16, &e_ptr.version, seq + 2, .release);
                return;
            }
        }

        // No exact-key match anywhere in the bucket: replacement scoring in a
        // second pass, now that we know there's no match
        var replace_idx: usize = 0;
        var best_value: i32 = std.math.maxInt(i32);
        var i: usize = 0;
        while (i < BUCKET_SIZE) : (i += 1) {
            const e_ptr = &bucket_ptr.*[i];
            const flags = @atomicLoad(u8, &e_ptr.flags, .monotonic);
            const depth = @atomicLoad(i8, &e_ptr.depth, .monotonic);
            const e_age = scoreEntry.unpack_age(flags);
            // 5-bit modular age difference
            const age_diff: i32 = @as(i32, (current_age -% e_age) & 0x1F);
            // RT-25/30 results: exact-entry protection bonus of 8 retained.
            const prefer_exact: i32 = if (scoreEntry.unpack_bound(flags) == Bound.BOUND_EXACT) 8 else 0;
            // RT-26/29: age penalty of ×3 retained. RT-31 result: retested at ×2
            // under the 4-way BUCKET_SIZE on the theory that more competing slots
            // per collision need less explicit age bias — no gain (H0 accepted,
            // 11820 games, Elo -1.88 +/- 3.32), so ×3 still holds for 4-way too.
            const value = @as(i32, depth) - age_diff * 3 + prefer_exact;
            if (value < best_value or !scoreEntry.unpack_valid(flags)) {
                best_value = value;
                replace_idx = i;
            }
        }

        const tgt = &bucket_ptr.*[replace_idx];
        const seq = begin_write(&tgt.version) orelse return;
        // RT-27 result: dropping stale-move preservation looked somewhat worse than
        // baseline, so the old behavior is kept while replacement scoring is tuned.
        // tgt.hash_key == key must stay a FRESH read taken right here, not
        // a reuse of eq/tags above. Reusing a stale value would silently change this behavior in
        // a way no single-threaded test would ever catch.
        write_payload(tgt, entry, !entry.move.is_empty() or @atomicLoad(u32, &tgt.hash_key, .monotonic) == key);
        @atomicStore(u16, &tgt.version, seq + 2, .release);
    }

    pub fn prefetch(self: *TranspositionTable, hash: u64) void {
        @prefetch(&self.ttArray[self.index(hash)], .{
            .rw = .read,
            .locality = 1,
            .cache = .data,
        });
    }

    pub fn prefetch_write(self: *TranspositionTable, hash: u64) void {
        @prefetch(&self.ttArray[self.index(hash)], .{
            .rw = .write,
            .locality = 1,
            .cache = .data,
        });
    }

    pub fn fetch(self: *TranspositionTable, hash: u64) ?scoreEntry {
        const idx = self.index(hash);
        const tag: u32 = @truncate(hash);
        const bucket_ptr = &self.ttArray[idx];

        // Vectorized pre-check, same technique as store()
        var tags: @Vector(BUCKET_SIZE, u32) = undefined;
        inline for (0..BUCKET_SIZE) |i| tags[i] = @atomicLoad(u32, &bucket_ptr.*[i].hash_key, .monotonic);
        const eq = tags == @as(@Vector(BUCKET_SIZE, u32), @splat(tag));
        if (!@reduce(.Or, eq)) return null;

        // Confirm each candidate with its per-entry version before trusting the
        // atomically read payload. Concurrent stores can only cause a miss.
        inline for (0..BUCKET_SIZE) |i| {
            if (eq[i]) {
                const e_ptr = &bucket_ptr.*[i];
                const seq = @atomicLoad(u16, &e_ptr.version, .acquire);
                if (seq & 1 == 0) {
                    const f = @atomicLoad(u8, &e_ptr.flags, .acquire);
                    if (scoreEntry.unpack_valid(f)) {
                        const snap = read_payload(e_ptr, f);
                        // Keep all payload loads before the second version read.
                        self.finish_payload_reads();
                        if (@atomicLoad(u16, &e_ptr.version, .acquire) == seq and snap.hash_key == tag) {
                            return snap;
                        }
                    }
                }
            }
        }
        return null;
    }

    pub fn adjust_hash_score(self: *TranspositionTable, score: i32, ply: u16) i32 {
        _ = self;
        if (score >= MATE_VALUE - MAX_PLY) return score - @as(i32, ply);
        if (score <= -MATE_VALUE + MAX_PLY) return score + @as(i32, ply);
        return score;
    }

    pub fn to_hash_score(self: *TranspositionTable, score: i32, ply: u16) i32 {
        _ = self;
        if (score >= MATE_VALUE - MAX_PLY) return score + @as(i32, ply);
        if (score <= -MATE_VALUE + MAX_PLY) return score - @as(i32, ply);
        return score;
    }

    pub fn deinit(self: *TranspositionTable) void {
        self.free_memory();
        self.ttArray = &.{};
        self.size = 0;
    }
};

pub var TT: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };

test "store/fetch: distinct keys in the same bucket, no false positives" {
    var tt: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };
    try tt.init(1);
    defer tt.deinit();

    const keys = [_]u64{ 1, 2, 3 };
    try std.testing.expectEqual(tt.index(keys[0]), tt.index(keys[1]));
    try std.testing.expectEqual(tt.index(keys[0]), tt.index(keys[2]));

    for (keys, 0..) |k, i| {
        tt.store(k, scoreEntry.new(k, Move.empty(), @intCast(100 + i), Bound.BOUND_UPPER, 5, 0, null));
    }

    for (keys, 0..) |k, i| {
        const e = tt.fetch(k) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i32, @intCast(100 + i)), e.score);
    }

    // A key that was never stored, hashing to the same bucket, must miss.
    try std.testing.expectEqual(@as(?scoreEntry, null), tt.fetch(6));
}

test "store: re-storing the same key updates in place, not a duplicate" {
    var tt: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };
    try tt.init(1);
    defer tt.deinit();

    tt.store(1, scoreEntry.new(1, Move.empty(), 100, Bound.BOUND_UPPER, 5, 0, null));
    tt.store(1, scoreEntry.new(1, Move.empty(), 200, Bound.BOUND_UPPER, 6, 0, null));

    const e = tt.fetch(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 200), e.score);
    try std.testing.expectEqual(@as(i8, 6), e.depth);
}

test "store: filling a bucket past BUCKET_SIZE evicts the lowest replacement value" {
    var tt: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };
    try tt.init(1);
    defer tt.deinit();

    const keys = [_]u64{ 1, 2, 3, 4 };
    const depths = [_]i8{ 5, 6, 7, 8 };
    for (keys, 0..) |k, i| {
        try std.testing.expectEqual(tt.index(keys[0]), tt.index(k));
        // age=0, BOUND_UPPER (no exact bonus) for all: replacement value ==
        // depth exactly, so key 1 (depth 5, the lowest) is the predicted evictee.
        tt.store(k, scoreEntry.new(k, Move.empty(), @intCast(i), Bound.BOUND_UPPER, depths[i], 0, null));
    }

    // Bucket is full (BUCKET_SIZE=4): storing a 5th distinct key must evict key 1.
    try std.testing.expectEqual(tt.index(keys[0]), tt.index(5));
    tt.store(5, scoreEntry.new(5, Move.empty(), 999, Bound.BOUND_UPPER, 9, 0, null));

    try std.testing.expectEqual(@as(?scoreEntry, null), tt.fetch(1));
    const e5 = tt.fetch(5) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 999), e5.score);

    // The other three original entries must be untouched.
    for (keys[1..], depths[1..]) |k, d| {
        const e = tt.fetch(k) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(d, e.depth);
    }
}

test "concurrent same-bucket replacements never return another key's score" {
    var table: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };
    try table.init(1);
    defer table.deinit();

    var mismatch = false;
    const Worker = struct {
        fn run(t: *TranspositionTable, first_key: u64, failed: *bool) void {
            for (0..3000) |i| {
                const key = first_key + (i & 1);
                const expected: i32 = @intCast(key * 100);
                t.store(key, scoreEntry.new(key, Move.empty(), expected, .BOUND_UPPER, 5, 0, null));
                if (t.fetch(key)) |entry| {
                    if (entry.score != expected or entry.hash_key != @as(u32, @truncate(key))) {
                        @atomicStore(bool, failed, true, .release);
                    }
                }
            }
        }
    };

    var workers: [4]std.Thread = undefined;
    for (&workers, 0..) |*worker, i| {
        const key: u64 = @as(u64, @intCast(i)) * 2 + 1;
        try std.testing.expectEqual(table.index(@as(u64, 1)), table.index(key));
        worker.* = try std.Thread.spawn(.{}, Worker.run, .{ &table, key, &mismatch });
    }
    for (workers) |worker| worker.join();
    try std.testing.expect(!@atomicLoad(bool, &mismatch, .acquire));
}

test "entry version does not wrap after repeated stores" {
    var table: TranspositionTable = .{ .ttArray = &.{}, .size = 0, .age = 0 };
    try table.init(1);
    defer table.deinit();

    for (0..32767) |i| {
        table.store(1, scoreEntry.new(1, Move.empty(), @intCast(i), .BOUND_UPPER, 5, 0, null));
    }
    table.store(1, scoreEntry.new(1, Move.empty(), 999999, .BOUND_UPPER, 5, 0, null));
    const entry = table.fetch(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 32766), entry.score);
    for (&table.ttArray[table.index(1)]) |*slot| {
        if (slot.hash_key == 1) {
            try std.testing.expectEqual(@as(u16, 65534), slot.version);
            return;
        }
    }
    return error.TestUnexpectedResult;
}
