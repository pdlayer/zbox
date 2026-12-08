const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "false",
    .summary = "exit with a status code indicating failure",
    .run = run,
};

const help_text =
    \\Usage: false [ignored command line arguments]
    \\  or:  false OPTION
    \\Exit with a status code indicating failure.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("false (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    return 1;
}

test "false exits 1 and handles --help" {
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
        .prog_name = "false",
    };

    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{}));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{"anything"}));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"--help"}));
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "Usage: false") != null);
}
