const std = @import("std");
const uci = @import("uci.zig");
const datagen = @import("datagen.zig");
const tuner = @import("tuner.zig");
const nnue = @import("nnue.zig");
const test_suite = @import("test_suite.zig");
const movescorer = @import("movescorer.zig");
const attacks = @import("attacks.zig");
const zobrist = @import("zobrist.zig");
const evaluation = @import("evaluation.zig");
const search = @import("search.zig");

const tune: bool = false;

pub fn main() !void {
    // Required before any Position.set() call (attacks tables for move
    // generation, zobrist keys for hashing, HCE PST tables for the classical
    // eval that Position.set() unconditionally maintains alongside NNUE).
    // uci_loop()/bench()/perft_test() already do this internally, so this is
    // only load-bearing for the standalone microbench CLI modes below, but is
    // harmless to repeat
    attacks.initialise_all_databases();
    zobrist.initialise_zobrist_keys();
    evaluation.init_eval();

    const allocator = std.heap.c_allocator;
    var bench: bool = false;
    var use_nnue: bool = true;
    var perft_test: bool = false;
    var self_test: bool = false;
    var nnue_stats: bool = false;
    var nnue_microbench: bool = false;
    var see_microbench: bool = false;
    var bench_depth: u32 = 12;
    var nnue_microbench_iterations: usize = 100000;
    var see_microbench_iterations: usize = 100000;
    var do_datagen: bool = false;
    var dg_cfg: datagen.GenConfig = .{};

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var i: usize = 1;
    while (i < args.len) {
        if (std.mem.eql(u8, args[i], "bench")) {
            bench = true;
            use_nnue = true;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(u32, args[i + 1], 10)) |depth| {
                    bench_depth = depth;
                    i += 1;
                } else |_| {}
            }
        } else if (std.mem.eql(u8, args[i], "benchhce")) {
            bench = true;
            use_nnue = false;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(u32, args[i + 1], 10)) |depth| {
                    bench_depth = depth;
                    i += 1;
                } else |_| {}
            }
        } else if (std.mem.eql(u8, args[i], "perft")) {
            perft_test = true;
        } else if (std.mem.eql(u8, args[i], "selftest")) {
            self_test = true;
        } else if (std.mem.eql(u8, args[i], "nnuestats")) {
            nnue_stats = true;
        } else if (std.mem.eql(u8, args[i], "nnuemicrobench")) {
            nnue_microbench = true;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(usize, args[i + 1], 10)) |iters| {
                    nnue_microbench_iterations = iters;
                    i += 1;
                } else |_| {}
            }
        } else if (std.mem.eql(u8, args[i], "seemicrobench")) {
            see_microbench = true;
            if (i + 1 < args.len) {
                if (std.fmt.parseInt(usize, args[i + 1], 10)) |iters| {
                    see_microbench_iterations = iters;
                    i += 1;
                } else |_| {}
            }
        } else if (std.mem.eql(u8, args[i], "datagen")) {
            do_datagen = true;
            var j: usize = i + 1;
            while (j < args.len) : (j += 1) {
                const a = args[j];
                if (std.mem.eql(u8, a, "games") and j + 1 < args.len) {
                    dg_cfg.games = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.games;
                    j += 1;
                } else if (std.mem.eql(u8, a, "filename") and j + 1 < args.len) {
                    dg_cfg.filename = args[j + 1];
                    j += 1;
                } else if (std.mem.eql(u8, a, "depth") and j + 1 < args.len) {
                    dg_cfg.best_depth = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.best_depth;
                    j += 1;
                } else if (std.mem.eql(u8, a, "plies") and j + 1 < args.len) {
                    dg_cfg.max_plies = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.max_plies;
                    j += 1;
                } else if (std.mem.eql(u8, a, "random") and j + 2 < args.len) {
                    dg_cfg.first_random = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.first_random;
                    dg_cfg.next_mixed = std.fmt.parseInt(usize, args[j + 2], 10) catch dg_cfg.next_mixed;
                    j += 2;
                } else if (std.mem.eql(u8, a, "debug")) {
                    dg_cfg.debug = true;
                } else if (std.mem.eql(u8, a, "strict")) {
                    dg_cfg.strict = true;
                } else if (std.mem.eql(u8, a, "skipnoisy")) {
                    dg_cfg.skip_noisy = true;
                } else if (std.mem.eql(u8, a, "random_min_ply") and j + 1 < args.len) {
                    dg_cfg.random_min_ply = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.random_min_ply;
                    j += 1;
                } else if (std.mem.eql(u8, a, "random_50_ply") and j + 1 < args.len) {
                    dg_cfg.random_50_ply = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.random_50_ply;
                    j += 1;
                } else if (std.mem.eql(u8, a, "random_10_ply") and j + 1 < args.len) {
                    dg_cfg.random_10_ply = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.random_10_ply;
                    j += 1;
                } else if (std.mem.eql(u8, a, "random_move_count") and j + 1 < args.len) {
                    dg_cfg.random_move_count = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.random_move_count;
                    j += 1;
                } else if (std.mem.eql(u8, a, "save_min_ply") and j + 1 < args.len) {
                    dg_cfg.save_min_ply = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.save_min_ply;
                    j += 1;
                } else if (std.mem.eql(u8, a, "save_max_ply") and j + 1 < args.len) {
                    dg_cfg.save_max_ply = std.fmt.parseInt(usize, args[j + 1], 10) catch dg_cfg.save_max_ply;
                    j += 1;
                } else if (std.mem.eql(u8, a, "draw_movenumber") and j + 1 < args.len) {
                    dg_cfg.draw_movenumber = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.draw_movenumber;
                    j += 1;
                } else if (std.mem.eql(u8, a, "draw_movecount") and j + 1 < args.len) {
                    dg_cfg.draw_movecount = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.draw_movecount;
                    j += 1;
                } else if (std.mem.eql(u8, a, "draw_score") and j + 1 < args.len) {
                    dg_cfg.draw_score = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.draw_score;
                    j += 1;
                } else if (std.mem.eql(u8, a, "resign_movecount") and j + 1 < args.len) {
                    dg_cfg.resign_movecount = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.resign_movecount;
                    j += 1;
                } else if (std.mem.eql(u8, a, "resign_score") and j + 1 < args.len) {
                    dg_cfg.resign_score = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.resign_score;
                    j += 1;
                } else if (std.mem.eql(u8, a, "max_moves") and j + 1 < args.len) {
                    dg_cfg.max_moves = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.max_moves;
                    j += 1;
                } else if (std.mem.eql(u8, a, "adjudicate_draws_by_insufficient_mating_material") and j + 1 < args.len) {
                    dg_cfg.adjudicate_draws_by_insufficient_mating_material = std.ascii.eqlIgnoreCase(args[j + 1], "true");
                    j += 1;
                } else if (std.mem.eql(u8, a, "full_game")) {
                    dg_cfg.full_game = true;
                } else if (std.mem.eql(u8, a, "eval") and j + 1 < args.len) {
                    const mode = args[j + 1];
                    if (std.ascii.eqlIgnoreCase(mode, "hce")) {
                        dg_cfg.eval_mode = datagen.EvalMode.HCE;
                    } else {
                        dg_cfg.eval_mode = datagen.EvalMode.NNUE;
                    }
                    j += 1;
                } else if (std.mem.eql(u8, a, "format") and j + 1 < args.len) {
                    const fmt = args[j + 1];
                    if (std.ascii.eqlIgnoreCase(fmt, "binhce")) {
                        dg_cfg.format = datagen.BinFormat.binhce;
                    } else {
                        dg_cfg.format = datagen.BinFormat.bin40;
                    }
                    j += 1;
                } else if ((std.mem.eql(u8, a, "std") or std.mem.eql(u8, a, "std_pc")) and j + 1 < args.len) {
                    dg_cfg.dist.std_pc = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.dist.std_pc;
                    j += 1;
                } else if ((std.mem.eql(u8, a, "frc") or std.mem.eql(u8, a, "frc_pc")) and j + 1 < args.len) {
                    dg_cfg.dist.frc_pc = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.dist.frc_pc;
                    j += 1;
                } else if ((std.mem.eql(u8, a, "dfrc") or std.mem.eql(u8, a, "dfrc_pc")) and j + 1 < args.len) {
                    dg_cfg.dist.dfrc_pc = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.dist.dfrc_pc;
                    j += 1;
                } else if (std.mem.eql(u8, a, "dither") and j + 1 < args.len) {
                    dg_cfg.dither_depth = std.fmt.parseInt(u32, args[j + 1], 10) catch dg_cfg.dither_depth;
                    j += 1;
                } else if (std.mem.eql(u8, a, "phase_prob_opening") and j + 1 < args.len) {
                    dg_cfg.phase_prob_opening = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.phase_prob_opening;
                    j += 1;
                } else if (std.mem.eql(u8, a, "phase_prob_early_middlegame") and j + 1 < args.len) {
                    dg_cfg.phase_prob_early_middlegame = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.phase_prob_early_middlegame;
                    j += 1;
                } else if (std.mem.eql(u8, a, "phase_prob_middlegame") and j + 1 < args.len) {
                    dg_cfg.phase_prob_middlegame = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.phase_prob_middlegame;
                    j += 1;
                } else if (std.mem.eql(u8, a, "phase_prob_late_middlegame") and j + 1 < args.len) {
                    dg_cfg.phase_prob_late_middlegame = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.phase_prob_late_middlegame;
                    j += 1;
                } else if (std.mem.eql(u8, a, "phase_prob_endgame") and j + 1 < args.len) {
                    dg_cfg.phase_prob_endgame = std.fmt.parseFloat(f32, args[j + 1]) catch dg_cfg.phase_prob_endgame;
                    j += 1;
                } else if (std.mem.eql(u8, a, "min_nodes") and j + 1 < args.len) {
                    dg_cfg.min_nodes = std.fmt.parseInt(u64, args[j + 1], 10) catch dg_cfg.min_nodes;
                    j += 1;
                } else {
                    break;
                }
            }
            i = j - 1;
        }
        i += 1;
    }

    if (tune) {
        var tuner_instance = tuner.Tuner.new();
        tuner_instance.init();
        try tuner_instance.convertDataset();
    } else if (bench) {
        if (nnue_stats) nnue.reset_debug_stats();
        try uci.bench(allocator, bench_depth, use_nnue);
        if (nnue_stats and use_nnue) {
            var stdout_buffer: [4096]u8 = undefined;
            var out_writer = std.fs.File.stdout().writer(&stdout_buffer);
            try nnue.print_debug_stats(&out_writer.interface);
        }
        {
            var stdout_buffer: [4096]u8 = undefined;
            var out_writer = std.fs.File.stdout().writer(&stdout_buffer);
            try search.print_phase_stats(&out_writer.interface);
            try out_writer.interface.flush();
        }
    } else if (perft_test) {
        try uci.perft_test(allocator);
    } else if (self_test) {
        var stdout_buffer: [4096]u8 = undefined;
        var out_writer = std.fs.File.stdout().writer(&stdout_buffer);
        const passed = try test_suite.run_all_tests(&out_writer.interface);
        try out_writer.interface.flush();
        if (!passed) std.process.exit(1);
    } else if (nnue_microbench) {
        try nnue.embed_and_init();
        nnue.engine_loaded_net = true;
        nnue.engine_using_nnue = true;
        var stdout_buffer: [4096]u8 = undefined;
        var out_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try nnue.microbench(allocator, nnue_microbench_iterations, &out_writer.interface);
        try out_writer.interface.flush();
    } else if (see_microbench) {
        var stdout_buffer: [4096]u8 = undefined;
        var out_writer = std.fs.File.stdout().writer(&stdout_buffer);
        try movescorer.microbench(allocator, see_microbench_iterations, &out_writer.interface);
        try out_writer.interface.flush();
    } else if (do_datagen) {
        try uci.run_datagen(allocator, dg_cfg);
    } else {
        try uci.uci_loop(allocator);
    }
}

// Without this, `zig build test` silently discovers zero tests: Zig's test
// runner only includes `test` blocks from files it's forced to fully analyze,
// and a plain `@import` of a module whose declarations are otherwise unused
// doesn't trigger that on its own. refAllDeclsRecursive walks every
// declaration reachable from this root and forces analysis of it, which is
// what actually pulls in position.zig/search.zig/uci.zig/tt.zig's test blocks.
test {
    std.testing.refAllDeclsRecursive(@This());
}
