const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "nohup",
    .summary = "run a command immune to hangups",
    .run = run,
};

const help_text =
    \\Usage: nohup COMMAND [ARG]...
    \\Run COMMAND, ignoring hangup signals.
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 125;
    }
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 125;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("nohup (zbox) {s}\n", .{build_options.version}) catch return 125;
            return 0;
        }
    }

    const sa: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.HUP, &sa, null);

    var cmd = args;
    if (std.mem.eql(u8, cmd[0], "--")) cmd = cmd[1..];
    if (cmd.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 125;
    }

    var child = std.process.spawn(ctx.io, .{
        .argv = cmd,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(cmd[0], err);
        return switch (err) {
            error.FileNotFound => 127,
            else => 126,
        };
    };

    const term = child.wait(ctx.io) catch return 125;
    return switch (term) {
        .exited => |c| c,
        .signal => |s| @truncate(128 +% @backingInt(s)),
        else => 125,
    };
}
