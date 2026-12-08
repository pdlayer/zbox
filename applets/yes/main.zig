const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "yes",
    .summary = "output a string repeatedly until killed",
    .run = run,
};

const help_text =
    \\Usage: yes [STRING]...
    \\  or:  yes OPTION
    \\Repeatedly output a line with all specified STRING(s), or 'y'.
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
            ctx.stdout.print("yes (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(ctx.allocator);

    if (args.len == 0) {
        line.appendSlice(ctx.allocator, "y\n") catch return 1;
    } else {
        for (args, 0..) |arg, i| {
            if (i > 0) line.append(ctx.allocator, ' ') catch return 1;
            line.appendSlice(ctx.allocator, arg) catch return 1;
        }
        line.append(ctx.allocator, '\n') catch return 1;
    }

    // Fill a 4 KiB batch buffer to reduce syscall overhead.
    var batch: [4096]u8 = undefined;
    var batch_len: usize = 0;
    if (line.items.len <= batch.len) {
        while (batch_len + line.items.len <= batch.len) {
            @memcpy(batch[batch_len .. batch_len + line.items.len], line.items);
            batch_len += line.items.len;
        }
    }

    const chunk = if (batch_len > 0) batch[0..batch_len] else line.items;
    while (true) {
        ctx.stdout.writeAll(chunk) catch return 0;
    }
}

test "yes stops cleanly when writer fills" {
    var in_r: std.Io.Reader = .fixed("");
    var fixed_buf: [10]u8 = undefined;
    var out_w: std.Io.Writer = .fixed(&fixed_buf);
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w,
        .stderr = &err_w.writer,
        .prog_name = "yes",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expectEqualStrings("y\ny\ny\ny\ny\n", out_w.buffered());
}
