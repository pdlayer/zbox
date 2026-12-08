const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "cut",
    .summary = "remove sections from each line of files",
    .run = run,
};

const help_text =
    \\Usage: cut OPTION... [FILE]...
    \\Print selected parts of lines from each FILE to standard output.
    \\
    \\  -b, --bytes=LIST          select only these bytes
    \\  -c, --characters=LIST     select only these characters
    \\  -d, --delimiter=DELIM     use DELIM instead of TAB for field delimiter
    \\  -f, --fields=LIST         select only these fields
    \\  -s, --only-delimited      do not print lines not containing delimiters
    \\      --complement          complement the set of selected bytes, chars or fields
    \\      --output-delimiter=S  use S as the output delimiter
    \\  -z, --zero-terminated     line delimiter is NUL, not newline
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "bytes", .has_arg = .required },
    .{ .short = 'c', .long = "characters", .has_arg = .required },
    .{ .short = 'd', .long = "delimiter", .has_arg = .required },
    .{ .short = 'f', .long = "fields", .has_arg = .required },
    .{ .short = 's', .long = "only-delimited" },
    .{ .long = "complement" },
    .{ .long = "output-delimiter", .has_arg = .required },
    .{ .short = 'z', .long = "zero-terminated" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const CutMode = enum { none, bytes, chars, fields };

const Range = struct {
    start: usize, // 1-based inclusive
    end: usize, // 1-based inclusive (std.math.maxInt(usize) = open-ended)
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode: CutMode = .none;
    var list_spec: ?[]const u8 = null;
    var delim: u8 = '\t';
    var delim_set = false;
    var out_delim: ?[]const u8 = null;
    var only_delimited = false;
    var complement = false;
    var line_delim: u8 = '\n';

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
                        ctx.stdout.print("cut (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "complement")) {
                        complement = true;
                        continue;
                    }
                    if (std.mem.eql(u8, long, "output-delimiter")) {
                        out_delim = m.value.?;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => {
                        if (mode != .none) {
                            ctx.errPrint("only one type of list may be specified", .{});
                            return 1;
                        }
                        mode = .bytes;
                        list_spec = m.value.?;
                    },
                    'c' => {
                        if (mode != .none) {
                            ctx.errPrint("only one type of list may be specified", .{});
                            return 1;
                        }
                        mode = .chars;
                        list_spec = m.value.?;
                    },
                    'f' => {
                        if (mode != .none) {
                            ctx.errPrint("only one type of list may be specified", .{});
                            return 1;
                        }
                        mode = .fields;
                        list_spec = m.value.?;
                    },
                    'd' => {
                        const d = m.value.?;
                        if (d.len != 1) {
                            ctx.errPrint("the delimiter must be a single character", .{});
                            return 1;
                        }
                        delim = d[0];
                        delim_set = true;
                    },
                    's' => only_delimited = true,
                    'z' => line_delim = 0,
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

    if (mode == .none or list_spec == null) {
        ctx.errPrint("you must specify a list of bytes, characters, or fields", .{});
        return 1;
    }
    if (mode != .fields and (delim_set or only_delimited)) {
        ctx.errPrint("an input delimiter may be specified only when operating on fields", .{});
        return 1;
    }

    const ranges = parseRanges(ctx.allocator, list_spec.?) catch {
        ctx.errPrint("invalid range specification: '{s}'", .{list_spec.?});
        return 1;
    };
    defer ctx.allocator.free(ranges);

    const eff_out_delim: []const u8 = out_delim orelse if (mode == .fields) (&[_]u8{delim})[0..1] else "";

    if (files.items.len == 0) {
        cutReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, ranges, delim, eff_out_delim, only_delimited, complement, line_delim) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        return 0;
    }

    var status: u8 = 0;
    var read_buf: [16 * 1024]u8 = undefined;
    for (files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            cutReader(ctx.allocator, ctx.stdin, ctx.stdout, mode, ranges, delim, eff_out_delim, only_delimited, complement, line_delim) catch |err| {
                ctx.errFile("-", err);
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
        var fr = file.reader(ctx.io, &read_buf);
        cutReader(ctx.allocator, &fr.interface, ctx.stdout, mode, ranges, delim, eff_out_delim, only_delimited, complement, line_delim) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

fn parseRanges(allocator: std.mem.Allocator, spec: []const u8) ![]Range {
    if (spec.len == 0) return error.InvalidRange;
    var list: std.ArrayList(Range) = .empty;
    errdefer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |part| {
        if (part.len == 0) return error.InvalidRange;
        if (std.mem.indexOfScalar(u8, part, '-')) |dash| {
            const left = part[0..dash];
            const right = part[dash + 1 ..];
            if (left.len == 0 and right.len == 0) return error.InvalidRange;
            const start: usize = if (left.len == 0) 1 else try std.fmt.parseInt(usize, left, 10);
            const end: usize = if (right.len == 0) std.math.maxInt(usize) else try std.fmt.parseInt(usize, right, 10);
            if (start == 0 or end == 0 or start > end) return error.InvalidRange;
            try list.append(allocator, .{ .start = start, .end = end });
        } else {
            const n = try std.fmt.parseInt(usize, part, 10);
            if (n == 0) return error.InvalidRange;
            try list.append(allocator, .{ .start = n, .end = n });
        }
    }

    std.mem.sort(Range, list.items, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.lessThan);

    // Merge overlapping/adjacent ranges.
    var merged: std.ArrayList(Range) = .empty;
    errdefer merged.deinit(allocator);
    for (list.items) |r| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (last.end == std.math.maxInt(usize) or r.start <= last.end + 1) {
                last.end = @max(last.end, r.end);
                continue;
            }
        }
        try merged.append(allocator, r);
    }
    list.deinit(allocator);
    return merged.toOwnedSlice(allocator);
}

fn isSelected(pos_1based: usize, ranges: []const Range, complement: bool) bool {
    var in_range = false;
    for (ranges) |r| {
        if (pos_1based >= r.start and pos_1based <= r.end) {
            in_range = true;
            break;
        }
    }
    return if (complement) !in_range else in_range;
}

fn cutReader(
    allocator: std.mem.Allocator,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    mode: CutMode,
    ranges: []const Range,
    delim: u8,
    out_delim: []const u8,
    only_delimited: bool,
    complement: bool,
    line_delim: u8,
) !void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;

        for (buf[0..n]) |b| {
            if (b == line_delim) {
                try cutLine(w, line_buf.items, mode, ranges, delim, out_delim, only_delimited, complement, line_delim);
                line_buf.clearRetainingCapacity();
            } else {
                try line_buf.append(allocator, b);
            }
        }
    }
    if (line_buf.items.len > 0) {
        try cutLine(w, line_buf.items, mode, ranges, delim, out_delim, only_delimited, complement, line_delim);
    }
}

fn cutLine(
    w: *std.Io.Writer,
    line: []const u8,
    mode: CutMode,
    ranges: []const Range,
    delim: u8,
    out_delim: []const u8,
    only_delimited: bool,
    complement: bool,
    line_delim: u8,
) std.Io.Writer.Error!void {
    switch (mode) {
        .bytes => {
            for (line, 1..) |b, idx| {
                if (isSelected(idx, ranges, complement)) {
                    try w.writeByte(b);
                }
            }
            try w.writeByte(line_delim);
        },
        .chars => {
            var i: usize = 0;
            var char_idx: usize = 1;
            while (i < line.len) : (char_idx += 1) {
                const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
                const end = @min(line.len, i + len);
                if (isSelected(char_idx, ranges, complement)) {
                    try w.writeAll(line[i..end]);
                }
                i = end;
            }
            try w.writeByte(line_delim);
        },
        .fields => {
            if (std.mem.indexOfScalar(u8, line, delim) == null) {
                if (!only_delimited) {
                    try w.writeAll(line);
                    try w.writeByte(line_delim);
                }
                return;
            }

            var it = std.mem.splitScalar(u8, line, delim);
            var field_idx: usize = 1;
            var printed_any = false;
            while (it.next()) |field| : (field_idx += 1) {
                if (isSelected(field_idx, ranges, complement)) {
                    if (printed_any) try w.writeAll(out_delim);
                    try w.writeAll(field);
                    printed_any = true;
                }
            }
            try w.writeByte(line_delim);
        },
        .none => unreachable,
    }
}

test "cut selects fields, bytes, and respects -s" {
    var in_r: std.Io.Reader = .fixed("a:b:c:d\nno-delim\n1:2:3\n");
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
        .prog_name = "cut",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-d", ":", "-f", "1,3", "-s" }));
    try std.testing.expectEqualStrings("a:c\n1:3\n", out_w.written());
}
