const std = @import("std");
const builtin = @import("builtin");
const compat_timer = @import("timer.zig");
const compat = @import("compat.zig");

const position = @import("position.zig");
const bb = @import("bitboard.zig");

const Position = position.Position;
const Move = position.Move;
const MoveFlags = position.MoveFlags;
const Color = position.Color;
const Piece = position.Piece;
const PieceType = position.PieceType;
const Square = position.Square;

const L1 = 128;
const L2 = 32;
const L3 = 32;

const NNUE_FILE = "savsek.nnue";

const fileNNUE = @embedFile(NNUE_FILE);

pub var engine_loaded_net: bool = true;
pub var engine_using_nnue: bool = true;
const enable_debug_stats = builtin.mode == std.builtin.OptimizeMode.Debug;

pub const DebugStats = struct {
    incremental_calls: u64 = 0,
    already_computed: u64 = 0,
    full_refresh_gameply0: u64 = 0,
    full_refresh_prev_invalid: u64 = 0,
    null_move_copies: u64 = 0,
    king_refreshes: [2]u64 = @splat(0),
    king_refresh_quiet: u64 = 0,
    king_refresh_capture: u64 = 0,
    king_refresh_castle: u64 = 0,
    king_refresh_other: u64 = 0,
    king_refresh_in_main_search: u64 = 0,
    king_refresh_in_qsearch: u64 = 0,
    king_refresh_outside_search: u64 = 0,
    king_refresh_depth_le_1: u64 = 0,
    king_refresh_depth_2_3: u64 = 0,
    king_refresh_depth_4_6: u64 = 0,
    king_refresh_depth_ge_7: u64 = 0,
    king_refresh_move_index_0: u64 = 0,
    king_refresh_move_index_1_3: u64 = 0,
    king_refresh_move_index_4_7: u64 = 0,
    king_refresh_move_index_ge_8: u64 = 0,
    king_refresh_in_pv: u64 = 0,
    king_refresh_in_nonpv: u64 = 0,
    incremental_side_updates: [2]u64 = @splat(0),
};

pub var debug_stats = DebugStats{};

pub fn reset_debug_stats() void {
    if (!enable_debug_stats) return;
    debug_stats = .{};
}

pub fn get_debug_stats() DebugStats {
    if (!enable_debug_stats) return .{};
    return debug_stats;
}

pub fn print_debug_stats(writer: anytype) !void {
    const stats = get_debug_stats();
    try writer.print("NNUE stats:\n", .{});
    try writer.print("  incremental_calls: {d}\n", .{stats.incremental_calls});
    try writer.print("  already_computed: {d}\n", .{stats.already_computed});
    try writer.print("  full_refresh_gameply0: {d}\n", .{stats.full_refresh_gameply0});
    try writer.print("  full_refresh_prev_invalid: {d}\n", .{stats.full_refresh_prev_invalid});
    try writer.print("  null_move_copies: {d}\n", .{stats.null_move_copies});
    try writer.print("  king_refreshes white/black: {d}/{d}\n", .{ stats.king_refreshes[Color.White.toU4()], stats.king_refreshes[Color.Black.toU4()] });
    try writer.print("  king_refresh_causes quiet/capture/castle/other: {d}/{d}/{d}/{d}\n", .{
        stats.king_refresh_quiet,
        stats.king_refresh_capture,
        stats.king_refresh_castle,
        stats.king_refresh_other,
    });
    try writer.print("  king_refresh_context main/qsearch/outside: {d}/{d}/{d}\n", .{
        stats.king_refresh_in_main_search,
        stats.king_refresh_in_qsearch,
        stats.king_refresh_outside_search,
    });
    try writer.print("  king_refresh_depth <=1/2-3/4-6/7+: {d}/{d}/{d}/{d}\n", .{
        stats.king_refresh_depth_le_1,
        stats.king_refresh_depth_2_3,
        stats.king_refresh_depth_4_6,
        stats.king_refresh_depth_ge_7,
    });
    try writer.print("  king_refresh_move_index 0/1-3/4-7/8+: {d}/{d}/{d}/{d}\n", .{
        stats.king_refresh_move_index_0,
        stats.king_refresh_move_index_1_3,
        stats.king_refresh_move_index_4_7,
        stats.king_refresh_move_index_ge_8,
    });
    try writer.print("  king_refresh_pv pv/nonpv: {d}/{d}\n", .{
        stats.king_refresh_in_pv,
        stats.king_refresh_in_nonpv,
    });
    try writer.print("  incremental_side_updates white/black: {d}/{d}\n", .{ stats.incremental_side_updates[Color.White.toU4()], stats.incremental_side_updates[Color.Black.toU4()] });
}

pub const SearchContext = enum {
    outside,
    main_search,
    qsearch,
};

threadlocal var current_search_context: SearchContext = .outside;
threadlocal var current_search_depth: i8 = -128;
threadlocal var current_move_index: usize = 0;
threadlocal var current_pv_node: bool = false;

pub inline fn set_search_context(context: SearchContext) SearchContext {
    if (!enable_debug_stats) return context;
    const prev = current_search_context;
    current_search_context = context;
    return prev;
}

pub inline fn set_search_depth(depth: i8) i8 {
    if (!enable_debug_stats) return depth;
    const prev = current_search_depth;
    current_search_depth = depth;
    return prev;
}

pub inline fn set_move_index(move_index: usize) usize {
    if (!enable_debug_stats) return move_index;
    const prev = current_move_index;
    current_move_index = move_index;
    return prev;
}

pub inline fn set_pv_node(is_pv: bool) bool {
    if (!enable_debug_stats) return is_pv;
    const prev = current_pv_node;
    current_pv_node = is_pv;
    return prev;
}

inline fn record_king_refresh_cause(last_move: Move) void {
    if (!enable_debug_stats) return;
    switch (last_move.flags) {
        .QUIET, .DOUBLE_PUSH => debug_stats.king_refresh_quiet += 1,
        .CAPTURE, .EN_PASSANT, .PC_KNIGHT, .PC_BISHOP, .PC_ROOK, .PC_QUEEN => debug_stats.king_refresh_capture += 1,
        .OO, .OOO => debug_stats.king_refresh_castle += 1,
        else => debug_stats.king_refresh_other += 1,
    }

    switch (current_search_context) {
        .main_search => debug_stats.king_refresh_in_main_search += 1,
        .qsearch => debug_stats.king_refresh_in_qsearch += 1,
        .outside => debug_stats.king_refresh_outside_search += 1,
    }

    if (current_search_depth <= 1) {
        debug_stats.king_refresh_depth_le_1 += 1;
    } else if (current_search_depth <= 3) {
        debug_stats.king_refresh_depth_2_3 += 1;
    } else if (current_search_depth <= 6) {
        debug_stats.king_refresh_depth_4_6 += 1;
    } else {
        debug_stats.king_refresh_depth_ge_7 += 1;
    }

    if (current_move_index == 0) {
        debug_stats.king_refresh_move_index_0 += 1;
    } else if (current_move_index <= 3) {
        debug_stats.king_refresh_move_index_1_3 += 1;
    } else if (current_move_index <= 7) {
        debug_stats.king_refresh_move_index_4_7 += 1;
    } else {
        debug_stats.king_refresh_move_index_ge_8 += 1;
    }

    if (current_pv_node) {
        debug_stats.king_refresh_in_pv += 1;
    } else {
        debug_stats.king_refresh_in_nonpv += 1;
    }
}

pub const Accumulator = struct {
    accumulation: [2][L1]i16 = undefined,
    eval: i32 = undefined,
    computed_accumulation: bool = false,
    computed_score: bool = false,
};

pub const DeltaPieces = struct {
    count: usize = 0,
    pieces: [3]u4 = undefined,
    from: [3]?u6 = undefined,
    to: [3]?u6 = undefined,

    pub fn reset(self: *DeltaPieces) void {
        self.count = 0;
    }

    pub fn move_piece_quiet(self: *DeltaPieces, pc: Piece, from: u6, to: u6) void {
        self.pieces[self.count] = pc.toU4();
        self.from[self.count] = from;
        self.to[self.count] = to;
        self.count += 1;
    }

    pub fn remove_piece(self: *DeltaPieces, pc: Piece, sq: u6) void {
        self.pieces[self.count] = pc.toU4();
        self.from[self.count] = sq;
        self.to[self.count] = null;
        self.count += 1;
    }

    pub fn put_piece(self: *DeltaPieces, pc: Piece, sq: u6) void {
        self.pieces[self.count] = pc.toU4();
        self.from[self.count] = null;
        self.to[self.count] = sq;
        self.count += 1;
    }

    pub fn move_piece(self: *DeltaPieces, from_pc: Piece, to_pc: Piece, from: u6, to: u6) void {
        self.move_piece_quiet(from_pc, from, to);
        self.remove_piece(to_pc, to);
    }

    pub fn debug_print(self: *DeltaPieces) void {
        std.debug.print("DeltaPieces (count = {}):\n", .{self.count});
        for (0..self.count) |i| {
            std.debug.print("  Piece: {}, From: {}, To: {}\n", .{ self.pieces[i], self.from[i], self.to[i] });
        }
    }
};

// HalfKAv2: 11 piece types (own/enemy for each + king merged into type 10)
// p_idx: 0=own pawn, 1=enemy pawn, 2=own knight, ..., 10=any king
// NUM_PLANES_REAL = 11 * 64 = 704; NUM_INPUTS = 704 * 64 = 45056
const NUM_PLANES_REAL: usize = 11 * 64;

// PieceToIndex maps (color_pov, piece_code) → base offset within a king bucket
// piece_code layout: 0=W_PAWN..4=W_QUEEN, 5=W_KING, 6-7=unused, 8=B_PAWN..12=B_QUEEN, 13=B_KING, 14=unused
// From White's POV: own pieces get even p_idx (0,2,4,6,8,10), enemy get odd (1,3,5,7,9,10)
const PieceToIndex: [2][15]usize = .{
    // White's POV: W_xx = own, B_xx = enemy
    .{
        0 * 64, // W_PAWN  → p_idx 0
        2 * 64, // W_KNIGHT→ p_idx 2
        4 * 64, // W_BISHOP→ p_idx 4
        6 * 64, // W_ROOK  → p_idx 6
        8 * 64, // W_QUEEN → p_idx 8
        10 * 64, // W_KING  → p_idx 10
        0, // unused
        0, // unused
        1 * 64, // B_PAWN  → p_idx 1
        3 * 64, // B_KNIGHT→ p_idx 3
        5 * 64, // B_BISHOP→ p_idx 5
        7 * 64, // B_ROOK  → p_idx 7
        9 * 64, // B_QUEEN → p_idx 9
        10 * 64, // B_KING  → p_idx 10
        0, // unused
    },
    // Black's POV: B_xx = own, W_xx = enemy
    .{
        1 * 64, // W_PAWN  → p_idx 1
        3 * 64, // W_KNIGHT→ p_idx 3
        5 * 64, // W_BISHOP→ p_idx 5
        7 * 64, // W_ROOK  → p_idx 7
        9 * 64, // W_QUEEN → p_idx 9
        10 * 64, // W_KING  → p_idx 10
        0, // unused
        0, // unused
        0 * 64, // B_PAWN  → p_idx 0
        2 * 64, // B_KNIGHT→ p_idx 2
        4 * 64, // B_BISHOP→ p_idx 4
        6 * 64, // B_ROOK  → p_idx 6
        8 * 64, // B_QUEEN → p_idx 8
        10 * 64, // B_KING  → p_idx 10
        0, // unused
    },
};

// HalfKAv2 uses rank-flip for black (XOR 0x38 = 56), not full-flip (XOR 0x3F = 63)
const OrientedSquare: [2][64]u6 = blk: {
    var table: [2][64]u6 = undefined;
    for (0..64) |sq| {
        table[Color.White.toU4()][sq] = @as(u6, @intCast(sq));
        table[Color.Black.toU4()][sq] = @as(u6, @intCast(sq ^ 0x38));
    }
    break :blk table;
};

const KingBucketBase: [64]usize = blk: {
    var table: [64]usize = undefined;
    for (0..64) |sq| {
        table[sq] = NUM_PLANES_REAL * sq;
    }
    break :blk table;
};

const FT_HALF_DIM = L1;
const FT_IN_DIM = 64 * NUM_PLANES_REAL; // 64 * 704 = 45056
const FT_OUT_DIM = FT_HALF_DIM * 2; // byte count for FT_HALF_DIM i16 values
const TR_START = 3 * @sizeOf(u32) + 179; // description length = 179 bytes
const NN_START = TR_START + 4 + FT_OUT_DIM + FT_OUT_DIM * FT_IN_DIM;

// Number of output (layer-stack) buckets. Bucket selected at eval time based on
// total feature count (= 2 × piece_count for HalfKAv2^, which generates one real
// + one A-virtual feature per piece): bucket = min((feature_count - 1) / 4, N_LS_BUCKETS - 1).
const N_LS_BUCKETS: usize = 8;

comptime {
    std.debug.assert(FT_HALF_DIM % L1 == 0);
    std.debug.assert(FT_OUT_DIM % (2 * L2) == 0);
}

var ft_bs: [FT_HALF_DIM]i16 = undefined;
var ft_ws: [FT_HALF_DIM * FT_IN_DIM]i16 = undefined;

const L1_DIM = L2;
const L1_SIZE = L1 * 2;
var l1_biases: [N_LS_BUCKETS][L1_DIM]i32 = undefined;
var l1_weights: [N_LS_BUCKETS][L1_DIM * L1_SIZE]i8 align(32) = undefined;

const L2_DIM = L3;
const L2_SIZE = L2;
var l2_biases: [N_LS_BUCKETS][L2_DIM]i32 = undefined;
var l2_weights: [N_LS_BUCKETS][L2_DIM * L2_SIZE]i8 align(32) = undefined;

const OUT_DIM = 1;
const OUT_SIZE = L3;
var out_biases: [N_LS_BUCKETS][OUT_DIM]i32 = undefined;
var out_weights: [N_LS_BUCKETS][OUT_DIM * OUT_SIZE]i8 align(32) = undefined;

var psqt_biases: [N_LS_BUCKETS]i32 = undefined;
var psqt_weights: [N_LS_BUCKETS][FT_OUT_DIM]i8 align(32) = undefined;

comptime {
    std.debug.assert(FT_HALF_DIM % L1 == 0);
    std.debug.assert(FT_OUT_DIM % (L2 * 2) == 0);
}

fn read_U32(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, @ptrCast(data[offset .. offset + @sizeOf(u32)]), .little);
}

fn read_ft(data: []const u8, offset: usize) i16 {
    return std.mem.readInt(i16, @ptrCast(data[offset .. offset + @sizeOf(i16)]), .little);
}

fn read_bias(data: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, @ptrCast(data[offset .. offset + @sizeOf(i32)]), .little);
}

fn read_weight(data: []const u8, offset: usize) i8 {
    return std.mem.readInt(i8, @ptrCast(data[offset .. offset + @sizeOf(i8)]), .little);
}

pub fn verify_integrity(nnue_data: []u8) !void {
    // verify NNUE_FILE integrity
    const NNUE_VERSION: u32 = 0x7AF32F16;
    const HASH: u32 = 0x2041e838; // FC_HASH(8-bucket) ^ HalfKAv2 hash
    const DESCRIPTION_LENGTH: u32 = 179;
    const TRANSFORMER_HASH: u32 = 0x5f234cb8; // HalfKAv2 hash
    const NETWORK_HASH: u32 = 0x7f62a480; // FC_HASH (8-bucket)

    const version = std.mem.readInt(u32, nnue_data[0..4], .little);
    try std.testing.expectEqual(NNUE_VERSION, version);
    const hash = read_U32(nnue_data, 4);
    try std.testing.expectEqual(HASH, hash);
    const desc_len = read_U32(nnue_data, 8);
    try std.testing.expectEqual(DESCRIPTION_LENGTH, desc_len);
    const tf_hash = read_U32(nnue_data, TR_START);
    try std.testing.expectEqual(TRANSFORMER_HASH, tf_hash);
    const net_hash = read_U32(nnue_data, NN_START);
    try std.testing.expectEqual(NETWORK_HASH, net_hash);
}

pub fn load_feature_layer(nnue_data: []u8) !void {
    var offset: usize = TR_START + 4;
    for (0..ft_bs.len) |i| {
        ft_bs[i] = read_ft(nnue_data, offset);
        offset += @sizeOf(i16);
    }

    offset = TR_START + 4 + FT_OUT_DIM;
    for (0..ft_ws.len) |i| {
        ft_ws[i] = read_ft(nnue_data, offset);
        offset += @sizeOf(i16);
    }
}

pub fn init_specific_net(allocator: std.mem.Allocator, nnue_file_name: []const u8) !void {
    const file = try compat.cwdOpenReadonlyFile(nnue_file_name);
    defer compat.closeFile(file);

    const NNUE_FILESIZE: usize = 11_612_935;
    if (try compat.fileStatSize(file) != NNUE_FILESIZE) return error.InvalidNNUEFileSize;
    const nnue_data = try allocator.alloc(u8, NNUE_FILESIZE);
    defer allocator.free(nnue_data);
    if (try compat.fileReadAll(file, nnue_data) != NNUE_FILESIZE) return error.InvalidNNUEFileSize;

    try verify_integrity(nnue_data);
    try load_feature_layer(nnue_data);
    try load_all_fc_layers(nnue_data);
    std.debug.print("NNUE file loaded: {s}\n", .{nnue_file_name});
}

pub fn embed_and_init() !void {
    const nnue_data = @as([]u8, @constCast(fileNNUE));

    try verify_integrity(nnue_data);
    try load_feature_layer(nnue_data);
    try load_all_fc_layers(nnue_data);
}

pub fn init(allocator: std.mem.Allocator) !void {
    const file = try compat.cwdOpenReadonlyFile(NNUE_FILE);
    defer compat.closeFile(file);

    const NNUE_FILESIZE: usize = 11_612_935;
    if (try compat.fileStatSize(file) != NNUE_FILESIZE) return error.InvalidNNUEFileSize;
    const nnue_data = try allocator.alloc(u8, NNUE_FILESIZE);
    defer allocator.free(nnue_data);
    if (try compat.fileReadAll(file, nnue_data) != NNUE_FILESIZE) return error.InvalidNNUEFileSize;

    try verify_integrity(nnue_data);
    try load_feature_layer(nnue_data);
    try load_all_fc_layers(nnue_data);
    std.debug.print("NNUE file loaded: {s}\n", .{NNUE_FILE});
}

fn orient(sq: u6, c: Color) u6 {
    return if (c == Color.White) sq else sq ^ 0x38;
}

inline fn make_index_from_bases(oriented_sq: u6, piece_base: usize, king_base: usize) usize {
    return king_base + piece_base + @as(usize, oriented_sq);
}

fn make_index(sq: u6, pc: u4, ksq: u6, color: Color) usize {
    return @as(usize, orient(sq, color)) +
        PieceToIndex[color.toU4()][@as(usize, @intCast(pc))] +
        NUM_PLANES_REAL * @as(usize, @intCast(ksq));
}

// pub fn refresh_accumulator_side(pos: Position, accumulator: *Accumulator, comptime c: Color) void {
//     var bitboard = pos.piece_bb[position.Piece.make_piece(c, PieceType.King).toU4()];
//     const kingSquare = bb.pop_lsb(&bitboard);
//     const orientedKingSquare = orient(kingSquare, c);

//     std.mem.copyForwards(i16, accumulator.accumulation[c.toU4()][0..], &ft_bs);

//     // Iterate over all pieces of the given color
//     for (Piece.WHITE_PAWN.toU4()..Piece.BLACK_KING.toU4()) |pc| {
//         //if (pc >= Piece.WHITE_KING.toU4() and pc < Piece.BLACK_PAWN.toU4()) continue;
//         if (pc == Piece.WHITE_KING.toU4()) continue;

//         bitboard = pos.piece_bb[pc];
//         const ppc = @as(u4, @intCast(pc));

//         while (bitboard != 0) {
//             const square = bb.pop_lsb(&bitboard);

//             // Compute index for the piece
//             const index = make_index(square, ppc, orientedKingSquare, c);

//             // Update accumulator with weights
//             const offset = FT_HALF_DIM * index;

//             // for (0..FT_HALF_DIM) |j| {
//             //     accumulator.accumulation[c.toU4()][j] += ft_ws[offset + j];
//             // }
//             var j: usize = 0;
//             while (j + 16 <= FT_HALF_DIM) : (j += 16) {
//                 const acc_slice = accumulator.accumulation[c.toU4()][j..][0..16];
//                 const ws_slice = ft_ws[offset + j ..][0..16];
//                 const acc_vec: @Vector(16, i16) = acc_slice.*;
//                 const ws_vec: @Vector(16, i16) = ws_slice.*;
//                 (accumulator.accumulation[c.toU4()][j..][0..16]).* = acc_vec + ws_vec;
//             }
//         }
//     }
// }

pub fn refresh_accumulator_side(pos: *const Position, accumulator: *Accumulator, comptime c: Color) void {
    const c_index = c.toU4();
    var bitboard = pos.piece_bb[position.Piece.make_piece(c, PieceType.King).toU4()];
    const kingSquare = bb.pop_lsb(&bitboard);
    const orientedKingSquare = OrientedSquare[c_index][kingSquare];
    const king_base = KingBucketBase[orientedKingSquare];
    const Vec16I16 = @Vector(16, i16);
    var i: usize = 0;
    while (i < FT_HALF_DIM) : (i += 16) {
        const bias_vec: Vec16I16 = ft_bs[i..][0..16].*;
        accumulator.accumulation[c_index][i..][0..16].* = bias_vec;
    }

    // HalfKAv2: all pieces including kings; empty bitboards (pc=6,7) skip naturally
    for (Piece.WHITE_PAWN.toU4()..Piece.BLACK_KING.toU4() + 1) |pc| {
        bitboard = pos.piece_bb[pc];
        const piece_base = PieceToIndex[c_index][pc];

        while (bitboard != 0) {
            const square = bb.pop_lsb(&bitboard);
            const index = make_index_from_bases(OrientedSquare[c_index][square], piece_base, king_base);
            const offset = FT_HALF_DIM * index;

            i = 0;
            while (i < FT_HALF_DIM) : (i += 16) {
                const acc_vec: Vec16I16 = accumulator.accumulation[c_index][i..][0..16].*;
                const ws_vec: Vec16I16 = ft_ws[offset + i ..][0..16].*;
                accumulator.accumulation[c_index][i..][0..16].* = acc_vec + ws_vec;
            }
        }
    }
}

pub fn refresh_accumulator(pos: *const Position) Accumulator {
    var accumulator = Accumulator{
        .computed_accumulation = false,
        .computed_score = false,
    };

    refresh_accumulator_side(pos, &accumulator, Color.White);
    refresh_accumulator_side(pos, &accumulator, Color.Black);

    accumulator.computed_accumulation = true;

    return accumulator;
}

inline fn apply_feature_delta(
    accumulation: *[L1]i16,
    piece_base: usize,
    from: ?u6,
    to: ?u6,
    king_base: usize,
    comptime c_index: usize,
) void {
    const Vec16I16 = @Vector(16, i16);

    if (from) |sq| {
        const index = make_index_from_bases(OrientedSquare[c_index][sq], piece_base, king_base);
        const offset = FT_HALF_DIM * index;
        var j: usize = 0;
        while (j < FT_HALF_DIM) : (j += 16) {
            const acc_vec: Vec16I16 = accumulation[j..][0..16].*;
            const ws_vec: Vec16I16 = ft_ws[offset + j ..][0..16].*;
            accumulation[j..][0..16].* = acc_vec - ws_vec;
        }
    }

    if (to) |sq| {
        const index = make_index_from_bases(OrientedSquare[c_index][sq], piece_base, king_base);
        const offset = FT_HALF_DIM * index;
        var j: usize = 0;
        while (j < FT_HALF_DIM) : (j += 16) {
            const acc_vec: Vec16I16 = accumulation[j..][0..16].*;
            const ws_vec: Vec16I16 = ft_ws[offset + j ..][0..16].*;
            accumulation[j..][0..16].* = acc_vec + ws_vec;
        }
    }
}

inline fn incremental_update_side(
    pos: *Position,
    accumulator: *Accumulator,
    prev_accu: *const Accumulator,
    dp: *const DeltaPieces,
    comptime c: Color,
) void {
    const c_index = c.toU4();
    const king_index = if (c == .White) Piece.WHITE_KING.toU4() else Piece.BLACK_KING.toU4();

    inline for (0..3) |i| {
        if (i < dp.count and dp.pieces[i] == king_index) {
            if (enable_debug_stats) debug_stats.king_refreshes[c_index] += 1;
            record_king_refresh_cause(pos.history[pos.game_ply].move);
            refresh_accumulator_side(pos, accumulator, c);
            return;
        }
    }

    if (enable_debug_stats) debug_stats.incremental_side_updates[c_index] += 1;
    var bitboard = pos.piece_bb[position.Piece.make_piece(c, PieceType.King).toU4()];
    const kingSquare = bb.pop_lsb(&bitboard);
    const king_base = KingBucketBase[OrientedSquare[c_index][kingSquare]];
    const accumulation = &accumulator.accumulation[c_index];
    const prev_accumulation = &prev_accu.accumulation[c_index];
    const Vec16I16 = @Vector(16, i16);

    // Collect weight row base offsets for all sub (from-square) and add (to-square) operations.
    // These are loop-invariant, computed once here before the hot YMM loop below.
    var sub_off: [3]usize = undefined;
    var add_off: [3]usize = undefined;
    var n_sub: usize = 0;
    var n_add: usize = 0;
    for (0..dp.count) |i| {
        const pi = PieceToIndex[c_index][dp.pieces[i]];
        if (dp.from[i]) |sq| {
            sub_off[n_sub] = FT_HALF_DIM * make_index_from_bases(OrientedSquare[c_index][sq], pi, king_base);
            n_sub += 1;
        }
        if (dp.to[i]) |sq| {
            add_off[n_add] = FT_HALF_DIM * make_index_from_bases(OrientedSquare[c_index][sq], pi, king_base);
            n_add += 1;
        }
    }

    // Fused single-pass: reads prev_accumulation directly instead of copy-then-modify,
    // cutting memory traffic by ~50% for the two common cases (quiet moves, captures).
    switch (n_sub * 4 + n_add) {
        1 * 4 + 1 => { // quiet move or promotion without capture
            var j: usize = 0;
            while (j < FT_HALF_DIM) : (j += 16) {
                const v: Vec16I16 = prev_accumulation[j..][0..16].*;
                const s: Vec16I16 = ft_ws[sub_off[0] + j ..][0..16].*;
                const a: Vec16I16 = ft_ws[add_off[0] + j ..][0..16].*;
                accumulation[j..][0..16].* = (v - s) + a;
            }
        },
        2 * 4 + 1 => { // capture, en passant, or capture promotion
            var j: usize = 0;
            while (j < FT_HALF_DIM) : (j += 16) {
                var v: Vec16I16 = prev_accumulation[j..][0..16].*;
                v = v - @as(Vec16I16, ft_ws[sub_off[0] + j ..][0..16].*);
                v = v - @as(Vec16I16, ft_ws[sub_off[1] + j ..][0..16].*);
                v = v + @as(Vec16I16, ft_ws[add_off[0] + j ..][0..16].*);
                accumulation[j..][0..16].* = v;
            }
        },
        else => { // fallback for rare cases (castle partial, special promotions, etc.)
            std.mem.copyForwards(i16, accumulation[0..], prev_accumulation[0..]);
            for (sub_off[0..n_sub]) |off| {
                var j: usize = 0;
                while (j < FT_HALF_DIM) : (j += 16) {
                    accumulation[j..][0..16].* = @as(Vec16I16, accumulation[j..][0..16].*) - @as(Vec16I16, ft_ws[off + j ..][0..16].*);
                }
            }
            for (add_off[0..n_add]) |off| {
                var j: usize = 0;
                while (j < FT_HALF_DIM) : (j += 16) {
                    accumulation[j..][0..16].* = @as(Vec16I16, accumulation[j..][0..16].*) + @as(Vec16I16, ft_ws[off + j ..][0..16].*);
                }
            }
        },
    }
}

/// Prefetch FT weight rows that will be needed for the upcoming incremental_update.
/// Call before pos.play() to hide L3 latency behind other search work.
/// For quiet moves: 2 rows per side = 4 prefetches.
/// For captures: 3 rows per side = 6 prefetches.
/// King moves skip prefetch (they trigger a full accumulator refresh).
pub fn prefetch_ft_update(pos: *const Position, piece: Piece, move: Move) void {
    if (piece.type_of() == PieceType.King) return;

    const piece_u4 = piece.toU4();
    const from = move.from;
    const to = move.to;
    const is_std_capture = move.flags == MoveFlags.CAPTURE;
    const captured_u4: u4 = if (is_std_capture) pos.board[to].toU4() else 0;

    inline for (0..2) |c_index| {
        const king_u4: u4 = if (c_index == 0) Piece.WHITE_KING.toU4() else Piece.BLACK_KING.toU4();
        const king_bb = pos.piece_bb[king_u4];
        const king_sq = bb.get_ls1b_index(king_bb);
        const king_base = KingBucketBase[OrientedSquare[c_index][king_sq]];
        const piece_base = PieceToIndex[c_index][piece_u4];

        @prefetch(&ft_ws[FT_HALF_DIM * (king_base + piece_base + OrientedSquare[c_index][from])], .{ .rw = .read, .locality = 2, .cache = .data });
        @prefetch(&ft_ws[FT_HALF_DIM * (king_base + piece_base + OrientedSquare[c_index][to])], .{ .rw = .read, .locality = 2, .cache = .data });

        if (is_std_capture) {
            const cap_base = PieceToIndex[c_index][captured_u4];
            @prefetch(&ft_ws[FT_HALF_DIM * (king_base + cap_base + OrientedSquare[c_index][to])], .{ .rw = .read, .locality = 2, .cache = .data });
        }
    }
}

pub fn incremental_update(pos: *Position) void {
    const accumulator: *Accumulator = &pos.history[pos.game_ply].accumulator;
    if (enable_debug_stats) debug_stats.incremental_calls += 1;
    if (accumulator.computed_accumulation == true) {
        if (enable_debug_stats) debug_stats.already_computed += 1;
        return;
    }

    if (pos.game_ply == 0) {
        // No history available, perform full refresh
        if (enable_debug_stats) debug_stats.full_refresh_gameply0 += 1;
        accumulator.* = refresh_accumulator(pos);
        return;
    }

    const prev_accu = &pos.history[pos.game_ply - 1].accumulator;
    if (!prev_accu.computed_accumulation) {
        // Previous accumulator invalid, fallback to full refresh
        if (enable_debug_stats) debug_stats.full_refresh_prev_invalid += 1;
        accumulator.* = refresh_accumulator(pos);
        return;
    }

    const dp: *DeltaPieces = &pos.delta;
    if (dp.count == 0) { // we have null move, so we can just copy the accumulator
        if (enable_debug_stats) debug_stats.null_move_copies += 1;
        std.mem.copyForwards(i16, accumulator.accumulation[0][0..], prev_accu.accumulation[0][0..]);
        std.mem.copyForwards(i16, accumulator.accumulation[1][0..], prev_accu.accumulation[1][0..]);
        accumulator.computed_accumulation = true;
        return;
    }

    incremental_update_side(pos, accumulator, prev_accu, dp, .White);
    incremental_update_side(pos, accumulator, prev_accu, dp, .Black);

    accumulator.computed_accumulation = true;
}

pub fn load_all_fc_layers(nnue_data: []u8) !void {
    var offset: usize = NN_START + 4; // skip FC_HASH
    for (0..N_LS_BUCKETS) |b| {
        for (0..L1_DIM) |i| {
            l1_biases[b][i] = read_bias(nnue_data, offset);
            offset += @sizeOf(i32);
        }
        for (0..L1_DIM) |d| {
            for (0..L1_SIZE) |s| {
                l1_weights[b][d * L1_SIZE + s] = read_weight(nnue_data, offset);
                offset += @sizeOf(i8);
            }
        }
        for (0..L2_DIM) |i| {
            l2_biases[b][i] = read_bias(nnue_data, offset);
            offset += @sizeOf(i32);
        }
        for (0..L2_DIM) |d| {
            for (0..L2_SIZE) |s| {
                l2_weights[b][d * L2_SIZE + s] = read_weight(nnue_data, offset);
                offset += @sizeOf(i8);
            }
        }
        for (0..OUT_DIM) |i| {
            out_biases[b][i] = read_bias(nnue_data, offset);
            offset += @sizeOf(i32);
        }
        for (0..OUT_DIM) |d| {
            for (0..OUT_SIZE) |s| {
                out_weights[b][s * OUT_DIM + d] = read_weight(nnue_data, offset);
                offset += @sizeOf(i8);
            }
        }
        psqt_biases[b] = read_bias(nnue_data, offset);
        offset += @sizeOf(i32);
        for (0..FT_OUT_DIM) |i| {
            psqt_weights[b][i] = read_weight(nnue_data, offset);
            offset += @sizeOf(i8);
        }
    }
}

fn propagate(
    input: []u8,
    biases: []const i32,
    weights: []const i8,
) i32 {
    var sum: i32 = biases[0];
    comptime var i = 0;
    inline while (i < 16) : (i += 1) {
        sum += @as(i32, input[i]) * @as(i32, weights[i]);
    }
    return sum;
}

fn transform(
    curr_accu: Accumulator,
    comptime player: Color,
    output: []u8,
) void {
    //std.debug.assert(output.len == FT_OUT_DIM);

    const Vec = @Vector(16, i16);
    const VecU8 = @Vector(16, u8);

    const zero = @as(Vec, @splat(0));
    const max127 = @as(Vec, @splat(@as(i16, 127)));

    const accumulation = &curr_accu.accumulation;
    //const p_idx = player.toU4();
    const p_idx = if (player == Color.White) Color.White.toU4() else Color.Black.toU4();

    //const opp_idx = player.change_side().toU4();
    const opp_idx = if (player == Color.White) Color.Black.toU4() else Color.White.toU4();

    var i: usize = 0;
    //comptime var i = 0;
    while (i + 16 <= FT_HALF_DIM) : (i += 16) {
        const v1: Vec = accumulation[p_idx][i..][0..16].*;
        const v2: Vec = accumulation[opp_idx][i..][0..16].*;

        const c1 = @min(@max(v1, zero), max127);
        const c2 = @min(@max(v2, zero), max127);
        output[i..][0..16].* = @as(VecU8, @intCast(c1));
        output[FT_HALF_DIM + i ..][0..16].* = @as(VecU8, @intCast(c2));
    }
}

const use_avx_vnni = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avxvnni);

// NNUE activations are clipped to 0..127. Each adjacent pair therefore
// fits in i16 even for weights -128 or 127, so VPMADDUBSW does not saturate.
// VPMADDWD then sums pairs into the same eight i32 lanes as VPDPBUSD.
inline fn dot_product_avx2(acc: @Vector(8, i32), a: @Vector(32, u8), b: @Vector(32, i8)) @Vector(8, i32) {
    const pairs = asm ("vpmaddubsw %[b], %[a], %[out]"
        : [out] "=x" (-> @Vector(16, i16)),
        : [a] "x" (a),
          [b] "x" (b),
    );
    const sums = asm ("vpmaddwd %[ones], %[pairs], %[out]"
        : [out] "=x" (-> @Vector(8, i32)),
        : [pairs] "x" (pairs),
          [ones] "x" (@as(@Vector(16, i16), @splat(1))),
    );
    return acc + sums;
}

inline fn vpdpbusd_vex(acc: @Vector(8, i32), a: @Vector(32, u8), b: @Vector(32, i8)) @Vector(8, i32) {
    if (comptime !use_avx_vnni) return dot_product_avx2(acc, a, b);
    return asm volatile ("{vex} vpdpbusd %[b], %[a], %[acc]"
        : [acc] "=x" (-> @Vector(8, i32)),
        : [init] "0" (acc),
          [a] "x" (a),
          [b] "x" (b),
    );
}

// VPDPBUSD with weight loaded directly from memory (no register needed for weight).
// This frees a YMM register, allowing all 8 input chunks to stay in registers simultaneously.
inline fn vpdpbusd_mem(acc: @Vector(8, i32), a: @Vector(32, u8), b_ptr: [*]const i8) @Vector(8, i32) {
    if (comptime !use_avx_vnni) return dot_product_avx2(acc, a, b_ptr[0..32].*);
    return asm volatile ("{vex} vpdpbusd (%[b]), %[a], %[acc]"
        : [acc] "=x" (-> @Vector(8, i32)),
        : [init] "0" (acc),
          [a] "x" (a),
          [b] "r" (b_ptr),
    );
}

inline fn affine(
    input: []const u8,
    output: []u8,
    biases: []const i32,
    weights: []const i8,
    comptime input_len: usize,
    comptime output_len: usize,
) void {
    if (comptime input_len == 256 and output_len % 8 == 0) {
        // Optimal L1 path: preload all 8 input chunks into 8 YMM registers (loop-invariant),
        // use 8 accumulator YMMs for 8-way ILP, and load weights via memory operand.
        // All 16 YMM registers are used: 8 for input + 8 for accumulators. No weight register.
        const x0: @Vector(32, u8) = input[0..][0..32].*;
        const x1: @Vector(32, u8) = input[32..][0..32].*;
        const x2: @Vector(32, u8) = input[64..][0..32].*;
        const x3: @Vector(32, u8) = input[96..][0..32].*;
        const x4: @Vector(32, u8) = input[128..][0..32].*;
        const x5: @Vector(32, u8) = input[160..][0..32].*;
        const x6: @Vector(32, u8) = input[192..][0..32].*;
        const x7: @Vector(32, u8) = input[224..][0..32].*;

        var out_block: usize = 0;
        while (out_block < output_len) : (out_block += 8) {
            var a0: @Vector(8, i32) = @splat(0);
            var a1: @Vector(8, i32) = @splat(0);
            var a2: @Vector(8, i32) = @splat(0);
            var a3: @Vector(8, i32) = @splat(0);
            var a4: @Vector(8, i32) = @splat(0);
            var a5: @Vector(8, i32) = @splat(0);
            var a6: @Vector(8, i32) = @splat(0);
            var a7: @Vector(8, i32) = @splat(0);
            const wp = weights.ptr + out_block * input_len;
            comptime var k: usize = 0;
            inline while (k < 8) : (k += 1) {
                const xk: @Vector(32, u8) = switch (k) {
                    0 => x0,
                    1 => x1,
                    2 => x2,
                    3 => x3,
                    4 => x4,
                    5 => x5,
                    6 => x6,
                    else => x7,
                };
                a0 = vpdpbusd_mem(a0, xk, wp + 0 * 256 + k * 32);
                a1 = vpdpbusd_mem(a1, xk, wp + 1 * 256 + k * 32);
                a2 = vpdpbusd_mem(a2, xk, wp + 2 * 256 + k * 32);
                a3 = vpdpbusd_mem(a3, xk, wp + 3 * 256 + k * 32);
                a4 = vpdpbusd_mem(a4, xk, wp + 4 * 256 + k * 32);
                a5 = vpdpbusd_mem(a5, xk, wp + 5 * 256 + k * 32);
                a6 = vpdpbusd_mem(a6, xk, wp + 6 * 256 + k * 32);
                a7 = vpdpbusd_mem(a7, xk, wp + 7 * 256 + k * 32);
            }
            inline for ([8]@Vector(8, i32){ a0, a1, a2, a3, a4, a5, a6, a7 }, 0..) |acc, j| {
                var s = biases[out_block + j] + @reduce(.Add, acc);
                s = std.math.clamp(s >> 6, 0, 127);
                output[out_block + j] = @intCast(s);
            }
        }
    } else if (comptime input_len >= 32 and input_len % 32 == 0 and output_len % 8 == 0) {
        // 8-way tiled VPDPBUSD for other input sizes
        comptime var out_block: usize = 0;
        inline while (out_block < output_len) : (out_block += 8) {
            var a0: @Vector(8, i32) = @splat(0);
            var a1: @Vector(8, i32) = @splat(0);
            var a2: @Vector(8, i32) = @splat(0);
            var a3: @Vector(8, i32) = @splat(0);
            var a4: @Vector(8, i32) = @splat(0);
            var a5: @Vector(8, i32) = @splat(0);
            var a6: @Vector(8, i32) = @splat(0);
            var a7: @Vector(8, i32) = @splat(0);
            var i: usize = 0;
            while (i + 32 <= input_len) : (i += 32) {
                const x: @Vector(32, u8) = input[i..][0..32].*;
                a0 = vpdpbusd_vex(a0, x, weights[(out_block + 0) * input_len + i ..][0..32].*);
                a1 = vpdpbusd_vex(a1, x, weights[(out_block + 1) * input_len + i ..][0..32].*);
                a2 = vpdpbusd_vex(a2, x, weights[(out_block + 2) * input_len + i ..][0..32].*);
                a3 = vpdpbusd_vex(a3, x, weights[(out_block + 3) * input_len + i ..][0..32].*);
                a4 = vpdpbusd_vex(a4, x, weights[(out_block + 4) * input_len + i ..][0..32].*);
                a5 = vpdpbusd_vex(a5, x, weights[(out_block + 5) * input_len + i ..][0..32].*);
                a6 = vpdpbusd_vex(a6, x, weights[(out_block + 6) * input_len + i ..][0..32].*);
                a7 = vpdpbusd_vex(a7, x, weights[(out_block + 7) * input_len + i ..][0..32].*);
            }
            inline for ([8]@Vector(8, i32){ a0, a1, a2, a3, a4, a5, a6, a7 }, 0..) |acc, k| {
                var s = biases[out_block + k] + @reduce(.Add, acc);
                s = std.math.clamp(s >> 6, 0, 127);
                output[out_block + k] = @intCast(s);
            }
        }
    } else if (comptime input_len >= 32 and input_len % 32 == 0) {
        // Non-tiled VPDPBUSD path (for output_len not divisible by 8)
        comptime var out_idx: usize = 0;
        inline while (out_idx < output_len) : (out_idx += 1) {
            var vec_sum: @Vector(8, i32) = @splat(0);
            const w_base = comptime out_idx * input_len;
            var i: usize = 0;
            while (i + 32 <= input_len) : (i += 32) {
                const x_chunk: @Vector(32, u8) = input[i..][0..32].*;
                const w_chunk: @Vector(32, i8) = weights[w_base + i ..][0..32].*;
                vec_sum = vpdpbusd_vex(vec_sum, x_chunk, w_chunk);
            }
            var sum = biases[out_idx] + @reduce(.Add, vec_sum);
            sum = std.math.clamp(sum >> 6, 0, 127);
            output[out_idx] = @intCast(sum);
        }
    } else {
        // Fallback for inputs not divisible by 32 (e.g. affine_l2 with 16 inputs).
        comptime var out_idx: usize = 0;
        inline while (out_idx < output_len) : (out_idx += 1) {
            var sum = biases[out_idx];
            var vec_sum: @Vector(16, i32) = @splat(@as(i32, 0));
            var i: usize = 0;
            while (i + 16 <= input_len) : (i += 16) {
                const w_base = out_idx * input_len + i;
                const w_vec: @Vector(16, i32) = @as(@Vector(16, i32), weights[w_base..][0..16].*);
                const x_vec: @Vector(16, i32) = input[i..][0..16].*;
                vec_sum += x_vec * w_vec;
            }
            sum += @reduce(.Add, vec_sum);
            sum = std.math.clamp(sum >> 6, 0, 127);
            output[out_idx] = @intCast(sum);
        }
    }
}

// pub fn evaluate(curr_accu: Accumulator, comptime player: Color) i32 {
//     const FV_SCALE = 16;

//     var input: [FT_OUT_DIM]u8 = undefined;
//     var l1_out: [L2]u8 = undefined;
//     var l2_out: [L2]u8 = undefined;

//     transform(curr_accu, player, &input);
//     affine(&input, &l1_out, &l1_biases, &l1_weights, FT_OUT_DIM, L1_DIM);
//     affine(&l1_out, &l2_out, &l2_biases, &l2_weights, L1_DIM, L2_DIM);

//     const out_value = propagate(&l2_out, &out_biases, &out_weights);
//     const ret = @divTrunc(out_value, FV_SCALE);
//     return @as(i32, @intCast(ret));
// }

pub fn get_layer_stack_bucket(pos: *const Position) usize {
    var all_pieces: u64 = 0;
    for (pos.piece_bb) |bb_val| all_pieces |= bb_val;
    const piece_count: usize = @popCount(all_pieces);
    return if (piece_count == 0) 0 else @min((piece_count - 1) / 4, N_LS_BUCKETS - 1);
}

pub fn evaluate(curr_accu: Accumulator, comptime player: Color, bucket: usize) i32 {
    const FV_SCALE = 16;

    var input: [FT_OUT_DIM]u8 align(32) = undefined;
    var l1_out: [L2]u8 align(32) = undefined;
    var l2_out: [L3]u8 align(32) = undefined;

    transform(curr_accu, player, &input);
    affine(&input, &l1_out, &l1_biases[bucket], &l1_weights[bucket], FT_OUT_DIM, L1_DIM);
    affine(&l1_out, &l2_out, &l2_biases[bucket], &l2_weights[bucket], L2_SIZE, L2_DIM);

    // Output layer dot product: 32 u8 × 32 i8 → i32 via VPDPBUSD (single pass)
    var out_acc: @Vector(8, i32) = @splat(0);
    {
        const out_x: @Vector(32, u8) = l2_out[0..32].*;
        const out_w: @Vector(32, i8) = out_weights[bucket][0..32].*;
        out_acc = vpdpbusd_vex(out_acc, out_x, out_w);
    }
    const sum: i32 = out_biases[bucket][0] + @reduce(.Add, out_acc);

    // PSQT dot product: 256 u8 × 256 i8 → i32 via 8 VPDPBUSD passes
    var psqt_vec: @Vector(8, i32) = @splat(0);
    comptime var j: usize = 0;
    inline while (j + 32 <= FT_OUT_DIM) : (j += 32) {
        const psqt_x: @Vector(32, u8) = input[j..][0..32].*;
        const psqt_w: @Vector(32, i8) = psqt_weights[bucket][j..][0..32].*;
        psqt_vec = vpdpbusd_vex(psqt_vec, psqt_x, psqt_w);
    }
    const psqt_sum: i32 = psqt_biases[bucket] + @reduce(.Add, psqt_vec);

    return @divTrunc(sum + psqt_sum, FV_SCALE);
}

fn print_microbench_result(writer: anytype, name: []const u8, total_ops: usize, nanos: u64, checksum: i64) !void {
    const ns_per_op = @as(f64, @floatFromInt(nanos)) / @as(f64, @floatFromInt(total_ops));
    const ops_per_sec = (@as(f64, @floatFromInt(total_ops)) * 1_000_000_000.0) / @as(f64, @floatFromInt(nanos));
    try writer.print("{s}: {d} ops, {d} ns total, {d:.2} ns/op, {d:.2} ops/s, checksum {d}\n", .{
        name,
        total_ops,
        nanos,
        ns_per_op,
        ops_per_sec,
        checksum,
    });
}

const MicrobenchPhase = enum {
    opening,
    middlegame,
    endgame,
};

fn phase_name(phase: MicrobenchPhase) []const u8 {
    return switch (phase) {
        .opening => "opening",
        .middlegame => "middlegame",
        .endgame => "endgame",
    };
}

pub fn microbench(allocator: std.mem.Allocator, iterations: usize, writer: anytype) !void {
    const fens = [_][]const u8{
        "r3k2r/pp1n1ppp/2pbpn2/q2p4/3P4/2N1PN2/PPQ1BPPP/R1B2RK1 w kq - 0 10",
        "2r2rk1/1p1bq3/p3p2p/3pPpp1/1P1Q4/P7/2P2PPP/2R1RBK1 b - - 0 1",
        "rnbq2k1/p1r2p1p/1p1p1Pp1/1BpPn1N1/P7/2P5/6PP/R1B1QRK1 w - - 0 1",
        "4r1k1/3b1p2/5qp1/1BPpn2p/7n/r3P1N1/2Q1RPPP/1R3NK1 b - - 0 1",
        "8/pp2r1k1/2p1p3/3pP2p/1P1P1P1P/P5KR/8/8 w - - 0 1",
        "5k2/7R/4P2p/5K2/p1r2P1p/8/8/8 b - - 0 1",
        "r2qrnk1/pp3ppb/3b1n1p/1Pp1p3/2P1P2N/P5P1/1B1NQPBP/R4RK1 w - - 0 1",
        "2rr2k1/1b3ppp/pb2p3/1p2P3/1P2BPnq/P1N3P1/1B2Q2P/R4R1K b - - 0 1",
    };
    const phases = [_]MicrobenchPhase{
        .opening,
        .middlegame,
        .middlegame,
        .middlegame,
        .endgame,
        .endgame,
        .opening,
        .middlegame,
    };

    const positions = try allocator.alloc(Position, fens.len);
    defer allocator.free(positions);
    const accumulators = try allocator.alloc(Accumulator, fens.len);
    defer allocator.free(accumulators);
    const transformed = try allocator.alignedAlloc([FT_OUT_DIM]u8, .fromByteUnits(32), fens.len);
    defer allocator.free(transformed);
    const l1_bufs = try allocator.alignedAlloc([L1_DIM]u8, .fromByteUnits(32), fens.len);
    defer allocator.free(l1_bufs);
    var opening_idx: [fens.len]usize = undefined;
    var middlegame_idx: [fens.len]usize = undefined;
    var endgame_idx: [fens.len]usize = undefined;
    var opening_count: usize = 0;
    var middlegame_count: usize = 0;
    var endgame_count: usize = 0;

    for (fens, 0..) |fen, idx| {
        positions[idx] = Position.new();
        try positions[idx].set(fen);
        accumulators[idx] = refresh_accumulator(&positions[idx]);

        if (positions[idx].side_to_play == .White) {
            transform(accumulators[idx], .White, &transformed[idx]);
        } else {
            transform(accumulators[idx], .Black, &transformed[idx]);
        }

        affine(&transformed[idx], &l1_bufs[idx], &l1_biases[0], &l1_weights[0], FT_OUT_DIM, L1_DIM);

        switch (phases[idx]) {
            .opening => {
                opening_idx[opening_count] = idx;
                opening_count += 1;
            },
            .middlegame => {
                middlegame_idx[middlegame_count] = idx;
                middlegame_count += 1;
            },
            .endgame => {
                endgame_idx[endgame_count] = idx;
                endgame_count += 1;
            },
        }
    }

    try writer.print("NNUE microbench: {d} positions x {d} iterations\n", .{ fens.len, iterations });

    const total_ops: usize = iterations * fens.len;

    var checksum: i64 = 0;
    var timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (0..positions.len) |idx| {
            const acc = refresh_accumulator(&positions[idx]);
            checksum += acc.accumulation[0][0] + acc.accumulation[1][0];
            std.mem.doNotOptimizeAway(acc);
        }
    }
    try print_microbench_result(writer, "refresh_accumulator", total_ops, timer.read(), checksum);

    const phase_runs = [_]struct {
        phase: MicrobenchPhase,
        idxs: []const usize,
    }{
        .{ .phase = .opening, .idxs = opening_idx[0..opening_count] },
        .{ .phase = .middlegame, .idxs = middlegame_idx[0..middlegame_count] },
        .{ .phase = .endgame, .idxs = endgame_idx[0..endgame_count] },
    };

    for (phase_runs) |phase_run| {
        checksum = 0;
        var phase_timer = try compat_timer.Timer.start();
        for (0..iterations) |_| {
            for (phase_run.idxs) |idx| {
                const acc = refresh_accumulator(&positions[idx]);
                checksum += acc.accumulation[0][0] + acc.accumulation[1][0];
                std.mem.doNotOptimizeAway(acc);
            }
        }
        var buf: [64]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "refresh_accumulator_{s}", .{phase_name(phase_run.phase)});
        try print_microbench_result(writer, label, iterations * phase_run.idxs.len, phase_timer.read(), checksum);
    }

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (positions, 0..) |pos, idx| {
            var out: [FT_OUT_DIM]u8 align(32) = undefined;
            if (pos.side_to_play == .White) {
                transform(accumulators[idx], .White, &out);
            } else {
                transform(accumulators[idx], .Black, &out);
            }
            checksum += out[(idx * 17) % FT_OUT_DIM];
            std.mem.doNotOptimizeAway(out);
        }
    }
    try print_microbench_result(writer, "transform", total_ops, timer.read(), checksum);

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (transformed) |input| {
            var out: [L1_DIM]u8 align(32) = undefined;
            affine(&input, &out, &l1_biases[0], &l1_weights[0], FT_OUT_DIM, L1_DIM);
            checksum += out[3] + out[11];
            std.mem.doNotOptimizeAway(out);
        }
    }
    try print_microbench_result(writer, "affine_l1", total_ops, timer.read(), checksum);

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (l1_bufs) |input| {
            var out: [L2_DIM]u8 align(32) = undefined;
            affine(&input, &out, &l2_biases[0], &l2_weights[0], L2_SIZE, L2_DIM);
            checksum += out[5] + out[13];
            std.mem.doNotOptimizeAway(out);
        }
    }
    try print_microbench_result(writer, "affine_l2", total_ops, timer.read(), checksum);

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (0..positions.len) |idx| {
            const bucket = get_layer_stack_bucket(&positions[idx]);
            const score = if (positions[idx].side_to_play == .White)
                evaluate(accumulators[idx], .White, bucket)
            else
                evaluate(accumulators[idx], .Black, bucket);
            checksum += score;
            std.mem.doNotOptimizeAway(score);
        }
    }
    try print_microbench_result(writer, "evaluate", total_ops, timer.read(), checksum);

    // incremental_update is the actual hot per-node NNUE call during search
    // refresh_accumulator above only fires on king moves. Benchmark the two
    // common fused paths in incremental_update_side directly (quiet: 1 sub +
    // 1 add; capture: 2 sub + 1 add); square/piece values below don't need to
    // reflect a legal move, since incremental_update_side only ever indexes
    // ft_ws with them and never consults pos.piece_bb.
    var quiet_dp: DeltaPieces = .{};
    quiet_dp.move_piece_quiet(Piece.WHITE_KNIGHT, 6, 21);
    var capture_dp: DeltaPieces = .{};
    capture_dp.move_piece(Piece.WHITE_KNIGHT, Piece.BLACK_BISHOP, 21, 36);

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (0..positions.len) |idx| {
            var acc: Accumulator = .{};
            incremental_update_side(&positions[idx], &acc, &accumulators[idx], &quiet_dp, .White);
            incremental_update_side(&positions[idx], &acc, &accumulators[idx], &quiet_dp, .Black);
            checksum += acc.accumulation[0][0] + acc.accumulation[1][0];
            std.mem.doNotOptimizeAway(acc);
        }
    }
    try print_microbench_result(writer, "incremental_update_quiet", total_ops, timer.read(), checksum);

    checksum = 0;
    timer = try compat_timer.Timer.start();
    for (0..iterations) |_| {
        for (0..positions.len) |idx| {
            var acc: Accumulator = .{};
            incremental_update_side(&positions[idx], &acc, &accumulators[idx], &capture_dp, .White);
            incremental_update_side(&positions[idx], &acc, &accumulators[idx], &capture_dp, .Black);
            checksum += acc.accumulation[0][0] + acc.accumulation[1][0];
            std.mem.doNotOptimizeAway(acc);
        }
    }
    try print_microbench_result(writer, "incremental_update_capture", total_ops, timer.read(), checksum);
}

test "NNUE AVX2 and selected dot products match scalar clipped activations" {
    for (0..260) |iteration| {
        var input: [32]u8 = undefined;
        var weights: [32]i8 = undefined;
        for (0..32) |i| {
            input[i] = if (iteration >= 256) 127 else @intCast((iteration * 13 + i * 37) % 128);
            weights[i] = if (iteration == 256) -128 else if (iteration == 257) 127 else @intCast(@as(i32, @intCast((iteration * 29 + i * 71) % 256)) - 128);
        }
        const initial: @Vector(8, i32) = @splat(37);
        const fallback = dot_product_avx2(initial, input, weights);
        const selected = vpdpbusd_vex(initial, input, weights);
        const memory = vpdpbusd_mem(initial, input, &weights);
        for (0..8) |lane| {
            var expected: i32 = 37;
            for (0..4) |j| {
                const i = lane * 4 + j;
                expected += @as(i32, input[i]) * @as(i32, weights[i]);
            }
            try std.testing.expectEqual(expected, fallback[lane]);
            try std.testing.expectEqual(expected, selected[lane]);
            try std.testing.expectEqual(expected, memory[lane]);
        }
    }
}
