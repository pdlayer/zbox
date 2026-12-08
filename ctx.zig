const std = @import("std");
const fmt_mod = @import("fmt.zig");
const args_mod = @import("args.zig");

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map = null,
    cwd: std.Io.Dir,
    stdin: *std.Io.Reader,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    prog_name: []const u8,
    stdout_is_tty: bool = false,
    term_width: u16 = 80,

    pub fn errPrint(self: *Context, comptime format: []const u8, args: anytype) void {
        self.stderr.print("{s}: " ++ format ++ "\n", .{self.prog_name} ++ args) catch {};
        self.stderr.flush() catch {};
    }

    pub fn errFile(self: *Context, path: []const u8, err: anyerror) void {
        self.stderr.print("{s}: {s}: {s}\n", .{ self.prog_name, path, fmt_mod.errorMessage(err) }) catch {};
        self.stderr.flush() catch {};
    }

    pub fn errArg(self: *Context, item: args_mod.Item) void {
        switch (item) {
            .unknown_short => |ch| self.errPrint("invalid option -- '{c}'", .{ch}),
            .unknown_long => |name| self.errPrint("unrecognized option '--{s}'", .{name}),
            .missing_arg => |name| self.errPrint("option requires an argument -- '{s}'", .{name}),
            else => {},
        }
    }

    pub fn getEnv(self: *const Context, key: []const u8) ?[]const u8 {
        const env = self.environ_map orelse return null;
        return env.get(key);
    }

    pub fn flush(self: *Context) bool {
        self.stdout.flush() catch |err| {
            if (err == error.WriteFailed) return false;
            return false;
        };
        return true;
    }
};
