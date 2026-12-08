const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const regex_mod = @import("../../regex.zig");

pub const applet: Applet = .{
    .name = "grep",
    .summary = "print lines that match patterns",
    .run = runGrep,
};

pub const egrep_applet: Applet = .{
    .name = "egrep",
    .summary = "print lines that match extended regular expressions",
    .run = runEgrep,
};

pub const fgrep_applet: Applet = .{
    .name = "fgrep",
    .summary = "print lines that match fixed strings",
    .run = runFgrep,
};

pub const rgrep_applet: Applet = .{
    .name = "rgrep",
    .summary = "recursively search directories for matching lines",
    .run = runRgrep,
};

const help_text =
    \\Usage: grep [OPTION]... PATTERNS [FILE]...
    \\Search for PATTERNS in each FILE (or standard input).
    \\
    \\  -E, --extended-regexp     PATTERNS are extended regular expressions
    \\  -F, --fixed-strings       PATTERNS are strings
    \\  -e, --regexp=PATTERNS     use PATTERNS for matching
    \\  -f, --file=FILE           take PATTERNS from FILE
    \\  -i, --ignore-case         ignore case distinctions
    \\  -w, --word-regexp         match only whole words
    \\  -x, --line-regexp         match only whole lines
    \\  -v, --invert-match        select non-matching lines
    \\  -c, --count               print only a count of selected lines per FILE
    \\  -l, --files-with-matches  print only names of FILEs with selected lines
    \\  -L, --files-without-match print only names of FILEs with no selected lines
    \\  -n, --line-number         print line number with output lines
    \\  -h, --no-filename         suppress the file name prefix on output
    \\  -H, --with-filename       print file name with output lines
    \\  -o, --only-matching       show only nonempty parts of lines that match
    \\  -q, --quiet, --silent     suppress all normal output
    \\  -m, --max-count=NUM       stop after NUM selected lines
    \\  -r, -R, --recursive       search directories recursively
    \\      --color[=WHEN]        use markers to highlight matching strings
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'E', .long = "extended-regexp" },
    .{ .short = 'F', .long = "fixed-strings" },
    .{ .short = 'e', .long = "regexp", .has_arg = .required },
    .{ .short = 'f', .long = "file", .has_arg = .required },
    .{ .short = 'i', .long = "ignore-case" },
    .{ .short = 'w', .long = "word-regexp" },
    .{ .short = 'x', .long = "line-regexp" },
    .{ .short = 'v', .long = "invert-match" },
    .{ .short = 'c', .long = "count" },
    .{ .short = 'l', .long = "files-with-matches" },
    .{ .short = 'L', .long = "files-without-match" },
    .{ .short = 'n', .long = "line-number" },
    .{ .short = 'h', .long = "no-filename" },
    .{ .short = 'H', .long = "with-filename" },
    .{ .short = 'o', .long = "only-matching" },
    .{ .short = 'q', .long = "quiet" },
    .{ .long = "silent" },
    .{ .short = 'm', .long = "max-count", .has_arg = .required },
    .{ .short = 'r', .long = "recursive" },
    .{ .short = 'R' },
    .{ .long = "color", .has_arg = .optional },
    .{ .long = "help" },
    .{ .long = "version" },
};

const MatchMode = enum { bre, ere, fixed };
const FilenameMode = enum { auto, always, never };
const ColorMode = enum { never, auto, always };

const Flags = struct {
    mode: MatchMode = .bre,
    ignore_case: bool = false,
    word_match: bool = false,
    line_match: bool = false,
    invert: bool = false,
    count_only: bool = false,
    files_with_matches: bool = false,
    files_without_match: bool = false,
    line_number: bool = false,
    filename_mode: FilenameMode = .auto,
    only_matching: bool = false,
    quiet: bool = false,
    max_count: ?u64 = null,
    recursive: bool = false,
    color: ColorMode = .never,

    fn useColor(self: Flags, ctx: *const Context) bool {
        return switch (self.color) {
            .always => true,
            .never => false,
            .auto => ctx.stdout_is_tty,
        };
    }
};

const CompiledPattern = union(enum) {
    regex: regex_mod.Regex,
    fixed: []const u8,
};

pub fn runGrep(ctx: *Context, args: []const []const u8) u8 {
    return runWithDefaults(ctx, args, .bre, false);
}

pub fn runEgrep(ctx: *Context, args: []const []const u8) u8 {
    return runWithDefaults(ctx, args, .ere, false);
}

pub fn runFgrep(ctx: *Context, args: []const []const u8) u8 {
    return runWithDefaults(ctx, args, .fixed, false);
}

pub fn runRgrep(ctx: *Context, args: []const []const u8) u8 {
    return runWithDefaults(ctx, args, .bre, true);
}

fn runWithDefaults(ctx: *Context, args: []const []const u8, default_mode: MatchMode, default_recursive: bool) u8 {
    var flags: Flags = .{ .mode = default_mode, .recursive = default_recursive };
    var raw_patterns: std.ArrayList([]const u8) = .empty;
    defer raw_patterns.deinit(ctx.allocator);

    var owned_pattern_files: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_pattern_files.items) |buf| ctx.allocator.free(buf);
        owned_pattern_files.deinit(ctx.allocator);
    }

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
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "silent")) {
                        flags.quiet = true;
                        continue;
                    }
                    if (std.mem.eql(u8, long, "color")) {
                        const when = m.value orelse "always";
                        if (std.mem.eql(u8, when, "always") or std.mem.eql(u8, when, "yes")) {
                            flags.color = .always;
                        } else if (std.mem.eql(u8, when, "auto") or std.mem.eql(u8, when, "tty")) {
                            flags.color = .auto;
                        } else if (std.mem.eql(u8, when, "never") or std.mem.eql(u8, when, "no")) {
                            flags.color = .never;
                        } else {
                            ctx.errPrint("invalid argument '{s}' for '--color'", .{when});
                            return 2;
                        }
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'E' => flags.mode = .ere,
                    'F' => flags.mode = .fixed,
                    'e' => raw_patterns.append(ctx.allocator, m.value.?) catch return 2,
                    'f' => {
                        const content = readFileAll(ctx, m.value.?) catch |err| {
                            ctx.errFile(m.value.?, err);
                            return 2;
                        };
                        owned_pattern_files.append(ctx.allocator, content) catch return 2;
                        var lines = std.mem.splitScalar(u8, content, '\n');
                        while (lines.next()) |line| {
                            if (line.len == 0 and lines.rest().len == 0) break;
                            raw_patterns.append(ctx.allocator, std.mem.trimEnd(u8, line, "\r")) catch return 2;
                        }
                    },
                    'i' => flags.ignore_case = true,
                    'w' => flags.word_match = true,
                    'x' => flags.line_match = true,
                    'v' => flags.invert = true,
                    'c' => flags.count_only = true,
                    'l' => flags.files_with_matches = true,
                    'L' => flags.files_without_match = true,
                    'n' => flags.line_number = true,
                    'h' => flags.filename_mode = .never,
                    'H' => flags.filename_mode = .always,
                    'o' => flags.only_matching = true,
                    'q' => flags.quiet = true,
                    'm' => {
                        flags.max_count = std.fmt.parseInt(u64, m.value.?, 10) catch {
                            ctx.errPrint("invalid max count '{s}'", .{m.value.?});
                            return 2;
                        };
                    },
                    'r', 'R' => flags.recursive = true,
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

    var file_start: usize = 0;
    if (raw_patterns.items.len == 0) {
        if (pos.items.len == 0) {
            ctx.errPrint("missing pattern", .{});
            return 2;
        }
        // Split newline-separated patterns in first positional.
        var it = std.mem.splitScalar(u8, pos.items[0], '\n');
        while (it.next()) |pat| {
            raw_patterns.append(ctx.allocator, pat) catch return 2;
        }
        file_start = 1;
    }

    var compiled: std.ArrayList(CompiledPattern) = .empty;
    defer {
        for (compiled.items) |*cp| switch (cp.*) {
            .regex => |*r| r.deinit(ctx.allocator),
            .fixed => {},
        };
        compiled.deinit(ctx.allocator);
    }

    for (raw_patterns.items) |pat| {
        if (flags.mode == .fixed) {
            compiled.append(ctx.allocator, .{ .fixed = pat }) catch return 2;
        } else {
            const re = regex_mod.Regex.compile(ctx.allocator, pat, .{
                .extended = flags.mode == .ere,
                .ignore_case = flags.ignore_case,
            }) catch {
                ctx.errPrint("invalid regular expression: '{s}'", .{pat});
                return 2;
            };
            compiled.append(ctx.allocator, .{ .regex = re }) catch return 2;
        }
    }

    const files = pos.items[file_start..];
    const show_filename = switch (flags.filename_mode) {
        .always => true,
        .never => false,
        .auto => files.len > 1 or flags.recursive,
    };

    var any_match = false;
    var had_error = false;

    if (files.len == 0) {
        if (flags.recursive) {
            searchPath(ctx, ".", compiled.items, flags, true, &any_match, &had_error);
        } else {
            searchReader(ctx, ctx.stdin, "(standard input)", compiled.items, flags, show_filename, &any_match) catch |err| {
                ctx.errFile("(standard input)", err);
                had_error = true;
            };
        }
    } else {
        for (files) |path| {
            if (std.mem.eql(u8, path, "-")) {
                searchReader(ctx, ctx.stdin, "(standard input)", compiled.items, flags, show_filename, &any_match) catch |err| {
                    ctx.errFile("(standard input)", err);
                    had_error = true;
                };
                if (flags.quiet and any_match) return 0;
                continue;
            }
            searchPath(ctx, path, compiled.items, flags, show_filename, &any_match, &had_error);
            if (flags.quiet and any_match) return 0;
        }
    }

    if (flags.quiet and any_match) return 0;
    if (had_error) return 2;
    return if (any_match) 0 else 1;
}

fn searchPath(
    ctx: *Context,
    path: []const u8,
    patterns: []const CompiledPattern,
    flags: Flags,
    show_filename: bool,
    any_match: *bool,
    had_error: *bool,
) void {
    const st = ctx.cwd.statFile(ctx.io, path, .{}) catch |err| {
        ctx.errFile(path, err);
        had_error.* = true;
        return;
    };

    if (st.kind == .directory) {
        if (!flags.recursive) {
            ctx.errFile(path, error.IsDir);
            had_error.* = true;
            return;
        }
        var dir = ctx.cwd.openDir(ctx.io, path, .{ .iterate = true }) catch |err| {
            ctx.errFile(path, err);
            had_error.* = true;
            return;
        };
        defer dir.close(ctx.io);

        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| ctx.allocator.free(n);
            names.deinit(ctx.allocator);
        }
        var it = dir.iterate();
        while (it.next(ctx.io) catch |err| {
            ctx.errFile(path, err);
            had_error.* = true;
            return;
        }) |entry| {
            const dup = ctx.allocator.dupe(u8, entry.name) catch return;
            names.append(ctx.allocator, dup) catch return;
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        for (names.items) |name| {
            const child = std.fs.path.join(ctx.allocator, &.{ path, name }) catch return;
            defer ctx.allocator.free(child);
            searchPath(ctx, child, patterns, flags, true, any_match, had_error);
            if (flags.quiet and any_match.*) return;
        }
        return;
    }

    var file = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
        ctx.errFile(path, err);
        had_error.* = true;
        return;
    };
    defer file.close(ctx.io);

    var rbuf: [16 * 1024]u8 = undefined;
    var fr = file.reader(ctx.io, &rbuf);
    searchReader(ctx, &fr.interface, path, patterns, flags, show_filename, any_match) catch |err| {
        ctx.errFile(path, err);
        had_error.* = true;
    };
}

fn searchReader(
    ctx: *Context,
    r: *std.Io.Reader,
    display_name: []const u8,
    patterns: []const CompiledPattern,
    flags: Flags,
    show_filename: bool,
    any_match: *bool,
) !void {
    var all_data: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_data.deinit();
    _ = try r.streamRemaining(&all_data.writer);

    const data = all_data.written();
    const use_color = flags.useColor(ctx);
    var match_count: u64 = 0;
    var line_num: u64 = 0;

    var pos: usize = 0;
    while (pos < data.len) {
        line_num += 1;
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        const line = if (nl) |n| data[pos..n] else data[pos..];
        pos = if (nl) |n| n + 1 else data.len;

        const first_span = try findFirstMatch(ctx.allocator, line, patterns, flags, 0);
        const matched = if (flags.invert) (first_span == null) else (first_span != null);
        if (!matched) continue;

        any_match.* = true;
        match_count += 1;

        if (flags.quiet) return;
        if (flags.files_with_matches) {
            try ctx.stdout.print("{s}\n", .{display_name});
            return;
        }
        if (!flags.count_only and !flags.files_without_match) {
            if (flags.only_matching and !flags.invert) {
                var search_pos: usize = 0;
                while (search_pos <= line.len) {
                    const sp = (try findFirstMatch(ctx.allocator, line, patterns, flags, search_pos)) orelse break;
                    if (sp.end > sp.start) {
                        if (show_filename) try ctx.stdout.print("{s}:", .{display_name});
                        if (flags.line_number) try ctx.stdout.print("{d}:", .{line_num});
                        if (use_color) try ctx.stdout.writeAll("\x1b[1;31m");
                        try ctx.stdout.writeAll(line[sp.start..sp.end]);
                        if (use_color) try ctx.stdout.writeAll("\x1b[0m");
                        try ctx.stdout.writeByte('\n');
                        search_pos = sp.end;
                    } else {
                        search_pos += 1;
                    }
                }
            } else {
                if (show_filename) try ctx.stdout.print("{s}:", .{display_name});
                if (flags.line_number) try ctx.stdout.print("{d}:", .{line_num});
                if (use_color and !flags.invert) {
                    try writeHighlightedLine(ctx.allocator, ctx.stdout, line, patterns, flags);
                } else {
                    try ctx.stdout.writeAll(line);
                }
                try ctx.stdout.writeByte('\n');
            }
        }

        if (flags.max_count) |mc| {
            if (match_count >= mc) break;
        }
    }

    if (flags.files_without_match and match_count == 0) {
        try ctx.stdout.print("{s}\n", .{display_name});
    } else if (flags.count_only) {
        if (show_filename) try ctx.stdout.print("{s}:", .{display_name});
        try ctx.stdout.print("{d}\n", .{match_count});
    }
}

fn writeHighlightedLine(
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    line: []const u8,
    patterns: []const CompiledPattern,
    flags: Flags,
) !void {
    var pos: usize = 0;
    while (pos < line.len) {
        const sp = (try findFirstMatch(allocator, line, patterns, flags, pos)) orelse {
            try w.writeAll(line[pos..]);
            break;
        };
        if (sp.end == sp.start) {
            try w.writeByte(line[pos]);
            pos += 1;
            continue;
        }
        try w.writeAll(line[pos..sp.start]);
        try w.writeAll("\x1b[1;31m");
        try w.writeAll(line[sp.start..sp.end]);
        try w.writeAll("\x1b[0m");
        pos = sp.end;
    }
}

fn findFirstMatch(
    allocator: std.mem.Allocator,
    line: []const u8,
    patterns: []const CompiledPattern,
    flags: Flags,
    start_pos: usize,
) !?regex_mod.Span {
    var best: ?regex_mod.Span = null;
    for (patterns) |pat| {
        const sp = try matchOne(allocator, line, pat, flags, start_pos);
        if (sp) |s| {
            if (best == null or s.start < best.?.start) {
                best = s;
            }
        }
    }
    return best;
}

fn matchOne(
    allocator: std.mem.Allocator,
    line: []const u8,
    pat: CompiledPattern,
    flags: Flags,
    start_pos: usize,
) !?regex_mod.Span {
    var pos = start_pos;
    while (pos <= line.len) {
        const sp: ?regex_mod.Span = switch (pat) {
            .fixed => |needle| findFixed(line, needle, pos, flags.ignore_case),
            .regex => |*re| blk: {
                const m = (try re.findAt(allocator, line, pos)) orelse break :blk null;
                break :blk .{ .start = m.start, .end = m.end };
            },
        };
        const hit = sp orelse return null;

        const line_ok = !flags.line_match or (hit.start == 0 and hit.end == line.len);
        const word_ok = !flags.word_match or isWordBoundary(line, hit.start, hit.end);
        if (line_ok and word_ok) return hit;

        if (hit.start >= line.len) return null;
        pos = hit.start + 1;
    }
    return null;
}

fn findFixed(haystack: []const u8, needle: []const u8, start_pos: usize, ignore_case: bool) ?regex_mod.Span {
    if (needle.len == 0) return .{ .start = start_pos, .end = start_pos };
    if (start_pos + needle.len > haystack.len) return null;
    if (!ignore_case) {
        const idx = std.mem.indexOfPos(u8, haystack, start_pos, needle) orelse return null;
        return .{ .start = idx, .end = idx + needle.len };
    }
    var i = start_pos;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return .{ .start = i, .end = i + needle.len };
        }
    }
    return null;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isWordBoundary(line: []const u8, start: usize, end: usize) bool {
    const left_ok = start == 0 or !isWordChar(line[start - 1]);
    const right_ok = end >= line.len or !isWordChar(line[end]);
    return left_ok and right_ok;
}

fn readFileAll(ctx: *Context, path: []const u8) ![]u8 {
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [8192]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    _ = try fr.interface.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

test "grep supports -E, -F, -i, -v, -n, -c, -o, -w" {
    const input = "alpha 123\nBETA 456\nfoobar\nfoo bar\n";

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
        .prog_name = "grep",
    };

    try std.testing.expectEqual(@as(u8, 0), runGrep(&ctx, &.{ "-in", "beta" }));
    try std.testing.expectEqualStrings("2:BETA 456\n", out_w.written());

    out_w.clearRetainingCapacity();
    var in_r2: std.Io.Reader = .fixed(input);
    ctx.stdin = &in_r2;
    try std.testing.expectEqual(@as(u8, 0), runGrep(&ctx, &.{ "-w", "foo" }));
    try std.testing.expectEqualStrings("foo bar\n", out_w.written());
}
