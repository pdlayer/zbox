const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "setsid",
    .summary = "run a program in a new session",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "fork" },
    .{ .short = 'w', .long = "wait" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var force_fork = false;
    var wait_child = false;
    var cmd_idx: usize = 0;

    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: setsid [-f] [-w] PROGRAM [ARG...]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("setsid (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => force_fork = true,
                    'w' => wait_child = true,
                    else => {},
                };
            },
            .positional => {
                cmd_idx = parser.idx - 1;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (cmd_idx >= args.len or (cmd_idx == 0 and args.len == 0)) {
        ctx.errPrint("missing command", .{});
        return 1;
    }

    const cmd = args[cmd_idx..];

    if (builtin.os.tag == .linux) {
        const pid = std.os.linux.getpid();
        const pgid: usize = std.os.linux.syscall1(.getpgid, 0);
        if (force_fork or @as(usize, @intCast(pid)) == pgid) {
            const child_pid = std.os.linux.fork();
            if (@as(isize, @bitCast(child_pid)) < 0) {
                ctx.errPrint("fork failed", .{});
                return 1;
            }
            if (child_pid > 0) {
                if (!wait_child) return 0;
                var wstatus: i32 = 0;
                _ = std.os.linux.wait4(@intCast(child_pid), &wstatus, 0, null);
                return @intCast((@as(u32, @bitCast(wstatus)) >> 8) & 0xff);
            }
        }
        _ = std.os.linux.setsid();
    }

    var child = std.process.spawn(ctx.io, .{
        .argv = cmd,
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(cmd[0], err);
        return if (err == error.FileNotFound) 127 else 126;
    };
    const term = child.wait(ctx.io) catch return 1;
    return switch (term) {
        .exited => |c| c,
        .signal => |s| 128 +% @as(u8, @intCast(@backingInt(s))),
        else => 1,
    };
}
