const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "hostname",
    .summary = "show the system's host name",
    .run = run,
};

const help_text =
    \\Usage: hostname [OPTION]
    \\Show the system's host name.
    \\
    \\  -s, --short    display short host name (cut at first dot)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 's', .long = "short" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var short_name = false;

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("hostname (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == 's') short_name = true;
            },
            .positional => |p| {
                ctx.errPrint("setting hostname is not supported: '{s}'", .{p});
                return 1;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const u = std.posix.uname();
    const full = std.mem.sliceTo(&u.nodename, 0);
    const out = if (short_name) blk: {
        if (std.mem.indexOfScalar(u8, full, '.')) |dot| break :blk full[0..dot];
        break :blk full;
    } else full;

    ctx.stdout.print("{s}\n", .{out}) catch return 1;
    return 0;
}

test "hostname prints non-empty nodename" {
    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "hostname",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expect(out_w.written().len > 1);
}
