const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "tail",
    .summary = "output the last part of files",
    .run = run,
};

const help_text =
    \\Usage: tail [OPTION]... [FILE]...
    \\Print the last 10 lines of each FILE to standard output.
    \\With more than one FILE, precede each with a header giving the file name.
    \\
    \\  -c, --bytes=[+]NUM       output the last NUM bytes; or use -c +NUM to
    \\                           output starting with byte NUM of each file
    \\  -n, --lines=[+]NUM       output the last NUM lines, instead of the last 10;
    \\                           or use -n +NUM to output starting with line NUM
    \\  -q, --quiet, --silent    never output headers giving file names
    \\  -v, --verbose            always output headers giving file names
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
    last_lines: u64,
    from_line: u64, // 1-based
    last_bytes: u64,
    from_byte: u64, // 1-based
};

const HeaderMode = enum { auto, quiet, verbose };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    // Support legacy shorthand like `tail -5` -> `-n 5`.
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

    var mode: Mode = .{ .last_lines = 10 };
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
                        ctx.stdout.print("tail (zbox) {s}\n", .{build_options.version}) catch return 1;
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
                        mode = if (parsed.from_start)
                            .{ .from_line = parsed.count }
                        else
                            .{ .last_lines = parsed.count };
                    },
                    'c' => {
                        const raw = m.value.?;
                        const parsed = parseCount(raw) orelse {
                            ctx.errPrint("invalid number of bytes: '{s}'", .{raw});
                            return 1;
                        };
                        mode = if (parsed.from_start)
                            .{ .from_byte = parsed.count }
                        else
                            .{ .last_bytes = parsed.count };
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
        tailReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, delim) catch |err| {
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
            tailReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, delim) catch |err| {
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
        tailReader(ctx.allocator, &file_reader.interface, ctx.stdout, mode, delim) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

fn parseCount(raw: []const u8) ?struct { from_start: bool, count: u64 } {
    if (raw.len == 0) return null;
    if (raw[0] == '+') {
        const count = fmt_mod.parseByteSize(raw[1..]) catch return null;
        return .{ .from_start = true, .count = count };
    }
    const stripped = if (raw[0] == '-') raw[1..] else raw;
    const count = fmt_mod.parseByteSize(stripped) catch return null;
    return .{ .from_start = false, .count = count };
}

fn tailReader(
    allocator: std.mem.Allocator,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    mode: Mode,
    delim: u8,
) !void {
    switch (mode) {
        .from_line => |start_line| {
            var skip = if (start_line > 1) start_line - 1 else 0;
            var buf: [8192]u8 = undefined;
            while (true) {
                const n = r.readSliceShort(&buf) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;
                if (skip == 0) {
                    try w.writeAll(buf[0..n]);
                    continue;
                }
                var pos: usize = 0;
                while (pos < n and skip > 0) {
                    if (std.mem.indexOfScalarPos(u8, buf[0..n], pos, delim)) |idx| {
                        pos = idx + 1;
                        skip -= 1;
                    } else {
                        pos = n;
                        break;
                    }
                }
                if (pos < n) {
                    try w.writeAll(buf[pos..n]);
                }
            }
        },
        .from_byte => |start_byte| {
            var skip = if (start_byte > 1) start_byte - 1 else 0;
            var buf: [8192]u8 = undefined;
            while (true) {
                const n = r.readSliceShort(&buf) catch |err| switch (err) {
                    error.ReadFailed => return err,
                };
                if (n == 0) break;
                if (skip >= n) {
                    skip -= n;
                } else {
                    const start: usize = @intCast(skip);
                    skip = 0;
                    try w.writeAll(buf[start..n]);
                }
            }
        },
        .last_bytes => |keep| {
            if (keep == 0) return;
            const cap: usize = std.math.cast(usize, keep) orelse return error.OutOfMemory;
            const ring = try allocator.alloc(u8, cap);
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
                    if (filled < cap) {
                        ring[filled] = b;
                        filled += 1;
                    } else {
                        ring[head_pos] = b;
                        head_pos = (head_pos + 1) % cap;
                    }
                }
            }

            if (filled < cap) {
                try w.writeAll(ring[0..filled]);
            } else {
                try w.writeAll(ring[head_pos..cap]);
                try w.writeAll(ring[0..head_pos]);
            }
        },
        .last_lines => |keep| {
            if (keep == 0) return;
            const cap: usize = std.math.cast(usize, keep) orelse return error.OutOfMemory;
            const ring = try allocator.alloc(?[]u8, cap);
            defer {
                for (ring) |slot| if (slot) |s| allocator.free(s);
                allocator.free(ring);
            }
            @memset(ring, null);

            var count: usize = 0;
            var write_idx: usize = 0;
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
                        if (ring[write_idx]) |old| allocator.free(old);
                        ring[write_idx] = owned;
                        write_idx = (write_idx + 1) % cap;
                        if (count < cap) count += 1;
                    }
                }
            }
            if (cur.items.len > 0) {
                const owned = try cur.toOwnedSlice(allocator);
                if (ring[write_idx]) |old| allocator.free(old);
                ring[write_idx] = owned;
                write_idx = (write_idx + 1) % cap;
                if (count < cap) count += 1;
            }

            const start_idx = if (count < cap) 0 else write_idx;
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const idx = (start_idx + i) % cap;
                if (ring[idx]) |line| {
                    try w.writeAll(line);
                }
            }
        },
    }
}

fn runTestTail(input: []const u8, args: []const []const u8) ![]u8 {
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
        .prog_name = "tail",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, args));
    return out_w.toOwnedSlice();
}

test "tail -n, -n +N, -c, -c +N, -2" {
    const input = "a\nb\nc\nd\ne\n";

    {
        const s = try runTestTail(input, &.{"-2"});
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("d\ne\n", s);
    }
    {
        const s = try runTestTail(input, &.{ "-n", "+3" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("c\nd\ne\n", s);
    }
    {
        const s = try runTestTail(input, &.{ "-c", "4" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("d\ne\n", s);
    }
    {
        const s = try runTestTail(input, &.{ "-c", "+5" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("c\nd\ne\n", s);
    }
}
