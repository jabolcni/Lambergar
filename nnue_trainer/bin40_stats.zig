/// bin40 entry layout (40 bytes): sfen32(32) score:i16 LE @32 move16:u16 LE
/// @34 ply:u16 LE @36 result:i8 @38 (unused @39). result/score are both
/// from the side-to-move perspective at save time, matching bin_to_binpack.zig.
///
/// Build: zig build-exe bin40_stats.zig -O ReleaseFast
/// Usage: ./bin40_stats <in.bin> [threads]
const std = @import("std");

const ENTRY_SIZE: usize = 40;

const ThreadStats = struct {
    total: u64 = 0,
    disagree_150: u64 = 0,
    disagree_300: u64 = 0,
    score_sum_abs: u64 = 0,
    score_sum_signed: i64 = 0,
    ply_sum: u64 = 0,
    result_win: u64 = 0,
    result_draw: u64 = 0,
    result_loss: u64 = 0,
    score_sum_win: i64 = 0,
    score_sum_draw: i64 = 0,
    score_sum_loss: i64 = 0,
};

const Ctx = struct {
    data: []const u8,
    total_entries: u64,
    stats: []ThreadStats,
    next_block: std.atomic.Value(u64),
};

const BLOCK: u64 = 1 << 20;

fn worker(ctx: *Ctx, tid: usize) void {
    var s = &ctx.stats[tid];
    while (true) {
        const start = ctx.next_block.fetchAdd(BLOCK, .monotonic);
        if (start >= ctx.total_entries) return;
        const end = @min(start + BLOCK, ctx.total_entries);
        var i = start;
        while (i < end) : (i += 1) {
            const off = i * ENTRY_SIZE;
            const e = ctx.data[off .. off + ENTRY_SIZE];
            const score = std.mem.readInt(i16, e[32..34], .little);
            const ply = std.mem.readInt(u16, e[36..38], .little);
            const result: i8 = @bitCast(e[38]);

            s.total += 1;
            s.score_sum_abs += @abs(score);
            s.score_sum_signed += score;
            s.ply_sum += ply;
            if (result > 0) {
                s.result_win += 1;
                s.score_sum_win += score;
            } else if (result < 0) {
                s.result_loss += 1;
                s.score_sum_loss += score;
            } else {
                s.result_draw += 1;
                s.score_sum_draw += score;
            }

            if (score > 150 and result < 0) s.disagree_150 += 1;
            if (score < -150 and result > 0) s.disagree_150 += 1;
            if (score > 300 and result < 0) s.disagree_300 += 1;
            if (score < -300 and result > 0) s.disagree_300 += 1;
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
        std.debug.print("Usage: bin40_stats <in.bin> [threads]\n", .{});
        return;
    }

    const in_path = args[1];
    const threads: usize = if (args.len > 2)
        try std.fmt.parseInt(usize, args[2], 10)
    else
        try std.Thread.getCpuCount();

    const in_file = try std.fs.cwd().openFile(in_path, .{});
    defer in_file.close();
    const file_size = try in_file.getEndPos();
    const total_entries = file_size / ENTRY_SIZE;
    const data = try std.posix.mmap(null, file_size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, in_file.handle, 0);
    defer std.posix.munmap(data);

    const stats = try allocator.alloc(ThreadStats, threads);
    for (stats) |*s| s.* = .{};

    var ctx = Ctx{
        .data = data,
        .total_entries = total_entries,
        .stats = stats,
        .next_block = std.atomic.Value(u64).init(0),
    };
    {
        var handles: std.ArrayList(std.Thread) = .empty;
        defer handles.deinit(allocator);
        for (0..threads) |tid| {
            try handles.append(allocator, try std.Thread.spawn(.{}, worker, .{ &ctx, tid }));
        }
        for (handles.items) |h| h.join();
    }

    var total: u64 = 0;
    var d150: u64 = 0;
    var d300: u64 = 0;
    var score_abs: u64 = 0;
    var score_signed: i64 = 0;
    var ply_sum: u64 = 0;
    var win: u64 = 0;
    var draw: u64 = 0;
    var loss: u64 = 0;
    var score_win: i64 = 0;
    var score_draw: i64 = 0;
    var score_loss: i64 = 0;
    for (stats) |s| {
        total += s.total;
        d150 += s.disagree_150;
        d300 += s.disagree_300;
        score_abs += s.score_sum_abs;
        score_signed += s.score_sum_signed;
        ply_sum += s.ply_sum;
        win += s.result_win;
        draw += s.result_draw;
        loss += s.result_loss;
        score_win += s.score_sum_win;
        score_draw += s.score_sum_draw;
        score_loss += s.score_sum_loss;
    }

    const tf: f64 = @floatFromInt(total);
    std.debug.print("{s}\n", .{in_path});
    std.debug.print("  entries:          {d}\n", .{total});
    std.debug.print("  avg |score|:       {d:.1} cp\n", .{@as(f64, @floatFromInt(score_abs)) / tf});
    std.debug.print("  avg score (signed):{d:.2} cp  (should be ~0 if unbiased)\n", .{@as(f64, @floatFromInt(score_signed)) / tf});
    std.debug.print("  avg score | win:   {d:.1} cp  (expect > 0)\n", .{@as(f64, @floatFromInt(score_win)) / @as(f64, @floatFromInt(win))});
    std.debug.print("  avg score | draw:  {d:.1} cp  (expect ~0)\n", .{@as(f64, @floatFromInt(score_draw)) / @as(f64, @floatFromInt(draw))});
    std.debug.print("  avg score | loss:  {d:.1} cp  (expect < 0)\n", .{@as(f64, @floatFromInt(score_loss)) / @as(f64, @floatFromInt(loss))});
    std.debug.print("  avg ply:           {d:.1}\n", .{@as(f64, @floatFromInt(ply_sum)) / tf});
    std.debug.print("  result win/draw/loss: {d:.2}% / {d:.2}% / {d:.2}%\n", .{
        100.0 * @as(f64, @floatFromInt(win)) / tf,
        100.0 * @as(f64, @floatFromInt(draw)) / tf,
        100.0 * @as(f64, @floatFromInt(loss)) / tf,
    });
    std.debug.print("  disagree>150cp:    {d} ({d:.3}%)\n", .{ d150, 100.0 * @as(f64, @floatFromInt(d150)) / tf });
    std.debug.print("  disagree>300cp:    {d} ({d:.3}%)\n", .{ d300, 100.0 * @as(f64, @floatFromInt(d300)) / tf });
}
