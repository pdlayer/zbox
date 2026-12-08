const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "unlink",
    .summary = "call the unlink function to remove the specified file",
    .run = run,
};

const help_text =
    \\Usage: unlink FILE
    \\  or:  unlink OPTION
    \\Call the unlink function to remove the specified FILE.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("unlink (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    if (args.len > 1) {
        ctx.errPrint("extra operand '{s}'", .{args[1]});
        return 1;
    }

    ctx.cwd.deleteFile(ctx.io, args[0]) catch |err| {
        ctx.errFile(args[0], err);
        return 1;
    };
    return 0;
}

test "unlink deletes a single file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.txt", .data = "hi" });

    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = tmp.dir,
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "unlink",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"x.txt"}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "x.txt", .{}));
}
