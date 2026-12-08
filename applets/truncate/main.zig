const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "truncate",
    .summary = "shrink or extend the size of a file to the specified size",
    .run = run,
};

const help_text =
    \\Usage: truncate OPTION... FILE...
    \\Shrink or extend the size of each FILE to the specified size.
    \\
    \\  -c, --no-create        do not create any files
    \\  -r, --reference=RFILE  base size on RFILE
    \\  -s, --size=SIZE        set or adjust the file size by SIZE bytes
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'c', .long = "no-create" },
    .{ .short = 'r', .long = "reference", .has_arg = .required },
    .{ .short = 's', .long = "size", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const SizeOp = union(enum) {
    exact: u64,
    add: u64,
    sub: u64,
    at_most: u64,
    at_least: u64,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var no_create = false;
    var ref_path: ?[]const u8 = null;
    var size_str: ?[]const u8 = null;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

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
                        ctx.stdout.print("truncate (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'c' => no_create = true,
                    'r' => ref_path = m.value.?,
                    's' => size_str = m.value.?,
                    else => {},
                };
            },
            .positional => |p| files.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (files.items.len == 0) {
        ctx.errPrint("missing file operand", .{});
        return 1;
    }
    if (ref_path == null and size_str == null) {
        ctx.errPrint("you must specify either '--size' or '--reference'", .{});
        return 1;
    }

    const op: SizeOp = if (size_str) |s| blk: {
        break :blk parseSizeOp(s) orelse {
            ctx.errPrint("invalid number: '{s}'", .{s});
            return 1;
        };
    } else blk: {
        const st = ctx.cwd.statFile(ctx.io, ref_path.?, .{}) catch |err| {
            ctx.errFile(ref_path.?, err);
            return 1;
        };
        break :blk .{ .exact = st.size };
    };

    var status: u8 = 0;
    for (files.items) |path| {
        var file = ctx.cwd.openFile(ctx.io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (no_create) continue;
                break :blk ctx.cwd.createFile(ctx.io, path, .{ .truncate = false }) catch |cerr| {
                    ctx.errFile(path, cerr);
                    status = 1;
                    continue;
                };
            },
            else => {
                ctx.errFile(path, err);
                status = 1;
                continue;
            },
        };
        defer file.close(ctx.io);

        const cur_len = file.length(ctx.io) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };

        const target_len: u64 = switch (op) {
            .exact => |v| v,
            .add => |v| cur_len +| v,
            .sub => |v| if (cur_len > v) cur_len - v else 0,
            .at_most => |v| @min(cur_len, v),
            .at_least => |v| @max(cur_len, v),
        };

        file.setLength(ctx.io, target_len) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

fn parseSizeOp(raw: []const u8) ?SizeOp {
    if (raw.len == 0) return null;
    return switch (raw[0]) {
        '+' => .{ .add = fmt_mod.parseByteSize(raw[1..]) catch return null },
        '-' => .{ .sub = fmt_mod.parseByteSize(raw[1..]) catch return null },
        '<' => .{ .at_most = fmt_mod.parseByteSize(raw[1..]) catch return null },
        '>' => .{ .at_least = fmt_mod.parseByteSize(raw[1..]) catch return null },
        else => .{ .exact = fmt_mod.parseByteSize(raw) catch return null },
    };
}

test "truncate sets and adjusts file size" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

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
        .prog_name = "truncate",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "1K", "t.bin" }));
    const st1 = try tmp.dir.statFile(std.testing.io, "t.bin", .{});
    try std.testing.expectEqual(@as(u64, 1024), st1.size);

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "-24", "t.bin" }));
    const st2 = try tmp.dir.statFile(std.testing.io, "t.bin", .{});
    try std.testing.expectEqual(@as(u64, 1000), st2.size);
}
