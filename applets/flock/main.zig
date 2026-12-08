const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "flock",
    .summary = "manage locks from shell scripts",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 's', .long = "shared" },
    .{ .short = 'x', .long = "exclusive" },
    .{ .short = 'u', .long = "unlock" },
    .{ .short = 'n', .long = "nonblock" },
    .{ .short = 'w', .long = "timeout", .has_arg = .required },
    .{ .short = 'E', .long = "conflict-exit-code", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const LOCK_SH: usize = 1;
const LOCK_EX: usize = 2;
const LOCK_NB: usize = 4;
const LOCK_UN: usize = 8;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var op: usize = LOCK_EX;
    var nonblock = false;
    var conflict_code: u8 = 1;
    var pos_start: usize = args.len;

    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: flock [OPTIONS] FILE|DIR COMMAND [ARG...]\n       flock [OPTIONS] FD\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("flock (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    's' => op = LOCK_SH,
                    'x' => op = LOCK_EX,
                    'u' => op = LOCK_UN,
                    'n' => nonblock = true,
                    'w' => {},
                    'E' => conflict_code = std.fmt.parseInt(u8, m.value.?, 10) catch 1,
                    else => {},
                };
            },
            .positional => {
                pos_start = parser.idx - 1;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (builtin.os.tag != .linux) {
        ctx.errPrint("flock requires Linux", .{});
        return 1;
    }

    const rest = args[pos_start..];
    if (rest.len == 0) {
        ctx.errPrint("missing file or file descriptor", .{});
        return 1;
    }

    const flock_op = op | (if (nonblock) LOCK_NB else 0);

    // FD mode: `flock [opts] <fd>`
    if (rest.len == 1) {
        const fd = std.fmt.parseInt(i32, rest[0], 10) catch {
            ctx.errPrint("missing command", .{});
            return 1;
        };
        const rc = std.os.linux.syscall2(.flock, @bitCast(@as(isize, fd)), flock_op);
        if (@as(isize, @bitCast(rc)) < 0) return conflict_code;
        return 0;
    }

    // File + command mode
    const path = rest[0];
    var file = ctx.cwd.openFile(ctx.io, path, .{ .mode = .read_write }) catch
        ctx.cwd.createFile(ctx.io, path, .{ .truncate = false }) catch |err| {
        ctx.errFile(path, err);
        return 1;
    };
    defer file.close(ctx.io);

    const rc = std.os.linux.syscall2(.flock, @bitCast(@as(isize, file.handle)), flock_op);
    if (@as(isize, @bitCast(rc)) < 0) return conflict_code;

    var child = std.process.spawn(ctx.io, .{
        .argv = rest[1..],
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(rest[1], err);
        return if (err == error.FileNotFound) 127 else 126;
    };
    const term = child.wait(ctx.io) catch return 1;
    return switch (term) {
        .exited => |c| c,
        .signal => |s| 128 +% @as(u8, @intCast(@backingInt(s))),
        else => 1,
    };
}
