const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "patch",
    .summary = "apply a unified diff file to an original",
    .run = run,
};

const help_text =
    \\Usage: patch [OPTION]... [ORIGFILE [PATCHFILE]]
    \\Apply a unified diff to files.
    \\
    \\  -p NUM            strip NUM leading components from file names
    \\  -R, --reverse     assume patches were created with old and new files swapped
    \\  -i FILE, --input=FILE  read patch from FILE instead of stdin
    \\  -o FILE, --output=FILE send output to FILE instead of patching in place
    \\  -d DIR            change directory to DIR before applying
    \\      --dry-run     do not modify any files
    \\  -s, --silent      work silently unless an error occurs
    \\  -N, --forward     ignore patches that seem to be reversed
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'p', .long = "strip", .has_arg = .required },
    .{ .short = 'R', .long = "reverse" },
    .{ .short = 'i', .long = "input", .has_arg = .required },
    .{ .short = 'o', .long = "output", .has_arg = .required },
    .{ .short = 'd', .long = "directory", .has_arg = .required },
    .{ .long = "dry-run" },
    .{ .short = 's', .long = "silent" },
    .{ .short = 'N', .long = "forward" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const HunkLine = struct {
    kind: u8, // ' ', '-', '+'
    text: []const u8,
};

const Hunk = struct {
    old_start: usize,
    old_count: usize,
    new_start: usize,
    new_count: usize,
    lines: std.ArrayList(HunkLine),

    fn deinit(self: *Hunk, allocator: std.mem.Allocator) void {
        self.lines.deinit(allocator);
    }
};

const FilePatch = struct {
    old_path: []const u8,
    new_path: []const u8,
    hunks: std.ArrayList(Hunk),

    fn deinit(self: *FilePatch, allocator: std.mem.Allocator) void {
        for (self.hunks.items) |*h| h.deinit(allocator);
        self.hunks.deinit(allocator);
    }
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var strip: ?usize = null;
    var reverse = false;
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var dir_path: ?[]const u8 = null;
    var dry_run = false;
    var silent = false;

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
                        ctx.stdout.print("patch (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "dry-run")) {
                        dry_run = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'p' => strip = std.fmt.parseInt(usize, m.value.?, 10) catch {
                        ctx.errPrint("invalid strip count '{s}'", .{m.value.?});
                        return 2;
                    },
                    'R' => reverse = true,
                    'i' => input_path = m.value.?,
                    'o' => output_path = m.value.?,
                    'd' => dir_path = m.value.?,
                    's' => silent = true,
                    'N' => {},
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

    const orig_override: ?[]const u8 = if (pos.items.len >= 1) pos.items[0] else null;
    if (pos.items.len >= 2 and input_path == null) {
        input_path = pos.items[1];
    }

    var base_dir = ctx.cwd;
    var opened_dir = false;
    if (dir_path) |dp| {
        base_dir = ctx.cwd.openDir(ctx.io, dp, .{}) catch |err| {
            ctx.errFile(dp, err);
            return 2;
        };
        opened_dir = true;
    }
    defer if (opened_dir) base_dir.close(ctx.io);

    var patch_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer patch_aw.deinit();

    if (input_path) |ip| {
        var f = ctx.cwd.openFile(ctx.io, ip, .{}) catch |err| {
            ctx.errFile(ip, err);
            return 2;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&patch_aw.writer) catch |err| {
            ctx.errFile(ip, err);
            return 2;
        };
    } else {
        _ = ctx.stdin.streamRemaining(&patch_aw.writer) catch |err| {
            ctx.errFile("-", err);
            return 2;
        };
    }

    var patches = parseUnifiedPatch(ctx.allocator, patch_aw.written()) catch return 2;
    defer {
        for (patches.items) |*p| p.deinit(ctx.allocator);
        patches.deinit(ctx.allocator);
    }

    if (patches.items.len == 0) {
        ctx.errPrint("only garbage was found in the patch input", .{});
        return 2;
    }

    var status: u8 = 0;
    for (patches.items) |*fp| {
        const raw_target = orig_override orelse selectTarget(fp.*, reverse);
        const target = if (orig_override != null) raw_target else stripPath(raw_target, strip);
        const is_create = (!reverse and std.mem.eql(u8, fp.old_path, "/dev/null")) or
            (reverse and std.mem.eql(u8, fp.new_path, "/dev/null"));
        const is_delete = (!reverse and std.mem.eql(u8, fp.new_path, "/dev/null")) or
            (reverse and std.mem.eql(u8, fp.old_path, "/dev/null"));

        if (!silent) {
            ctx.stdout.print("patching file {s}\n", .{target}) catch {};
        }

        const ok = applyFilePatch(ctx, base_dir, target, output_path, fp.*, reverse, is_create, is_delete, dry_run) catch {
            status = 1;
            continue;
        };
        if (!ok) {
            ctx.errPrint("hunk FAILED while patching {s}", .{target});
            status = 1;
        }
    }
    return status;
}

fn selectTarget(fp: FilePatch, reverse: bool) []const u8 {
    if (!reverse) {
        if (!std.mem.eql(u8, fp.old_path, "/dev/null") and fp.old_path.len > 0) return fp.old_path;
        return fp.new_path;
    } else {
        if (!std.mem.eql(u8, fp.new_path, "/dev/null") and fp.new_path.len > 0) return fp.new_path;
        return fp.old_path;
    }
}

fn stripPath(path: []const u8, strip: ?usize) []const u8 {
    const n = strip orelse return std.fs.path.basename(path);
    if (n == 0) return path;
    var rest = path;
    var count: usize = 0;
    while (count < n) : (count += 1) {
        const idx = std.mem.indexOfScalar(u8, rest, '/') orelse return rest;
        rest = rest[idx + 1 ..];
    }
    return rest;
}

fn cleanHeaderPath(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    // Strip trailing timestamp after tab or two spaces.
    if (std.mem.indexOfScalar(u8, trimmed, '\t')) |tab| {
        return std.mem.trimEnd(u8, trimmed[0..tab], " ");
    }
    return trimmed;
}

fn parseRange(s: []const u8) ?struct { usize, usize } {
    if (std.mem.indexOfScalar(u8, s, ',')) |comma| {
        const start = std.fmt.parseInt(usize, s[0..comma], 10) catch return null;
        const count = std.fmt.parseInt(usize, s[comma + 1 ..], 10) catch return null;
        return .{ start, count };
    }
    const start = std.fmt.parseInt(usize, s, 10) catch return null;
    return .{ start, 1 };
}

fn parseHunkHeader(line: []const u8) ?struct { usize, usize, usize, usize } {
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    const after_minus = line[4..];
    const sp1 = std.mem.indexOfScalar(u8, after_minus, ' ') orelse return null;
    const old_r = parseRange(after_minus[0..sp1]) orelse return null;
    const rest1 = after_minus[sp1 + 1 ..];
    if (!std.mem.startsWith(u8, rest1, "+")) return null;
    const sp2 = std.mem.indexOfScalar(u8, rest1[1..], ' ') orelse return null;
    const new_r = parseRange(rest1[1 .. 1 + sp2]) orelse return null;
    return .{ old_r[0], old_r[1], new_r[0], new_r[1] };
}

fn parseUnifiedPatch(allocator: std.mem.Allocator, data: []const u8) !std.ArrayList(FilePatch) {
    var patches: std.ArrayList(FilePatch) = .empty;
    errdefer {
        for (patches.items) |*p| p.deinit(allocator);
        patches.deinit(allocator);
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        const end = nl orelse data.len;
        const line = std.mem.trimEnd(u8, data[pos..end], "\r");
        try lines.append(allocator, line);
        pos = if (nl) |n| n + 1 else data.len;
    }

    var i: usize = 0;
    while (i < lines.items.len) {
        if (std.mem.startsWith(u8, lines.items[i], "--- ") and
            i + 1 < lines.items.len and
            std.mem.startsWith(u8, lines.items[i + 1], "+++ "))
        {
            var fp: FilePatch = .{
                .old_path = cleanHeaderPath(lines.items[i][4..]),
                .new_path = cleanHeaderPath(lines.items[i + 1][4..]),
                .hunks = .empty,
            };
            errdefer fp.deinit(allocator);
            i += 2;

            while (i < lines.items.len) {
                if (std.mem.startsWith(u8, lines.items[i], "--- ") and
                    i + 1 < lines.items.len and
                    std.mem.startsWith(u8, lines.items[i + 1], "+++ "))
                {
                    break;
                }
                if (parseHunkHeader(lines.items[i])) |hdr| {
                    var hunk: Hunk = .{
                        .old_start = hdr[0],
                        .old_count = hdr[1],
                        .new_start = hdr[2],
                        .new_count = hdr[3],
                        .lines = .empty,
                    };
                    errdefer hunk.deinit(allocator);
                    i += 1;
                    var old_seen: usize = 0;
                    var new_seen: usize = 0;
                    while (i < lines.items.len and (old_seen < hunk.old_count or new_seen < hunk.new_count)) {
                        const l = lines.items[i];
                        if (std.mem.startsWith(u8, l, "\\ No newline")) {
                            i += 1;
                            continue;
                        }
                        if (l.len == 0) {
                            try hunk.lines.append(allocator, .{ .kind = ' ', .text = "" });
                            old_seen += 1;
                            new_seen += 1;
                            i += 1;
                        } else if (l[0] == ' ' or l[0] == '-' or l[0] == '+') {
                            try hunk.lines.append(allocator, .{ .kind = l[0], .text = l[1..] });
                            if (l[0] != '+') old_seen += 1;
                            if (l[0] != '-') new_seen += 1;
                            i += 1;
                        } else {
                            break;
                        }
                    }
                    try fp.hunks.append(allocator, hunk);
                } else {
                    i += 1;
                }
            }
            if (fp.hunks.items.len > 0) {
                try patches.append(allocator, fp);
            } else {
                fp.deinit(allocator);
            }
        } else {
            i += 1;
        }
    }
    return patches;
}

fn applyFilePatch(
    ctx: *Context,
    base_dir: std.Io.Dir,
    target: []const u8,
    output_override: ?[]const u8,
    fp: FilePatch,
    reverse: bool,
    is_create: bool,
    is_delete: bool,
    dry_run: bool,
) !bool {
    var orig_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer orig_aw.deinit();

    if (!is_create) {
        var f = base_dir.openFile(ctx.io, target, .{}) catch |err| {
            ctx.errFile(target, err);
            return error.OpenFailed;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = try fr.interface.streamRemaining(&orig_aw.writer);
    }

    var orig_lines: std.ArrayList([]const u8) = .empty;
    defer orig_lines.deinit(ctx.allocator);
    const orig_data = orig_aw.written();
    var p: usize = 0;
    while (p < orig_data.len) {
        const nl = std.mem.indexOfScalarPos(u8, orig_data, p, '\n');
        const end = nl orelse orig_data.len;
        try orig_lines.append(ctx.allocator, orig_data[p..end]);
        p = if (nl) |n| n + 1 else orig_data.len;
    }

    var out_lines: std.ArrayList([]const u8) = .empty;
    defer out_lines.deinit(ctx.allocator);

    var cursor: usize = 0;
    for (fp.hunks.items) |hunk| {
        const src_start_1 = if (reverse) hunk.new_start else hunk.old_start;
        const expected_pos: usize = if (src_start_1 == 0) 0 else src_start_1 - 1;

        // Collect expected old lines for this hunk.
        var match_pos: ?usize = null;
        if (expected_pos >= cursor and matchesAt(orig_lines.items, expected_pos, hunk, reverse)) {
            match_pos = expected_pos;
        } else {
            // Search nearby offsets for fuzz/offset tolerance.
            var delta: usize = 1;
            while (delta <= orig_lines.items.len) : (delta += 1) {
                if (expected_pos + delta <= orig_lines.items.len and
                    expected_pos + delta >= cursor and
                    matchesAt(orig_lines.items, expected_pos + delta, hunk, reverse))
                {
                    match_pos = expected_pos + delta;
                    break;
                }
                if (expected_pos >= delta and expected_pos - delta >= cursor and
                    matchesAt(orig_lines.items, expected_pos - delta, hunk, reverse))
                {
                    match_pos = expected_pos - delta;
                    break;
                }
            }
        }

        const start_idx = match_pos orelse return false;
        while (cursor < start_idx) : (cursor += 1) {
            try out_lines.append(ctx.allocator, orig_lines.items[cursor]);
        }

        for (hunk.lines.items) |hl| {
            const eff_kind: u8 = if (!reverse) hl.kind else switch (hl.kind) {
                '-' => '+',
                '+' => '-',
                else => hl.kind,
            };
            switch (eff_kind) {
                ' ' => {
                    try out_lines.append(ctx.allocator, orig_lines.items[cursor]);
                    cursor += 1;
                },
                '-' => cursor += 1,
                '+' => try out_lines.append(ctx.allocator, hl.text),
                else => {},
            }
        }
    }

    while (cursor < orig_lines.items.len) : (cursor += 1) {
        try out_lines.append(ctx.allocator, orig_lines.items[cursor]);
    }

    if (dry_run) return true;

    const dest = output_override orelse target;
    if (is_delete and output_override == null and out_lines.items.len == 0) {
        base_dir.deleteFile(ctx.io, dest) catch {};
        return true;
    }

    if (std.fs.path.dirname(dest)) |parent| {
        if (parent.len > 0) base_dir.createDirPath(ctx.io, parent) catch {};
    }

    var out_f = base_dir.createFile(ctx.io, dest, .{ .truncate = true }) catch |err| {
        ctx.errFile(dest, err);
        return error.WriteFailed;
    };
    defer out_f.close(ctx.io);
    var wbuf: [16 * 1024]u8 = undefined;
    var fw = out_f.writerStreaming(ctx.io, &wbuf);
    for (out_lines.items) |l| {
        try fw.interface.writeAll(l);
        try fw.interface.writeByte('\n');
    }
    try fw.interface.flush();
    return true;
}

fn matchesAt(orig: []const []const u8, start: usize, hunk: Hunk, reverse: bool) bool {
    var idx = start;
    for (hunk.lines.items) |hl| {
        const eff_kind: u8 = if (!reverse) hl.kind else switch (hl.kind) {
            '-' => '+',
            '+' => '-',
            else => hl.kind,
        };
        if (eff_kind == ' ' or eff_kind == '-') {
            if (idx >= orig.len) return false;
            if (!std.mem.eql(u8, orig[idx], hl.text)) return false;
            idx += 1;
        }
    }
    return true;
}

test "patch applies unified diff forward and reverse" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });

    const diff_text =
        \\--- a.txt
        \\+++ a.txt
        \\@@ -1,3 +1,3 @@
        \\ one
        \\-two
        \\+TWO
        \\ three
        \\
    ;

    var in_r: std.Io.Reader = .fixed(diff_text);
    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    defer out_aw.deinit();
    var err_aw: std.Io.Writer.Allocating = .init(allocator);
    defer err_aw.deinit();
    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .environ_map = &env_map,
        .cwd = tmp.dir,
        .stdin = &in_r,
        .stdout = &out_aw.writer,
        .stderr = &err_aw.writer,
        .prog_name = "patch",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "-p0" }));
    const patched = try tmp.dir.readFileAlloc(io, "a.txt", allocator, .unlimited);
    defer allocator.free(patched);
    try std.testing.expectEqualStrings("one\nTWO\nthree\n", patched);

    // Reverse patch restores original.
    var in_r2: std.Io.Reader = .fixed(diff_text);
    ctx.stdin = &in_r2;
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "-R", "-p0" }));
    const restored = try tmp.dir.readFileAlloc(io, "a.txt", allocator, .unlimited);
    defer allocator.free(restored);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", restored);
}
