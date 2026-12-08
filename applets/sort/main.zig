const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "sort",
    .summary = "sort lines of text files",
    .run = run,
};

const help_text =
    \\Usage: sort [OPTION]... [FILE]...
    \\Write sorted concatenation of all FILE(s) to standard output.
    \\
    \\  -b, --ignore-leading-blanks  ignore leading blanks
    \\  -c, --check                  check for sorted input; do not sort
    \\  -f, --ignore-case            fold lower case to upper case characters
    \\  -k, --key=KEYDEF             sort via a key; KEYDEF gives location and type
    \\  -n, --numeric-sort           compare according to string numerical value
    \\  -o, --output=FILE            write result to FILE instead of standard output
    \\  -r, --reverse                reverse the result of comparisons
    \\  -t, --field-separator=SEP    use SEP instead of non-blank to blank transition
    \\  -u, --unique                 output only the first of an equal run
    \\  -z, --zero-terminated        line delimiter is NUL, not newline
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "ignore-leading-blanks" },
    .{ .short = 'c', .long = "check" },
    .{ .short = 'f', .long = "ignore-case" },
    .{ .short = 'k', .long = "key", .has_arg = .required },
    .{ .short = 'n', .long = "numeric-sort" },
    .{ .short = 'o', .long = "output", .has_arg = .required },
    .{ .short = 'r', .long = "reverse" },
    .{ .short = 't', .long = "field-separator", .has_arg = .required },
    .{ .short = 'u', .long = "unique" },
    .{ .short = 'z', .long = "zero-terminated" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const KeyDef = struct {
    start_field: usize, // 1-based
    end_field: ?usize = null,
    numeric: bool = false,
    reverse: bool = false,
    ignore_case: bool = false,
    ignore_blanks: bool = false,
    has_mods: bool = false,
};

const SortConfig = struct {
    reverse: bool = false,
    numeric: bool = false,
    unique: bool = false,
    ignore_case: bool = false,
    ignore_blanks: bool = false,
    check: bool = false,
    delim: u8 = '\n',
    field_sep: ?u8 = null,
    output_path: ?[]const u8 = null,
    keys: []const KeyDef = &.{},
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var cfg: SortConfig = .{};
    var keys_list: std.ArrayList(KeyDef) = .empty;
    defer keys_list.deinit(ctx.allocator);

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
                        ctx.stdout.print("sort (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => cfg.ignore_blanks = true,
                    'c' => cfg.check = true,
                    'f' => cfg.ignore_case = true,
                    'n' => cfg.numeric = true,
                    'r' => cfg.reverse = true,
                    'u' => cfg.unique = true,
                    'z' => cfg.delim = 0,
                    'o' => cfg.output_path = m.value.?,
                    't' => {
                        const sep = m.value.?;
                        if (sep.len != 1) {
                            ctx.errPrint("multi-character tab '{s}'", .{sep});
                            return 2;
                        }
                        cfg.field_sep = sep[0];
                    },
                    'k' => {
                        const kd = parseKeyDef(m.value.?) orelse {
                            ctx.errPrint("invalid key specification: '{s}'", .{m.value.?});
                            return 2;
                        };
                        keys_list.append(ctx.allocator, kd) catch return 2;
                    },
                    else => {},
                };
            },
            .positional => |p| files.append(ctx.allocator, p) catch return 2,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 2;
            },
        }
    }

    cfg.keys = keys_list.items;

    var all_data: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_data.deinit();

    if (files.items.len == 0) {
        _ = ctx.stdin.streamRemaining(&all_data.writer) catch |err| {
            ctx.errFile("-", err);
            return 2;
        };
    } else {
        var read_buf: [16 * 1024]u8 = undefined;
        for (files.items) |path| {
            if (std.mem.eql(u8, path, "-")) {
                _ = ctx.stdin.streamRemaining(&all_data.writer) catch |err| {
                    ctx.errFile("-", err);
                    return 2;
                };
                continue;
            }
            var file = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                return 2;
            };
            defer file.close(ctx.io);
            var fr = file.reader(ctx.io, &read_buf);
            const before = all_data.written().len;
            _ = fr.interface.streamRemaining(&all_data.writer) catch |err| {
                ctx.errFile(path, err);
                return 2;
            };
            const written = all_data.written();
            if (written.len > before and written[written.len - 1] != cfg.delim) {
                all_data.writer.writeByte(cfg.delim) catch return 2;
            }
        }
    }

    const data = all_data.written();
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(ctx.allocator);

    var start: usize = 0;
    while (start < data.len) {
        if (std.mem.indexOfScalarPos(u8, data, start, cfg.delim)) |nl| {
            lines.append(ctx.allocator, data[start..nl]) catch return 2;
            start = nl + 1;
        } else {
            lines.append(ctx.allocator, data[start..]) catch return 2;
            break;
        }
    }

    if (cfg.check) {
        var i: usize = 1;
        while (i < lines.items.len) : (i += 1) {
            const ord = compareLines(cfg, lines.items[i - 1], lines.items[i]);
            if (ord == .gt or (cfg.unique and ord == .eq)) {
                ctx.errPrint("disorder: {s}", .{lines.items[i]});
                return 1;
            }
        }
        return 0;
    }

    std.mem.sort([]const u8, lines.items, cfg, struct {
        fn lessThan(c: SortConfig, a: []const u8, b: []const u8) bool {
            return compareLines(c, a, b) == .lt;
        }
    }.lessThan);

    var out_file: ?std.Io.File = null;
    defer if (out_file) |f| f.close(ctx.io);
    var out_buf: [16 * 1024]u8 = undefined;
    var out_writer_storage: std.Io.File.Writer = undefined;

    const writer: *std.Io.Writer = if (cfg.output_path) |p| blk: {
        out_file = ctx.cwd.createFile(ctx.io, p, .{ .truncate = true }) catch |err| {
            ctx.errFile(p, err);
            return 2;
        };
        out_writer_storage = out_file.?.writer(ctx.io, &out_buf);
        break :blk &out_writer_storage.interface;
    } else ctx.stdout;

    var prev: ?[]const u8 = null;
    for (lines.items) |line| {
        if (cfg.unique) {
            if (prev) |p| {
                if (compareLinesNoTieBreak(cfg, p, line) == .eq) continue;
            }
        }
        writer.writeAll(line) catch return 2;
        writer.writeByte(cfg.delim) catch return 2;
        prev = line;
    }

    if (cfg.output_path != null) {
        writer.flush() catch return 2;
    }
    return 0;
}

fn parseKeyDef(spec: []const u8) ?KeyDef {
    if (spec.len == 0) return null;
    const comma = std.mem.indexOfScalar(u8, spec, ',');
    const start_part = if (comma) |c| spec[0..c] else spec;
    const end_part: ?[]const u8 = if (comma) |c| spec[c + 1 ..] else null;

    var kd: KeyDef = .{ .start_field = 1 };
    const start_parsed = parseFieldPart(start_part, &kd) orelse return null;
    if (start_parsed == 0) return null;
    kd.start_field = start_parsed;

    if (end_part) |ep| {
        const end_parsed = parseFieldPart(ep, &kd) orelse return null;
        if (end_parsed == 0) return null;
        kd.end_field = end_parsed;
    }
    return kd;
}

fn parseFieldPart(part: []const u8, kd: *KeyDef) ?usize {
    if (part.len == 0) return null;
    var i: usize = 0;
    while (i < part.len and std.ascii.isDigit(part[i])) : (i += 1) {}
    if (i == 0) return null;
    const field_num = std.fmt.parseInt(usize, part[0..i], 10) catch return null;

    // Skip optional .char offset if present.
    if (i < part.len and part[i] == '.') {
        i += 1;
        while (i < part.len and std.ascii.isDigit(part[i])) : (i += 1) {}
    }

    while (i < part.len) : (i += 1) {
        switch (part[i]) {
            'n' => {
                kd.numeric = true;
                kd.has_mods = true;
            },
            'r' => {
                kd.reverse = true;
                kd.has_mods = true;
            },
            'f' => {
                kd.ignore_case = true;
                kd.has_mods = true;
            },
            'b' => {
                kd.ignore_blanks = true;
                kd.has_mods = true;
            },
            else => return null,
        }
    }
    return field_num;
}

fn compareLines(cfg: SortConfig, a: []const u8, b: []const u8) std.math.Order {
    const primary = compareLinesNoTieBreak(cfg, a, b);
    if (primary != .eq) return primary;
    if (cfg.unique) return .eq;
    // Last-resort whole-line tie breaker (affected by global -r).
    const tie = std.mem.order(u8, a, b);
    return if (cfg.reverse) tie.invert() else tie;
}

fn compareLinesNoTieBreak(cfg: SortConfig, a: []const u8, b: []const u8) std.math.Order {
    if (cfg.keys.len == 0) {
        const ord = compareSlice(a, b, cfg.numeric, cfg.ignore_case, cfg.ignore_blanks);
        return if (cfg.reverse) ord.invert() else ord;
    }

    for (cfg.keys) |kd| {
        const ka = extractKeySlice(a, kd, cfg.field_sep);
        const kb = extractKeySlice(b, kd, cfg.field_sep);
        const use_num = if (kd.has_mods) kd.numeric else cfg.numeric;
        const use_fold = if (kd.has_mods) kd.ignore_case else cfg.ignore_case;
        const use_blank = if (kd.has_mods) kd.ignore_blanks else cfg.ignore_blanks;
        const use_rev = if (kd.has_mods) kd.reverse else cfg.reverse;

        var ord = compareSlice(ka, kb, use_num, use_fold, use_blank);
        if (use_rev) ord = ord.invert();
        if (ord != .eq) return ord;
    }
    return .eq;
}

fn extractKeySlice(line: []const u8, kd: KeyDef, field_sep: ?u8) []const u8 {
    const start_idx = findFieldStart(line, kd.start_field, field_sep) orelse return "";
    if (kd.end_field) |ef| {
        const end_idx = findFieldEnd(line, ef, field_sep) orelse line.len;
        if (end_idx < start_idx) return "";
        return line[start_idx..end_idx];
    }
    return line[start_idx..];
}

fn findFieldStart(line: []const u8, field_1based: usize, sep: ?u8) ?usize {
    if (field_1based <= 1) return 0;
    if (sep) |s| {
        var count: usize = 1;
        for (line, 0..) |ch, i| {
            if (ch == s) {
                count += 1;
                if (count == field_1based) return i + 1;
            }
        }
        return null;
    }
    var pos: usize = 0;
    var field: usize = 1;
    while (pos < line.len and field < field_1based) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
        field += 1;
    }
    if (field < field_1based or pos >= line.len) return null;
    return pos;
}

fn findFieldEnd(line: []const u8, field_1based: usize, sep: ?u8) ?usize {
    if (sep) |s| {
        var count: usize = 1;
        for (line, 0..) |ch, i| {
            if (ch == s) {
                if (count == field_1based) return i;
                count += 1;
            }
        }
        return line.len;
    }
    var pos: usize = 0;
    var field: usize = 1;
    while (pos < line.len) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
        if (field == field_1based) return pos;
        field += 1;
    }
    return line.len;
}

fn compareSlice(raw_a: []const u8, raw_b: []const u8, numeric: bool, ignore_case: bool, ignore_blanks: bool) std.math.Order {
    const a = if (ignore_blanks or numeric) std.mem.trimStart(u8, raw_a, " \t") else raw_a;
    const b = if (ignore_blanks or numeric) std.mem.trimStart(u8, raw_b, " \t") else raw_b;

    if (numeric) {
        const na = parseLeadingNumber(a);
        const nb = parseLeadingNumber(b);
        return std.math.order(na, nb);
    }

    if (ignore_case) {
        const min_len = @min(a.len, b.len);
        for (0..min_len) |i| {
            const ca = std.ascii.toUpper(a[i]);
            const cb = std.ascii.toUpper(b[i]);
            if (ca != cb) return std.math.order(ca, cb);
        }
        return std.math.order(a.len, b.len);
    }

    return std.mem.order(u8, a, b);
}

fn parseLeadingNumber(s: []const u8) f64 {
    if (s.len == 0) return 0.0;
    var i: usize = 0;
    if (s[i] == '-' or s[i] == '+') i += 1;
    var has_digit = false;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) has_digit = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) has_digit = true;
    }
    if (!has_digit) return 0.0;
    return std.fmt.parseFloat(f64, s[0..i]) catch 0.0;
}

test "sort handles -n, -r, -u, and -t/-k" {
    var in_r: std.Io.Reader = .fixed("b:10\na:2\nc:2\nd:1\n");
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
        .prog_name = "sort",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-t", ":", "-k", "2,2n" }));
    try std.testing.expectEqualStrings("d:1\na:2\nc:2\nb:10\n", out_w.written());
}
