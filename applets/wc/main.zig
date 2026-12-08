const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "wc",
    .summary = "print newline, word, and byte counts for each file",
    .run = run,
};

const help_text =
    \\Usage: wc [OPTION]... [FILE]...
    \\Print newline, word, and byte counts for each FILE, and a total line if
    \\more than one FILE is specified.
    \\
    \\  -c, --bytes            print the byte counts
    \\  -m, --chars            print the character counts
    \\  -l, --lines            print the newline counts
    \\  -L, --max-line-length  print the maximum display width
    \\  -w, --words            print the word counts
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'c', .long = "bytes" },
    .{ .short = 'm', .long = "chars" },
    .{ .short = 'l', .long = "lines" },
    .{ .short = 'L', .long = "max-line-length" },
    .{ .short = 'w', .long = "words" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Flags = struct {
    lines: bool = false,
    words: bool = false,
    chars: bool = false,
    bytes: bool = false,
    max_line_len: bool = false,

    fn countSelected(self: Flags) usize {
        var n: usize = 0;
        if (self.lines) n += 1;
        if (self.words) n += 1;
        if (self.chars) n += 1;
        if (self.bytes) n += 1;
        if (self.max_line_len) n += 1;
        return n;
    }
};

const Counts = struct {
    lines: u64 = 0,
    words: u64 = 0,
    chars: u64 = 0,
    bytes: u64 = 0,
    max_line_len: u64 = 0,

    fn add(self: *Counts, other: Counts) void {
        self.lines += other.lines;
        self.words += other.words;
        self.chars += other.chars;
        self.bytes += other.bytes;
        self.max_line_len = @max(self.max_line_len, other.max_line_len);
    }

    fn maxValue(self: Counts, flags: Flags) u64 {
        var m: u64 = 0;
        if (flags.lines) m = @max(m, self.lines);
        if (flags.words) m = @max(m, self.words);
        if (flags.chars) m = @max(m, self.chars);
        if (flags.bytes) m = @max(m, self.bytes);
        if (flags.max_line_len) m = @max(m, self.max_line_len);
        return m;
    }
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var flags: Flags = .{};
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
                        ctx.stdout.print("wc (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'l' => flags.lines = true,
                    'w' => flags.words = true,
                    'c' => flags.bytes = true,
                    'm' => flags.chars = true,
                    'L' => flags.max_line_len = true,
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

    if (flags.countSelected() == 0) {
        flags.lines = true;
        flags.words = true;
        flags.bytes = true;
    }

    if (files.items.len == 0) {
        const counts = countReader(ctx.stdin) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        const width: usize = if (flags.countSelected() == 1) 1 else 7;
        printRow(ctx.stdout, counts, flags, width, null) catch return 1;
        return 0;
    }

    const Result = struct {
        path: []const u8,
        counts: Counts,
    };
    var results: std.ArrayList(Result) = .empty;
    defer results.deinit(ctx.allocator);

    var total: Counts = .{};
    var status: u8 = 0;
    var read_buf: [16 * 1024]u8 = undefined;

    for (files.items) |path| {
        const counts = blk: {
            if (std.mem.eql(u8, path, "-")) {
                break :blk countReader(ctx.stdin) catch |err| {
                    ctx.errFile("-", err);
                    status = 1;
                    continue;
                };
            }
            var file = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            defer file.close(ctx.io);

            var file_reader = file.reader(ctx.io, &read_buf);
            break :blk countReader(&file_reader.interface) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
        };

        total.add(counts);
        results.append(ctx.allocator, .{ .path = path, .counts = counts }) catch return 1;
    }

    const max_num = total.maxValue(flags);
    const width: usize = if (files.items.len == 1 and flags.countSelected() == 1)
        1
    else
        digitCount(max_num);

    for (results.items) |res| {
        printRow(ctx.stdout, res.counts, flags, width, res.path) catch return 1;
    }
    if (files.items.len > 1) {
        printRow(ctx.stdout, total, flags, width, "total") catch return 1;
    }

    return status;
}

fn countReader(r: *std.Io.Reader) !Counts {
    var c: Counts = .{};
    var in_word = false;
    var cur_line_len: u64 = 0;
    var buf: [16 * 1024]u8 = undefined;

    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;

        c.bytes += n;
        for (buf[0..n]) |b| {
            // UTF-8 code point boundary: any byte that is not a continuation byte (10xxxxxx).
            const is_utf8_start = (b & 0xC0) != 0x80;
            if (is_utf8_start) {
                c.chars += 1;
            }

            if (b == '\n') {
                c.lines += 1;
                if (cur_line_len > c.max_line_len) c.max_line_len = cur_line_len;
                cur_line_len = 0;
                in_word = false;
            } else if (b == '\t') {
                cur_line_len = (cur_line_len + 8) & ~@as(u64, 7);
                in_word = false;
            } else if (b == ' ' or b == '\r' or b == 0x0B or b == 0x0C) {
                if (b == ' ') cur_line_len += 1;
                in_word = false;
            } else {
                if (!in_word) {
                    in_word = true;
                    c.words += 1;
                }
                if (is_utf8_start and b >= 0x20 and b != 0x7F) {
                    cur_line_len += 1;
                }
            }
        }
    }

    if (cur_line_len > c.max_line_len) {
        c.max_line_len = cur_line_len;
    }
    return c;
}

fn printRow(w: *std.Io.Writer, c: Counts, flags: Flags, width: usize, name: ?[]const u8) std.Io.Writer.Error!void {
    var first = true;
    if (flags.lines) {
        try printField(w, c.lines, width, &first);
    }
    if (flags.words) {
        try printField(w, c.words, width, &first);
    }
    if (flags.chars) {
        try printField(w, c.chars, width, &first);
    }
    if (flags.bytes) {
        try printField(w, c.bytes, width, &first);
    }
    if (flags.max_line_len) {
        try printField(w, c.max_line_len, width, &first);
    }
    if (name) |n| {
        try w.print(" {s}", .{n});
    }
    try w.writeByte('\n');
}

fn printField(w: *std.Io.Writer, val: u64, width: usize, first: *bool) std.Io.Writer.Error!void {
    if (!first.*) try w.writeByte(' ');
    first.* = false;

    var num_buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&num_buf, "{d}", .{val}) catch unreachable;
    if (s.len < width) {
        var pad = width - s.len;
        while (pad > 0) : (pad -= 1) {
            try w.writeByte(' ');
        }
    }
    try w.writeAll(s);
}

fn digitCount(n: u64) usize {
    var v = n;
    var count: usize = 1;
    while (v >= 10) : (v /= 10) {
        count += 1;
    }
    return count;
}

test "wc counts lines, words, UTF-8 chars, bytes, and max line length" {
    const input = "привет мир\nhello\n";
    var in_r: std.Io.Reader = .fixed(input);
    const counts = try countReader(&in_r);

    try std.testing.expectEqual(@as(u64, 2), counts.lines);
    try std.testing.expectEqual(@as(u64, 3), counts.words);
    try std.testing.expectEqual(@as(u64, 17), counts.chars); // 6+1+3+1 + 5+1
    try std.testing.expectEqual(@as(u64, input.len), counts.bytes);
    try std.testing.expectEqual(@as(u64, 10), counts.max_line_len);
}

test "wc prints totals for multiple files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one two\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "three\nfour\n" });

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
        .prog_name = "wc",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-l", "a.txt", "b.txt" }));
    try std.testing.expectEqualStrings("1 a.txt\n2 b.txt\n3 total\n", out_w.written());
}
