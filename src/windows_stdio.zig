//! Blocking UCI I/O on both synchronous and overlapped Windows pipes.
//! Fastchess passes FILE_FLAG_OVERLAPPED handles to its engines. Zig 0.15.1's
//! File.Reader/Writer treat ERROR_IO_PENDING as unreachable, so wait for the
//! operation before returning or letting its stack-local OVERLAPPED expire.
const std = @import("std");
const windows = std.os.windows;

extern "kernel32" fn GetFileType(handle: windows.HANDLE) callconv(.winapi) windows.DWORD;
const file_type_pipe = 3;

pub fn reader(file: std.fs.File, buffer: []u8) std.fs.File.Reader {
    var result = file.readerStreaming(buffer);
    if (GetFileType(file.handle) == file_type_pipe) {
        result.interface.vtable = &.{ .stream = stream };
    }
    return result;
}

pub fn writer(file: std.fs.File, buffer: []u8) std.fs.File.Writer {
    var result = file.writerStreaming(buffer);
    if (GetFileType(file.handle) == file_type_pipe) {
        result.interface.vtable = &.{ .drain = drain };
    }
    return result;
}

fn overlapped() error{Unexpected}!windows.OVERLAPPED {
    var operation = std.mem.zeroes(windows.OVERLAPPED);
    // Fastchess merges stdout and stderr into one pipe. Give this operation
    // its own event so an unrelated diagnostic write cannot wake our waiter.
    operation.hEvent = windows.kernel32.CreateEventExW(null, null, 0, windows.EVENT_ALL_ACCESS) orelse
        return windows.unexpectedError(windows.GetLastError());
    return operation;
}

fn readPipe(handle: windows.HANDLE, dest: []u8) windows.ReadFileError!usize {
    var operation = try overlapped();
    defer windows.CloseHandle(operation.hEvent.?);
    var transferred: windows.DWORD = 0;
    if (windows.kernel32.ReadFile(handle, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(windows.DWORD))), &transferred, &operation) != 0) {
        return transferred;
    }
    var err = windows.GetLastError();
    if (err == .IO_PENDING) {
        if (windows.kernel32.GetOverlappedResult(handle, &operation, &transferred, windows.TRUE) != 0) {
            return transferred;
        }
        err = windows.GetLastError();
    }
    return switch (err) {
        .BROKEN_PIPE, .HANDLE_EOF => 0,
        .OPERATION_ABORTED => error.OperationAborted,
        .INVALID_HANDLE => error.NotOpenForReading,
        .ACCESS_DENIED => error.AccessDenied,
        else => windows.unexpectedError(err),
    };
}

fn writePipe(handle: windows.HANDLE, bytes: []const u8) windows.WriteFileError!usize {
    var operation = try overlapped();
    defer windows.CloseHandle(operation.hEvent.?);
    var transferred: windows.DWORD = 0;
    if (windows.kernel32.WriteFile(handle, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(windows.DWORD))), &transferred, &operation) != 0) {
        return transferred;
    }
    var err = windows.GetLastError();
    if (err == .IO_PENDING) {
        if (windows.kernel32.GetOverlappedResult(handle, &operation, &transferred, windows.TRUE) != 0) {
            return transferred;
        }
        err = windows.GetLastError();
    }
    return switch (err) {
        .BROKEN_PIPE, .NO_DATA => error.BrokenPipe,
        .OPERATION_ABORTED => error.OperationAborted,
        .INVALID_HANDLE => error.NotOpenForWriting,
        .ACCESS_DENIED => error.AccessDenied,
        else => windows.unexpectedError(err),
    };
}

fn stream(io_reader: *std.Io.Reader, output: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    if (limit == .nothing) return 0;
    const self: *std.fs.File.Reader = @alignCast(@fieldParentPtr("interface", io_reader));
    const dest = limit.slice(try output.writableSliceGreedy(1));
    const n = readPipe(self.file.handle, dest) catch |err| {
        self.err = err;
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    self.pos += n;
    output.advance(n);
    return n;
}

fn drain(io_writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *std.fs.File.Writer = @alignCast(@fieldParentPtr("interface", io_writer));
    const buffered = io_writer.buffered();
    if (buffered.len != 0) {
        const n = try write(self, buffered);
        return io_writer.consume(n);
    }
    for (data[0 .. data.len - 1]) |bytes| {
        if (bytes.len != 0) return write(self, bytes);
    }
    const pattern = data[data.len - 1];
    if (splat == 0 or pattern.len == 0) return 0;
    return write(self, pattern);
}

fn write(self: *std.fs.File.Writer, bytes: []const u8) std.Io.Writer.Error!usize {
    const n = writePipe(self.file.handle, bytes) catch |err| {
        self.err = err;
        return error.WriteFailed;
    };
    if (n == 0) return error.WriteFailed;
    self.pos += n;
    return n;
}

const TestPipe = struct {
    input: windows.HANDLE,
    output: windows.HANDLE,

    fn create() !TestPipe {
        const c = @cImport({
            @cInclude("windows.h");
        });
        var name_buffer: [128]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "\\\\.\\pipe\\lambergar-stdio-{d}-{d}", .{ windows.GetCurrentProcessId(), std.time.nanoTimestamp() });
        const wide_name = try std.unicode.utf8ToUtf16LeAllocZ(std.testing.allocator, name);
        defer std.testing.allocator.free(wide_name);
        const input = c.CreateNamedPipeW(wide_name, c.PIPE_ACCESS_INBOUND | c.FILE_FLAG_OVERLAPPED, c.PIPE_TYPE_BYTE | c.PIPE_WAIT, 1, 4096, 4096, 0, null);
        if (input == c.INVALID_HANDLE_VALUE) return error.CreatePipeFailed;
        errdefer windows.CloseHandle(@ptrCast(input));
        const output = c.CreateFileW(wide_name, c.GENERIC_WRITE, 0, null, c.OPEN_EXISTING, c.FILE_ATTRIBUTE_NORMAL | c.FILE_FLAG_OVERLAPPED, null);
        if (output == c.INVALID_HANDLE_VALUE) return error.OpenPipeFailed;
        return .{ .input = @ptrCast(input), .output = @ptrCast(output) };
    }
};

test "Windows UCI pipe waits for commands arriving after an idle interval" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const pipe = try TestPipe.create();
    defer windows.CloseHandle(pipe.input);
    const producer = try std.Thread.spawn(.{}, struct {
        fn run(handle: windows.HANDLE) void {
            defer windows.CloseHandle(handle);
            for ([_][]const u8{ "uci\n", "isready\n" }) |line| {
                std.Thread.sleep(50 * std.time.ns_per_ms);
                const n = writePipe(handle, line) catch @panic("test pipe write failed");
                std.debug.assert(n == line.len);
            }
        }
    }.run, .{pipe.output});
    defer producer.join();
    var buffer: [64]u8 = undefined;
    var input = reader(.{ .handle = pipe.input }, &buffer);
    try std.testing.expectEqualStrings("uci", try input.interface.takeDelimiterExclusive('\n'));
    try std.testing.expectEqualStrings("isready", try input.interface.takeDelimiterExclusive('\n'));
    try std.testing.expectError(error.EndOfStream, input.interface.takeDelimiterExclusive('\n'));
}

test "Windows UCI pipe waits when output exceeds the pipe capacity" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const pipe = try TestPipe.create();
    defer windows.CloseHandle(pipe.input);
    defer windows.CloseHandle(pipe.output);
    const payload = [_]u8{'x'} ** (64 * 1024);
    const consumer = try std.Thread.spawn(.{}, struct {
        fn run(handle: windows.HANDLE, expected: usize) void {
            std.Thread.sleep(50 * std.time.ns_per_ms);
            var bytes: [8192]u8 = undefined;
            var total: usize = 0;
            while (total < expected) {
                const n = readPipe(handle, &bytes) catch @panic("test pipe read failed");
                std.debug.assert(n > 0);
                for (bytes[0..n]) |byte| std.debug.assert(byte == 'x');
                total += n;
            }
            std.debug.assert(total == expected);
        }
    }.run, .{ pipe.input, payload.len });
    defer consumer.join();
    var buffer: [31]u8 = undefined;
    var output = writer(.{ .handle = pipe.output }, &buffer);
    try output.interface.writeAll(&payload);
    try output.interface.flush();
}
