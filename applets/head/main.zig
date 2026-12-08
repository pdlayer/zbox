const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "head",
    .summary = "output the first part of files",
    .run = run,
};

const help_text =
    \\Usage: head [OPTION]... [FILE]...
    \\Print the first 10 lines of each FILE to standard output.
    \\With more than one FILE, precede each with a header giving the file name.
    \\
    \\  -c, --bytes=[-]NUM       print the first NUM bytes of each file;
    \\                           with the leading '-', print all but the last NUM bytes
    \\  -n, --lines=[-]NUM       print the first NUM lines instead of the first 10;
    \\                           with the leading '-', print all but the last NUM lines
    \\  -q, --quiet, --silent    never print headers giving file names
    \\  -v, --verbose            always print headers giving file names
    \\  -z, --zero-terminated    line delimiter is NUL, not newline
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'c', .long = "bytes", .has_arg = .required },
    .{ .short = 'n', .long = "lines", .has_arg = .required },
    .{ .short = 'q', .long = "quiet" },
    .{ .long = "silent" },
    .{ .short = 'v', .long = "verbose" },
    .{ .short = 'z', .long = "zero-terminated" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Mode = union(enum) {
    lines: u64,
    all_but_last_lines: u64,
    bytes: u64,
    all_but_last_bytes: u64,
};

const HeaderMode = enum { auto, quiet, verbose };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    // Support legacy shorthand like `head -5` -> `-n 5`.
    var normalized: std.ArrayList([]const u8) = .empty;
    defer normalized.deinit(ctx.allocator);

    var saw_double_dash = false;
    var expect_opt_arg = false;
    for (args) |arg| {
        if (expect_opt_arg) {
            expect_opt_arg = false;
            normalized.append(ctx.allocator, arg) catch return 1;
            continue;
        }
        if (!saw_double_dash and std.mem.eql(u8, arg, "--")) {
            saw_double_dash = true;
            normalized.append(ctx.allocator, arg) catch return 1;
        } else if (!saw_double_dash and (std.mem.eql(u8, arg, "-n") or
            std.mem.eql(u8, arg, "-c") or
            std.mem.eql(u8, arg, "--lines") or
            std.mem.eql(u8, arg, "--bytes")))
        {
            expect_opt_arg = true;
            normalized.append(ctx.allocator, arg) catch return 1;
        } else if (!saw_double_dash and arg.len >= 2 and arg[0] == '-' and std.ascii.isDigit(arg[1])) {
            normalized.append(ctx.allocator, "-n") catch return 1;
            normalized.append(ctx.allocator, arg[1..]) catch return 1;
        } else {
            normalized.append(ctx.allocator, arg) catch return 1;
        }
    }

    var mode: Mode = .{ .lines = 10 };
    var header_mode: HeaderMode = .auto;
    var delim: u8 = '\n';

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, normalized.items, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("head (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "silent")) {
                        header_mode = .quiet;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'n' => {
                        const raw = m.value.?;
                        const parsed = parseCount(raw) orelse {
                            ctx.errPrint("invalid number of lines: '{s}'", .{raw});
                            return 1;
                        };
                        mode = if (parsed.negative)
                            .{ .all_but_last_lines = parsed.count }
                        else
                            .{ .lines = parsed.count };
                    },
                    'c' => {
                        const raw = m.value.?;
                        const parsed = parseCount(raw) orelse {
                            ctx.errPrint("invalid number of bytes: '{s}'", .{raw});
                            return 1;
                        };
                        mode = if (parsed.negative)
                            .{ .all_but_last_bytes = parsed.count }
                        else
                            .{ .bytes = parsed.count };
                    },
                    'q' => header_mode = .quiet,
                    'v' => header_mode = .verbose,
                    'z' => delim = 0,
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
        if (header_mode == .verbose) {
            ctx.stdout.writeAll("==> standard input <==\n") catch return 1;
        }
        headReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, delim) catch |err| {
            ctx.errFile("standard input", err);
            return 1;
        };
        return 0;
    }

    const show_headers = switch (header_mode) {
        .verbose => true,
        .quiet => false,
        .auto => files.items.len > 1,
    };

    var status: u8 = 0;
    var printed_any = false;
    var read_buf: [16 * 1024]u8 = undefined;

    for (files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            if (show_headers) {
                if (printed_any) ctx.stdout.writeByte('\n') catch return 1;
                ctx.stdout.writeAll("==> standard input <==\n") catch return 1;
            }
            printed_any = true;
            headReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, delim) catch |err| {
                ctx.errFile("standard input", err);
                status = 1;
            };
            continue;
        }

        var file = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer file.close(ctx.io);

        if (show_headers) {
            if (printed_any) ctx.stdout.writeByte('\n') catch return 1;
            ctx.stdout.print("==> {s} <==\n", .{path}) catch return 1;
        }
        printed_any = true;

        var file_reader = file.reader(ctx.io, &read_buf);
        headReader(ctx.allocator, &file_reader.interface, ctx.stdout, mode, delim) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

fn parseCount(raw: []const u8) ?struct { negative: bool, count: u64 } {
    if (raw.len == 0) return null;
    if (raw[0] == '-') {
        const count = fmt_mod.parseByteSize(raw[1..]) catch return null;
        return .{ .negative = true, .count = count };
    }
    const stripped = if (raw[0] == '+') raw[1..] else raw;
    const count = fmt_mod.parseByteSize(stripped) catch return null;
    return .{ .negative = false, .count = count };
}

fn headReader(
    allocator: std.mem.Allocator,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    mode: Mode,
    delim: u8,
) !void {
    switch (mode) {
        .lines => |limit| {
            if (limit == 0) return;
            var remaining = limit;
            var buf: [8192]u8 = undefined;
            while (remaining > 0) {
                const n = r.readSliceShort(&buf) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;

                var start: usize = 0;
                while (start < n and remaining > 0) {
                    if (std.mem.indexOfScalarPos(u8, buf[0..n], start, delim)) |pos| {
                        try w.writeAll(buf[start .. pos + 1]);
                        start = pos + 1;
                        remaining -= 1;
                    } else {
                        try w.writeAll(buf[start..n]);
                        break;
                    }
                }
            }
        },
        .bytes => |limit| {
            var remaining = limit;
            var buf: [8192]u8 = undefined;
            while (remaining > 0) {
                const want: usize = @intCast(@min(remaining, buf.len));
                const n = r.readSliceShort(buf[0..want]) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;
                try w.writeAll(buf[0..n]);
                remaining -= n;
            }
        },
        .all_but_last_bytes => |skip| {
            if (skip == 0) {
                _ = try r.streamRemaining(w);
                return;
            }
            const skip_len: usize = std.math.cast(usize, skip) orelse return error.OutOfMemory;
            const ring = try allocator.alloc(u8, skip_len);
            defer allocator.free(ring);

            var filled: usize = 0;
            var head_pos: usize = 0;
            var buf: [8192]u8 = undefined;
            while (true) {
                const n = r.readSliceShort(&buf) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;
                for (buf[0..n]) |b| {
                    if (filled < skip_len) {
                        ring[filled] = b;
                        filled += 1;
                    } else {
                        try w.writeByte(ring[head_pos]);
                        ring[head_pos] = b;
                        head_pos = (head_pos + 1) % skip_len;
                    }
                }
            }
        },
        .all_but_last_lines => |skip| {
            if (skip == 0) {
                _ = try r.streamRemaining(w);
                return;
            }
            const skip_len: usize = std.math.cast(usize, skip) orelse return error.OutOfMemory;
            var lines: std.ArrayList([]u8) = .empty;
            defer {
                for (lines.items) |line| allocator.free(line);
                lines.deinit(allocator);
            }

            var cur: std.ArrayList(u8) = .empty;
            defer cur.deinit(allocator);

            var buf: [8192]u8 = undefined;
            while (true) {
                const n = r.readSliceShort(&buf) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;
                for (buf[0..n]) |b| {
                    try cur.append(allocator, b);
                    if (b == delim) {
                        const owned = try cur.toOwnedSlice(allocator);
                        try lines.append(allocator, owned);
                    }
                }
            }
            if (cur.items.len > 0) {
                const owned = try cur.toOwnedSlice(allocator);
                try lines.append(allocator, owned);
            }

            if (lines.items.len > skip_len) {
                const emit_count = lines.items.len - skip_len;
                for (lines.items[0..emit_count]) |line| {
                    try w.writeAll(line);
                }
            }
        },
    }
}

fn runTestHead(input: []const u8, args: []const []const u8) ![]u8 {
    var in_r: std.Io.Reader = .fixed(input);
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "head",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, args));
    return out_w.toOwnedSlice();
}

test "head -n, -5, -c, negative counts" {
    const input = "a\nb\nc\nd\ne\n";

    {
        const s = try runTestHead(input, &.{"-2"});
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("a\nb\n", s);
    }
    {
        const s = try runTestHead(input, &.{ "-n", "-2" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("a\nb\nc\n", s);
    }
    {
        const s = try runTestHead(input, &.{ "-c", "4" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("a\nb\n", s);
    }
    {
        const s = try runTestHead(input, &.{ "-c", "-4" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("a\nb\nc\n", s);
    }
}
