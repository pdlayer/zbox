const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "clear",
    .summary = "clear the terminal screen",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'x' },
    .{ .short = 'T', .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var keep_scrollback = false;
    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: clear [-x] [-T TERM]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("clear (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'x' => keep_scrollback = true,
                    else => {},
                };
            },
            .positional => {},
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (keep_scrollback) {
        ctx.stdout.writeAll("\x1b[H\x1b[2J") catch return 1;
    } else {
        ctx.stdout.writeAll("\x1b[H\x1b[2J\x1b[3J") catch return 1;
    }
    return 0;
}
