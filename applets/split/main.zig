const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "split",
    .summary = "split a file into pieces",
    .run = run,
};

const help_text =
    \\Usage: split [OPTION]... [FILE [PREFIX]]
    \\Output pieces of FILE to PREFIXaa, PREFIXab, ...;
    \\default size is 1000 lines, and default PREFIX is 'x'.
    \\
    \\  -a, --suffix-length=N  generate suffixes of length N (default 2)
    \\  -b, --bytes=SIZE       put SIZE bytes per output file
    \\  -d, --numeric-suffixes use numeric suffixes starting at 0, not alphabetic
    \\  -l, --lines=NUMBER     put NUMBER lines per output file
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "suffix-length", .has_arg = .required },
    .{ .short = 'b', .long = "bytes", .has_arg = .required },
    .{ .short = 'd', .long = "numeric-suffixes" },
    .{ .short = 'l', .long = "lines", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const SplitMode = union(enum) {
    lines: u64,
    bytes: u64,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var suffix_len: usize = 2;
    var numeric = false;
    var mode: SplitMode = .{ .lines = 1000 };
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("split (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => {
                        suffix_len = std.fmt.parseInt(usize, m.value.?, 10) catch return 1;
                        if (suffix_len == 0 or suffix_len > 16) return 1;
                    },
                    'd' => numeric = true,
                    'l' => {
                        const n = std.fmt.parseInt(u64, m.value.?, 10) catch return 1;
                        if (n == 0) return 1;
                        mode = .{ .lines = n };
                    },
                    'b' => {
                        const n = fmt_mod.parseByteSize(m.value.?) catch return 1;
                        if (n == 0) return 1;
                        mode = .{ .bytes = n };
                    },
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (pos.items.len > 2) {
        ctx.errPrint("extra operand '{s}'", .{pos.items[2]});
        return 1;
    }

    const in_path = if (pos.items.len >= 1) pos.items[0] else "-";
    const prefix = if (pos.items.len == 2) pos.items[1] else "x";

    var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_in.deinit();

    if (std.mem.eql(u8, in_path, "-")) {
        _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
    } else {
        var f = ctx.cwd.openFile(ctx.io, in_path, .{}) catch |err| {
            ctx.errFile(in_path, err);
            return 1;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.reader(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&all_in.writer) catch |err| {
            ctx.errFile(in_path, err);
            return 1;
        };
    }

    const data = all_in.written();
    var piece_idx: usize = 0;
    var offset: usize = 0;

    while (offset < data.len) : (piece_idx += 1) {
        const end: usize = switch (mode) {
            .bytes => |b| @min(data.len, offset + @as(usize, @intCast(@min(b, data.len - offset)))),
            .lines => |lim| blk: {
                var cur = offset;
                var count: u64 = 0;
                while (cur < data.len and count < lim) {
                    if (std.mem.indexOfScalarPos(u8, data, cur, '\n')) |nl| {
                        cur = nl + 1;
                        count += 1;
                    } else {
                        cur = data.len;
                        break;
                    }
                }
                break :blk cur;
            },
        };

        var suf_buf: [16]u8 = undefined;
        const suf = makeSuffix(piece_idx, suffix_len, numeric, &suf_buf) orelse {
            ctx.errPrint("output file suffixes exhausted", .{});
            return 1;
        };
        const out_name = std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ prefix, suf }) catch return 1;
        defer ctx.allocator.free(out_name);

        ctx.cwd.writeFile(ctx.io, .{ .sub_path = out_name, .data = data[offset..end] }) catch |err| {
            ctx.errFile(out_name, err);
            return 1;
        };
        offset = end;
    }

    return 0;
}

fn makeSuffix(idx: usize, len: usize, numeric: bool, buf: *[16]u8) ?[]const u8 {
    const base: usize = if (numeric) 10 else 26;
    const zero_ch: u8 = if (numeric) '0' else 'a';
    var rem = idx;
    var i = len;
    while (i > 0) {
        i -= 1;
        buf[i] = zero_ch + @as(u8, @intCast(rem % base));
        rem /= base;
    }
    if (rem > 0) return null;
    return buf[0..len];
}

test "split divides input by lines with alphabetic suffixes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var in_r: std.Io.Reader = .fixed("1\n2\n3\n4\n5\n");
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
        .prog_name = "split",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-l", "2", "-", "p_" }));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1\n2\n", try tmp.dir.readFile(std.testing.io, "p_aa", &buf));
    try std.testing.expectEqualStrings("3\n4\n", try tmp.dir.readFile(std.testing.io, "p_ab", &buf));
    try std.testing.expectEqualStrings("5\n", try tmp.dir.readFile(std.testing.io, "p_ac", &buf));
}
