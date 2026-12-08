const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "tty",
    .summary = "print the file name of the terminal connected to standard input",
    .run = run,
};

const help_text =
    \\Usage: tty [OPTION]...
    \\Print the file name of the terminal connected to standard input.
    \\
    \\  -s, --silent, --quiet   print nothing, only return an exit status
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 's', .long = "silent" },
    .{ .long = "quiet" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var silent = false;
    var parser = args_mod.Parser.init(&options, args, .{});

    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("tty (zbox) {s}\n", .{build_options.version}) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "quiet")) {
                        silent = true;
                        continue;
                    }
                }
                if (m.opt.short == 's') silent = true;
            },
            .positional => |p| {
                ctx.errPrint("extra operand '{s}'", .{p});
                return 2;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 2;
            },
        }
    }

    const is_tty = std.Io.File.stdin().isTty(ctx.io) catch false;
    if (!is_tty) {
        if (!silent) {
            ctx.stdout.writeAll("not a tty\n") catch return 3;
        }
        return 1;
    }

    if (!silent) {
        if (builtin.os.tag == .linux) {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (std.Io.Dir.cwd().readLink(ctx.io, "/proc/self/fd/0", &buf)) |n| {
                ctx.stdout.print("{s}\n", .{buf[0..n]}) catch return 3;
                return 0;
            } else |_| {}
        }
        ctx.stdout.writeAll("/dev/tty\n") catch return 3;
    }
    return 0;
}
