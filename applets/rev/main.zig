const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "rev",
    .summary = "reverse lines characterwise",
    .run = run,
};

const help_text =
    \\Usage: rev [FILE]...
    \\Reverse each line characterwise (UTF-8 aware).
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("rev (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    const targets: []const []const u8 = if (args.len == 0) &.{"-"} else args;
    var status: u8 = 0;

    for (targets) |path| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer aw.deinit();
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile("-", err);
                status = 1;
                continue;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
        }

        const data = aw.written();
        var pos: usize = 0;
        while (pos < data.len) {
            const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
            const line = if (nl) |n| data[pos..n] else data[pos..];
            reverseUtf8Line(ctx.allocator, ctx.stdout, line) catch return 1;
            if (nl != null) ctx.stdout.writeByte('\n') catch return 1;
            pos = if (nl) |n| n + 1 else data.len;
        }
    }
    return status;
}

fn reverseUtf8Line(allocator: std.mem.Allocator, w: *std.Io.Writer, line: []const u8) !void {
    var spans: std.ArrayList(struct { start: usize, end: usize }) = .empty;
    defer spans.deinit(allocator);

    var i: usize = 0;
    while (i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const end = @min(line.len, i + len);
        try spans.append(allocator, .{ .start = i, .end = end });
        i = end;
    }

    var j = spans.items.len;
    while (j > 0) {
        j -= 1;
        const sp = spans.items[j];
        try w.writeAll(line[sp.start..sp.end]);
    }
}

test "rev reverses ASCII and UTF-8 lines" {
    var in_r: std.Io.Reader = .fixed("hello\nпривет\n");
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
        .prog_name = "rev",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expectEqualStrings("olleh\nтевирп\n", out_w.written());
}
