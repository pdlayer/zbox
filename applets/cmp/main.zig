const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "cmp",
    .summary = "compare two files byte by byte",
    .run = run,
};

const help_text =
    \\Usage: cmp [OPTION]... FILE1 [FILE2]
    \\Compare two files byte by byte.
    \\
    \\  -l, --verbose          output byte numbers and differing byte values
    \\  -n, --bytes=LIMIT      compare at most LIMIT bytes
    \\  -s, --quiet, --silent  suppress all normal output
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'l', .long = "verbose" },
    .{ .short = 'n', .long = "bytes", .has_arg = .required },
    .{ .short = 's', .long = "quiet" },
    .{ .long = "silent" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var verbose = false;
    var silent = false;
    var limit: ?u64 = null;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("cmp (zbox) {s}\n", .{build_options.version}) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "silent")) {
                        silent = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'l' => verbose = true,
                    's' => silent = true,
                    'n' => {
                        limit = fmt_mod.parseByteSize(m.value.?) catch {
                            ctx.errPrint("invalid --bytes value '{s}'", .{m.value.?});
                            return 2;
                        };
                    },
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 2,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 2;
            },
        }
    }

    if (pos.items.len == 0 or pos.items.len > 2) {
        ctx.errPrint("expected 1 or 2 file operands", .{});
        return 2;
    }

    const path1 = pos.items[0];
    const path2 = if (pos.items.len == 2) pos.items[1] else "-";

    const d1 = readAll(ctx, path1) catch |err| {
        if (!silent) ctx.errFile(path1, err);
        return 2;
    };
    defer ctx.allocator.free(d1);

    const d2 = readAll(ctx, path2) catch |err| {
        if (!silent) ctx.errFile(path2, err);
        return 2;
    };
    defer ctx.allocator.free(d2);

    const max_a = if (limit) |l| @min(d1.len, @as(usize, @intCast(@min(l, d1.len)))) else d1.len;
    const max_b = if (limit) |l| @min(d2.len, @as(usize, @intCast(@min(l, d2.len)))) else d2.len;
    const common = @min(max_a, max_b);

    var line: u64 = 1;
    var differed = false;

    for (0..common) |i| {
        if (d1[i] != d2[i]) {
            differed = true;
            if (silent) return 1;
            if (verbose) {
                ctx.stdout.print("{d} {o} {o}\n", .{ i + 1, d1[i], d2[i] }) catch return 2;
            } else {
                ctx.stdout.print("{s} {s} differ: char {d}, line {d}\n", .{ path1, path2, i + 1, line }) catch return 2;
                return 1;
            }
        }
        if (d1[i] == '\n') line += 1;
    }

    if (max_a != max_b) {
        if (!silent) {
            const shorter = if (max_a < max_b) path1 else path2;
            ctx.stderr.print("cmp: EOF on {s}\n", .{shorter}) catch {};
            ctx.stderr.flush() catch {};
        }
        return 1;
    }

    return if (differed) 1 else 0;
}

fn readAll(ctx: *Context, path: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    if (std.mem.eql(u8, path, "-")) {
        _ = try ctx.stdin.streamRemaining(&aw.writer);
        return aw.toOwnedSlice();
    }
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    _ = try fr.interface.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

test "cmp returns 0 on equal files and 1 on differing files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a", .data = "abc\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b", .data = "axc\n" });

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
        .prog_name = "cmp",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "a", "a" }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-s", "a", "b" }));
}
