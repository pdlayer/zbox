const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "time",
    .summary = "time a simple command",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'p', .long = "portability" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var cmd_start: usize = args.len;

    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: time [-p] COMMAND [ARG...]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("time (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
            },
            .positional => {
                cmd_start = parser.idx - 1;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const cmd = args[cmd_start..];
    if (cmd.len == 0) return 0;

    const start_ts = std.Io.Clock.awake.now(ctx.io);
    var child = std.process.spawn(ctx.io, .{
        .argv = cmd,
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(cmd[0], err);
        return if (err == error.FileNotFound) 127 else 126;
    };
    const term = child.wait(ctx.io) catch return 1;
    const end_ts = std.Io.Clock.awake.now(ctx.io);

    const elapsed_ns: i96 = end_ts.nanoseconds - start_ts.nanoseconds;
    const real_sec: f64 = @as(f64, @floatFromInt(@max(@as(i96, 0), elapsed_ns))) / 1_000_000_000.0;

    ctx.stderr.print("real {d:.2}\nuser 0.00\nsys 0.00\n", .{real_sec}) catch {};

    return switch (term) {
        .exited => |c| c,
        .signal => |s| 128 +% @as(u8, @intCast(@backingInt(s))),
        else => 1,
    };
}
