const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const sleep_mod = @import("../sleep/main.zig");

pub const applet: Applet = .{
    .name = "watch",
    .summary = "execute a program periodically, showing output fullscreen",
    .run = run,
};

const help_text =
    \\Usage: watch [OPTION]... COMMAND [ARG]...
    \\Execute COMMAND periodically, showing output fullscreen.
    \\
    \\  -n, --interval=SECS  seconds to wait between updates (default 2)
    \\  -t, --no-title       turn off header showing interval and command
    \\  -x, --exec           pass command directly to exec instead of sh -c
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'n', .long = "interval", .has_arg = .required },
    .{ .short = 't', .long = "no-title" },
    .{ .short = 'x', .long = "exec" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var interval_sec: f64 = 2.0;
    var no_title = false;
    var direct_exec = false;
    var first_pos: ?[]const u8 = null;

    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("watch (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'n' => {
                        interval_sec = sleep_mod.parseDuration(m.value.?) orelse {
                            ctx.errPrint("invalid interval '{s}'", .{m.value.?});
                            return 1;
                        };
                        if (interval_sec < 0.1) interval_sec = 0.1;
                    },
                    't' => no_title = true,
                    'x' => direct_exec = true,
                    else => {},
                };
            },
            .positional => |p| {
                first_pos = p;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const first = first_pos orelse {
        ctx.errPrint("missing command", .{});
        return 1;
    };

    var cmd_parts: std.ArrayList([]const u8) = .empty;
    defer cmd_parts.deinit(ctx.allocator);
    cmd_parts.append(ctx.allocator, first) catch return 1;
    cmd_parts.appendSlice(ctx.allocator, parser.rest()) catch return 1;

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(ctx.allocator);
    for (cmd_parts.items, 0..) |part, i| {
        if (i > 0) joined.append(ctx.allocator, ' ') catch return 1;
        joined.appendSlice(ctx.allocator, part) catch return 1;
    }

    const sh_argv = [_][]const u8{ "/bin/sh", "-c", joined.items };
    const exec_argv: []const []const u8 = if (direct_exec) cmd_parts.items else &sh_argv;
    const sleep_ns: i96 = @intFromFloat(interval_sec * @as(f64, std.time.ns_per_s));

    while (true) {
        ctx.stdout.writeAll("\x1b[H\x1b[2J") catch return 0;
        if (!no_title) {
            ctx.stdout.print("Every {d:.1}s: {s}\n\n", .{ interval_sec, joined.items }) catch return 0;
        }
        ctx.stdout.flush() catch return 0;

        if (std.process.spawn(ctx.io, .{
            .argv = exec_argv,
            .cwd = .{ .dir = ctx.cwd },
            .environ_map = ctx.environ_map,
        })) |c| {
            var child = c;
            _ = child.wait(ctx.io) catch {};
        } else |err| {
            ctx.errFile(exec_argv[0], err);
            return 1;
        }

        ctx.io.sleep(.fromNanoseconds(sleep_ns), .awake) catch return 0;
    }
}
