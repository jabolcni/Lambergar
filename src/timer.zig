const std = @import("std");

// Search deadlines must not move when the system wall clock is adjusted.
pub const Instant = std.time.Instant;

pub const Timer = struct {
    started_at: Instant,

    pub fn start() !Timer {
        return .{ .started_at = try Instant.now() };
    }

    pub fn read(self: *const Timer) u64 {
        const now = Instant.now() catch unreachable;
        return now.since(self.started_at);
    }

    pub fn reset(self: *Timer) void {
        self.started_at = Instant.now() catch unreachable;
    }
};

pub fn nanoTimestamp() i128 {
    return std.time.nanoTimestamp();
}
