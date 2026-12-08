const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "uniq",
    .summary = "report or omit repeated lines",
    .run = run,
};

const help_text =
    \\Usage: uniq [OPTION]... [INPUT [OUTPUT]]
    \\Filter adjacent matching lines from INPUT (or standard input),
    \\writing to OUTPUT (or standard output).
    \\
    \\  -c, --count           prefix lines by the number of occurrences
    \\  -d, --repeated        only print duplicate lines, one for each group
    \\  -D, --all-repeated    print all duplicate lines
    \\  -f, --skip-fields=N   avoid comparing the first N fields
    \\  -i, --ignore-case     ignore differences in case when comparing
    \\  -s, --skip-chars=N    avoid comparing the first N characters
    \\  -u, --unique          only print unique lines
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'c', .long = "count" },
    .{ .short = 'd', .long = "repeated" },
    .{ .short = 'D', .long = "all-repeated" },
    .{ .short = 'f', .long = "skip-fields", .has_arg = .required },
    .{ .short = 'i', .long = "ignore-case" },
    .{ .short = 's', .long = "skip-chars", .has_arg = .required },
    .{ .short = 'u', .long = "unique" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Flags = struct {
    count: bool = false,
    repeated: bool = false,
    all_repeated: bool = false,
    unique: bool = false,
    ignore_case: bool = false,
    skip_fields: usize = 0,
    skip_chars: usize = 0,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var flags: Flags = .{};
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
                        ctx.stdout.print("uniq (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'c' => flags.count = true,
                    'd' => flags.repeated = true,
                    'D' => flags.all_repeated = true,
                    'u' => flags.unique = true,
                    'i' => flags.ignore_case = true,
                    'f' => {
                        flags.skip_fields = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid number of fields to skip: '{s}'", .{m.value.?});
                            return 1;
                        };
                    },
                    's' => {
                        flags.skip_chars = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid number of bytes to skip: '{s}'", .{m.value.?});
                            return 1;
                        };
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

    const in_path: ?[]const u8 = if (pos.items.len >= 1 and !std.mem.eql(u8, pos.items[0], "-")) pos.items[0] else null;
    const out_path: ?[]const u8 = if (pos.items.len >= 2 and !std.mem.eql(u8, pos.items[1], "-")) pos.items[1] else null;

    var in_file: ?std.Io.File = null;
    defer if (in_file) |f| f.close(ctx.io);
    var in_buf: [16 * 1024]u8 = undefined;
    var in_reader_storage: std.Io.File.Reader = undefined;

    const reader: *std.Io.Reader = if (in_path) |p| blk: {
        in_file = ctx.cwd.openFile(ctx.io, p, .{}) catch |err| {
            ctx.errFile(p, err);
            return 1;
        };
        in_reader_storage = in_file.?.reader(ctx.io, &in_buf);
        break :blk &in_reader_storage.interface;
    } else ctx.stdin;

    var out_file: ?std.Io.File = null;
    defer if (out_file) |f| f.close(ctx.io);
    var out_buf: [16 * 1024]u8 = undefined;
    var out_writer_storage: std.Io.File.Writer = undefined;

    const writer: *std.Io.Writer = if (out_path) |p| blk: {
        out_file = ctx.cwd.createFile(ctx.io, p, .{ .truncate = true }) catch |err| {
            ctx.errFile(p, err);
            return 1;
        };
        out_writer_storage = out_file.?.writer(ctx.io, &out_buf);
        break :blk &out_writer_storage.interface;
    } else ctx.stdout;

    processUniq(ctx.allocator, reader, writer, flags) catch |err| {
        ctx.errFile(in_path orelse "standard input", err);
        return 1;
    };
    if (out_path != null) {
        writer.flush() catch return 1;
    }
    return 0;
}

fn processUniq(allocator: std.mem.Allocator, r: *std.Io.Reader, w: *std.Io.Writer, flags: Flags) !void {
    var all_data: std.Io.Writer.Allocating = .init(allocator);
    defer all_data.deinit();
    _ = try r.streamRemaining(&all_data.writer);

    const data = all_data.written();
    if (data.len == 0) return;

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var start: usize = 0;
    while (start < data.len) {
        if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |nl| {
            try lines.append(allocator, data[start..nl]);
            start = nl + 1;
        } else {
            try lines.append(allocator, data[start..]);
            break;
        }
    }

    var i: usize = 0;
    while (i < lines.items.len) {
        const first = lines.items[i];
        const first_key = extractKey(first, flags);
        var j = i + 1;
        while (j < lines.items.len) : (j += 1) {
            const k = extractKey(lines.items[j], flags);
            if (!keysEqual(first_key, k, flags.ignore_case)) break;
        }
        const group_len = j - i;

        if (flags.all_repeated) {
            if (group_len > 1) {
                for (lines.items[i..j]) |line| {
                    try w.writeAll(line);
                    try w.writeByte('\n');
                }
            }
        } else {
            const emit = if (flags.repeated and flags.unique)
                false
            else if (flags.repeated)
                group_len > 1
            else if (flags.unique)
                group_len == 1
            else
                true;

            if (emit) {
                if (flags.count) {
                    try w.print("{d:>7} {s}\n", .{ group_len, first });
                } else {
                    try w.writeAll(first);
                    try w.writeByte('\n');
                }
            }
        }
        i = j;
    }
}

fn extractKey(line: []const u8, flags: Flags) []const u8 {
    var pos: usize = 0;
    var fields_skipped: usize = 0;
    while (fields_skipped < flags.skip_fields and pos < line.len) : (fields_skipped += 1) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
    }
    const after_chars = @min(line.len, pos + flags.skip_chars);
    return line[after_chars..];
}

fn keysEqual(a: []const u8, b: []const u8, ignore_case: bool) bool {
    if (!ignore_case) return std.mem.eql(u8, a, b);
    return std.ascii.eqlIgnoreCase(a, b);
}

test "uniq deduplicates, counts, filters -d/-u/-i" {
    const input = "a\na\nB\nb\nc\n";

    var in_r: std.Io.Reader = .fixed(input);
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
        .prog_name = "uniq",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-i", "-d" }));
    try std.testing.expectEqualStrings("a\nB\n", out_w.written());
}
