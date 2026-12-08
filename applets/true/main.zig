const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "true",
    .summary = "exit with a status code indicating success",
    .run = run,
};

const help_text =
    \\Usage: true [ignored command line arguments]
    \\  or:  true OPTION
    \\Exit with a status code indicating success.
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
            ctx.stdout.print("true (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    return 0;
}

test "true exits 0 and handles --help and --version" {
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
        .prog_name = "true",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"--ignored"}));
    try std.testing.expectEqual(@as(usize, 0), out_w.written().len);

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"--version"}));
    try std.testing.expect(std.mem.startsWith(u8, out_w.written(), "true (zbox) "));
}
