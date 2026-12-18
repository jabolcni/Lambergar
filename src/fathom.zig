// fathom.zig
const std = @import("std");
const bb = @import("bitboard.zig");
const position = @import("position.zig");
const att = @import("attacks.zig");
const uci = @import("uci.zig");
const compat = @import("compat.zig");

const c = @import("c_fathom");

const printout = uci.printout;

pub const TB_BLESSED_LOSS: u32 = c.TB_BLESSED_LOSS;
pub const TB_LOSS: u32 = c.TB_LOSS;
pub const TB_DRAW: u32 = c.TB_DRAW;
pub const TB_CURSED_WIN: u32 = c.TB_CURSED_WIN;
pub const TB_WIN: u32 = c.TB_WIN;
pub const TB_RESULT_FAILED: u32 = c.TB_RESULT_FAILED;
pub const TB_RESULT_CHECKMATE: u32 = c.TB_RESULT_CHECKMATE;
pub const TB_RESULT_STALEMATE: u32 = c.TB_RESULT_STALEMATE;
pub const TB_MAX_MOVES: usize = c.TB_MAX_MOVES;
pub const TB_PROMOTES_NONE: u32 = c.TB_PROMOTES_NONE;
pub const TB_PROMOTES_QUEEN: u32 = c.TB_PROMOTES_QUEEN;
pub const TB_PROMOTES_ROOK: u32 = c.TB_PROMOTES_ROOK;
pub const TB_PROMOTES_BISHOP: u32 = c.TB_PROMOTES_BISHOP;
pub const TB_PROMOTES_KNIGHT: u32 = c.TB_PROMOTES_KNIGHT;

const Square = position.Square;
const Color = position.Color;
const Position = position.Position;

pub const Move = u32;

var tb_path: ?[]const u8 = null;
pub var tb_probe_depth: i8 = 1;
var tb_initialized: bool = false;
var warming_thread: ?std.Thread = null;

pub fn init_tablebases(allocator: std.mem.Allocator, path: ?[]const u8) !void {
    // Skip re-initialization if already initialized with the same path.
    // fastchess sends setoption SyzygyPath between every game; we must not
    // call tb_free while the background warming thread may still hold tbMutex.
    if (tb_initialized and path != null and tb_path != null and
        std.mem.eql(u8, path.?, tb_path.?)) return;

    // Ensure the warming thread has exited before freeing TB memory.
    if (warming_thread) |t| {
        t.join();
        warming_thread = null;
    }

    tb_initialized = false;
    c.tb_free();

    if (tb_path) |old_path| {
        allocator.free(old_path);
        tb_path = null;
    }

    if (path == null) return;

    const p = path.?;
    if (!std.fs.path.isAbsolute(p)) {
        _ = printout(uci.stdout, "info string Syzygy path is not absolute: {s}\n", .{p});
        return;
    }
    compat.accessAbsolute(p) catch |err| {
        _ = printout(uci.stdout, "info string Failed to access tablebase directory: {s}, error: {}\n", .{ p, err });
        return;
    };

    const null_terminated_path = allocator.dupeZ(u8, p) catch |err| {
        _ = printout(uci.stdout, "info string Failed to allocate path: {}\n", .{err});
        return;
    };
    defer allocator.free(null_terminated_path);

    if (!c.tb_init(null_terminated_path.ptr)) {
        _ = printout(uci.stdout, "info string Failed to initialize tablebases at: {s}\n", .{p});
        return;
    }
    _ = printout(uci.stdout, "info string tb_init succeeded, warming tables in background\n", .{});
    warming_thread = std.Thread.spawn(.{}, struct {
        fn f() void {
            c.tb_warm_all_tables();
        }
    }.f, .{}) catch null;

    tb_path = allocator.dupe(u8, p) catch |err| {
        _ = printout(uci.stdout, "info string Failed to store path: {}\n", .{err});
        c.tb_free();
        return;
    };

    tb_initialized = true;
    _ = printout(uci.stdout, "info string Tablebases initialized at: {s} (Largest TB: {} pieces)\n", .{ p, c.TB_LARGEST });
}

pub fn free_tablebases() void {
    c.tb_free();
    tb_initialized = false;
}

pub fn get_tb_largest() usize {
    return @intCast(c.TB_LARGEST);
}

inline fn tb_position_looks_legal(white_kings: u64, black_kings: u64) bool {
    if (bb.pop_count(white_kings) != 1 or bb.pop_count(black_kings) != 1) return false;
    const wk_sq = bb.get_ls1b_index(white_kings);
    return (att.KING_ATTACKS[wk_sq] & black_kings) == 0;
}

/// Probe the WDL (Win/Draw/Loss) tablebase for the current position.
pub fn probeWDL(curr_pos: *Position, depth: i16) u32 {
    if (!tb_initialized) return TB_RESULT_FAILED;

    const white_kings = curr_pos.bitboard_of_pt(Color.White, position.PieceType.King);
    const white_queens = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Queen);
    const white_rooks = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Rook);
    const white_bishops = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Bishop);
    const white_knights = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Knight);
    const white_pawns = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Pawn);
    const black_kings = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.King);
    const black_queens = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Queen);
    const black_rooks = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Rook);
    const black_bishops = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Bishop);
    const black_knights = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Knight);
    const black_pawns = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Pawn);

    const white = white_kings | white_queens | white_rooks | white_bishops | white_knights | white_pawns;
    const black = black_kings | black_queens | black_rooks | black_bishops | black_knights | black_pawns;

    const total_pieces = bb.pop_count(white | black);
    if (total_pieces > c.TB_LARGEST) return TB_RESULT_FAILED;
    if (!tb_position_looks_legal(white_kings, black_kings)) return TB_RESULT_FAILED;
    if ((depth <= tb_probe_depth) and (total_pieces == c.TB_LARGEST)) return TB_RESULT_FAILED;

    const turn: bool = (curr_pos.side_to_play == Color.White);
    const castling: u32 = @intCast(curr_pos.history[curr_pos.game_ply].castling);
    if (castling != 0) return TB_RESULT_FAILED;
    const epsq = curr_pos.history[curr_pos.game_ply].epsq;
    const ep: c_uint = if (epsq != Square.NO_SQUARE) @intCast(epsq.toU6()) else 0;

    const result: c_uint = c.tb_probe_wdl_shim(
        white,
        black,
        white_kings | black_kings,
        white_queens | black_queens,
        white_rooks | black_rooks,
        white_bishops | black_bishops,
        white_knights | black_knights,
        white_pawns | black_pawns,
        ep,
        @intFromBool(turn),
    );
    return @intCast(result);
}

/// Probe the root position for the best move (DTZ-based).
/// Returns { result: encoded best-move u32, move_count: number of valid results[] entries }.
pub fn probeRoot(curr_pos: *Position, results: []Move, depth: i16) struct { result: u32, move_count: u32 } {
    if (!tb_initialized) return .{ .result = TB_RESULT_FAILED, .move_count = 0 };

    const white_kings = curr_pos.bitboard_of_pt(Color.White, position.PieceType.King);
    const white_queens = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Queen);
    const white_rooks = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Rook);
    const white_bishops = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Bishop);
    const white_knights = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Knight);
    const white_pawns = curr_pos.bitboard_of_pt(Color.White, position.PieceType.Pawn);
    const black_kings = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.King);
    const black_queens = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Queen);
    const black_rooks = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Rook);
    const black_bishops = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Bishop);
    const black_knights = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Knight);
    const black_pawns = curr_pos.bitboard_of_pt(Color.Black, position.PieceType.Pawn);

    const white = white_kings | white_queens | white_rooks | white_bishops | white_knights | white_pawns;
    const black = black_kings | black_queens | black_rooks | black_bishops | black_knights | black_pawns;

    const total_pieces = bb.pop_count(white | black);
    if (total_pieces > c.TB_LARGEST) return .{ .result = TB_RESULT_FAILED, .move_count = 0 };
    if (!tb_position_looks_legal(white_kings, black_kings)) return .{ .result = TB_RESULT_FAILED, .move_count = 0 };
    if ((depth <= tb_probe_depth) and (total_pieces == c.TB_LARGEST)) return .{ .result = TB_RESULT_FAILED, .move_count = 0 };

    const turn: bool = (curr_pos.side_to_play == Color.White);
    const rule50: c_uint = @intCast(curr_pos.history[curr_pos.game_ply].fifty);
    const castling: u32 = @intCast(curr_pos.history[curr_pos.game_ply].castling);
    if (castling != 0) return .{ .result = TB_RESULT_FAILED, .move_count = 0 };
    const epsq = curr_pos.history[curr_pos.game_ply].epsq;
    const ep: c_uint = if (epsq != Square.NO_SQUARE) @intCast(epsq.toU6()) else 0;

    var raw_results: [TB_MAX_MOVES]c_uint = undefined;
    const result: c_uint = c.tb_probe_root_shim(
        white,
        black,
        white_kings | black_kings,
        white_queens | black_queens,
        white_rooks | black_rooks,
        white_bishops | black_bishops,
        white_knights | black_knights,
        white_pawns | black_pawns,
        rule50,
        ep,
        @intFromBool(turn),
        &raw_results,
    );

    var move_count: u32 = 0;
    for (raw_results[0..@min(results.len, TB_MAX_MOVES)], 0..) |raw_move, i| {
        if (raw_move == @as(c_uint, @intCast(TB_RESULT_FAILED))) break;
        const cand_from = getFrom(raw_move);
        const cand_to = getTo(raw_move);
        const cand_promo = getPromotes(raw_move);
        const cand_ep = getEP(raw_move);
        if (cand_from > 63 or cand_to > 63 or cand_promo > TB_PROMOTES_KNIGHT) break;
        var move: u32 = cand_from | (cand_to << 6) | (cand_promo << 12);
        if (cand_ep != 0) move |= @as(u32, 1) << 19;
        results[i] = move;
        move_count = @intCast(i + 1);
    }
    return .{ .result = @intCast(result), .move_count = move_count };
}

pub fn moveToUCI(move: Move, allocator: std.mem.Allocator) ![]u8 {
    const from_sq = move & 0x3F;
    const to_sq = (move >> 6) & 0x3F;
    const promo = (move >> 12) & 0x7;
    const from_str = [_]u8{ file_char(from_sq), rank_char(from_sq) };
    const to_str = [_]u8{ file_char(to_sq), rank_char(to_sq) };
    if (promo == TB_PROMOTES_NONE) {
        return try std.mem.join(allocator, "", &[_][]const u8{ from_str[0..], to_str[0..] });
    } else {
        const promo_chars = [_]u8{ 0, 'q', 'r', 'b', 'n' };
        return try std.mem.join(allocator, "", &[_][]const u8{ from_str[0..], to_str[0..], &[_]u8{promo_chars[promo]} });
    }
}

fn file_char(sq: u32) u8 {
    return @as(u8, 'a') + @as(u8, @intCast(sq % 8));
}
fn rank_char(sq: u32) u8 {
    return @as(u8, '1') + @as(u8, @intCast(sq / 8));
}

pub fn getWDL(res: u32) u32 {
    return (res & c.TB_RESULT_WDL_MASK) >> c.TB_RESULT_WDL_SHIFT;
}
pub fn getDTZ(res: u32) u32 {
    return (res & c.TB_RESULT_DTZ_MASK) >> c.TB_RESULT_DTZ_SHIFT;
}
pub fn getFrom(res: anytype) u32 {
    return @as(u32, @intCast((res & c.TB_RESULT_FROM_MASK) >> c.TB_RESULT_FROM_SHIFT));
}
pub fn getTo(res: anytype) u32 {
    return @as(u32, @intCast((res & c.TB_RESULT_TO_MASK) >> c.TB_RESULT_TO_SHIFT));
}
pub fn getPromotes(res: anytype) u32 {
    return @as(u32, @intCast((res & c.TB_RESULT_PROMOTES_MASK) >> c.TB_RESULT_PROMOTES_SHIFT));
}
pub fn getEP(res: anytype) u32 {
    return @as(u32, @intCast((res & c.TB_RESULT_EP_MASK) >> c.TB_RESULT_EP_SHIFT));
}
