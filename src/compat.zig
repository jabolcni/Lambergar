const std = @import("std");

pub const File = std.fs.File;
pub const FileReader = std.fs.File.Reader;
pub const FileWriter = std.fs.File.Writer;

pub fn stdinReader(buffer: []u8) FileReader {
    if (comptime @import("builtin").os.tag == .windows) {
        return @import("windows_stdio.zig").reader(std.fs.File.stdin(), buffer);
    }
    return std.fs.File.stdin().reader(buffer);
}

pub fn stdoutWriter(buffer: []u8) FileWriter {
    if (comptime @import("builtin").os.tag == .windows) {
        return @import("windows_stdio.zig").writer(std.fs.File.stdout(), buffer);
    }
    return std.fs.File.stdout().writer(buffer);
}

pub fn cwdOpenFile(path: []const u8) !File {
    return std.fs.cwd().openFile(path, .{});
}

pub fn cwdOpenReadonlyFile(path: []const u8) !File {
    return cwdOpenFile(path);
}

pub fn cwdCreateTruncateFile(path: []const u8) !File {
    return std.fs.cwd().createFile(path, .{ .read = false, .truncate = true });
}

pub fn closeFile(file: File) void {
    file.close();
}

pub fn fileStatSize(file: File) !u64 {
    return (try file.stat()).size;
}

pub fn fileReadAll(file: File, buffer: []u8) !usize {
    return file.readAll(buffer);
}

pub fn fileReadAtAll(file: File, offset: u64, buffer: []u8) !void {
    _ = try file.preadAll(buffer, offset);
}

pub fn fileReadAtShort(file: File, offset: u64, buffer: []u8) !usize {
    return file.pread(buffer, offset);
}

pub fn fileWriteAll(file: File, bytes: []const u8) !void {
    try file.writeAll(bytes);
}

pub fn accessAbsolute(path: []const u8) !void {
    try std.fs.accessAbsolute(path, .{});
}

pub fn takeDelimiter(reader: *std.Io.Reader, delimiter: u8) !?[]u8 {
    return reader.*.takeDelimiterExclusive(delimiter) catch |err| switch (err) {
        error.EndOfStream => null,
        else => return err,
    };
}
