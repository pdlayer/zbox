const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "diff",
    .summary = "compare files line by line",
    .run = run,
};

const help_text =
    \\Usage: diff [OPTION]... FILE1 FILE2
    \\Compare FILE1 and FILE2 line by line.
    \\
    \\  -u, -U NUM, --unified[=NUM]  output NUM (default 3) lines of unified context
    \\  -q, --brief                  report only when files differ
    \\  -i, --ignore-case            ignore case differences in file contents
    \\  -b, --ignore-space-change    ignore changes in the amount of white space
    \\  -w, --ignore-all-space       ignore all white space
    \\  -r, --recursive              recursively compare any subdirectories found
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'u' },
    .{ .short = 'U', .has_arg = .required },
    .{ .long = "unified", .has_arg = .optional },
    .{ .short = 'q', .long = "brief" },
    .{ .short = 'i', .long = "ignore-case" },
    .{ .short = 'b', .long = "ignore-space-change" },
    .{ .short = 'w', .long = "ignore-all-space" },
    .{ .short = 'r', .long = "recursive" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Flags = struct {
    unified: bool = false,
    context_lines: usize = 3,
    brief: bool = false,
    ignore_case: bool = false,
    ignore_space_change: bool = false,
    ignore_all_space: bool = false,
    recursive: bool = false,
};

const EditKind = enum { equal, delete, insert };

const Edit = struct {
    kind: EditKind,
    a_idx: usize,
    b_idx: usize,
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
                        ctx.stdout.writeAll(help_text) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("diff (zbox) {s}\n", .{build_options.version}) catch return 2;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "unified")) {
                        flags.unified = true;
                        if (m.value) |v| {
                            flags.context_lines = std.fmt.parseInt(usize, v, 10) catch {
                                ctx.errPrint("invalid context length '{s}'", .{v});
                                return 2;
                            };
                        }
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'u' => {
                        flags.unified = true;
                        flags.context_lines = 3;
                    },
                    'U' => {
                        flags.unified = true;
                        flags.context_lines = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid context length '{s}'", .{m.value.?});
                            return 2;
                        };
                    },
                    'q' => flags.brief = true,
                    'i' => flags.ignore_case = true,
                    'b' => flags.ignore_space_change = true,
                    'w' => flags.ignore_all_space = true,
                    'r' => flags.recursive = true,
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

    if (pos.items.len != 2) {
        ctx.errPrint("expected exactly two file operands", .{});
        return 2;
    }

    return diffFiles(ctx, pos.items[0], pos.items[1], flags);
}

fn diffFiles(ctx: *Context, path_a: []const u8, path_b: []const u8, flags: Flags) u8 {
    const data_a = readInput(ctx, path_a) catch |err| {
        ctx.errFile(path_a, err);
        return 2;
    };
    defer ctx.allocator.free(data_a);

    const data_b = readInput(ctx, path_b) catch |err| {
        ctx.errFile(path_b, err);
        return 2;
    };
    defer ctx.allocator.free(data_b);

    const lines_a = splitLines(ctx.allocator, data_a) catch return 2;
    defer ctx.allocator.free(lines_a);
    const lines_b = splitLines(ctx.allocator, data_b) catch return 2;
    defer ctx.allocator.free(lines_b);

    const edits = computeEdits(ctx.allocator, lines_a, lines_b, flags) catch return 2;
    defer ctx.allocator.free(edits);

    var has_diff = false;
    for (edits) |e| {
        if (e.kind != .equal) {
            has_diff = true;
            break;
        }
    }
    if (!has_diff) return 0;

    if (flags.brief) {
        ctx.stdout.print("Files {s} and {s} differ\n", .{ path_a, path_b }) catch return 2;
        return 1;
    }

    if (flags.unified) {
        emitUnified(ctx.stdout, path_a, path_b, lines_a, lines_b, edits, flags.context_lines) catch return 2;
    } else {
        emitNormal(ctx.stdout, lines_a, lines_b, edits) catch return 2;
    }
    return 1;
}

fn readInput(ctx: *Context, path: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    if (std.mem.eql(u8, path, "-")) {
        _ = try ctx.stdin.streamRemaining(&aw.writer);
        return aw.toOwnedSlice();
    }
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    _ = try fr.interface.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

fn splitLines(allocator: std.mem.Allocator, data: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        if (nl) |n| {
            try list.append(allocator, data[pos..n]);
            pos = n + 1;
        } else {
            try list.append(allocator, data[pos..]);
            break;
        }
    }
    return list.toOwnedSlice(allocator);
}

fn linesEqual(a: []const u8, b: []const u8, flags: Flags) bool {
    if (!flags.ignore_case and !flags.ignore_space_change and !flags.ignore_all_space) {
        return std.mem.eql(u8, a, b);
    }
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len or ib < b.len) {
        if (flags.ignore_all_space) {
            while (ia < a.len and (a[ia] == ' ' or a[ia] == '\t')) : (ia += 1) {}
            while (ib < b.len and (b[ib] == ' ' or b[ib] == '\t')) : (ib += 1) {}
        } else if (flags.ignore_space_change) {
            const sa = ia < a.len and (a[ia] == ' ' or a[ia] == '\t');
            const sb = ib < b.len and (b[ib] == ' ' or b[ib] == '\t');
            if (sa and sb) {
                while (ia < a.len and (a[ia] == ' ' or a[ia] == '\t')) : (ia += 1) {}
                while (ib < b.len and (b[ib] == ' ' or b[ib] == '\t')) : (ib += 1) {}
                continue;
            }
        }
        if (ia >= a.len or ib >= b.len) return ia >= a.len and ib >= b.len;
        const ca = if (flags.ignore_case) std.ascii.toLower(a[ia]) else a[ia];
        const cb = if (flags.ignore_case) std.ascii.toLower(b[ib]) else b[ib];
        if (ca != cb) return false;
        ia += 1;
        ib += 1;
    }
    return true;
}

/// Computes an optimal LCS edit script between `a` and `b`.
fn computeEdits(allocator: std.mem.Allocator, a: []const []const u8, b: []const []const u8, flags: Flags) ![]Edit {
    // Trim common prefix and suffix to keep DP matrix tiny on similar files.
    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and linesEqual(a[prefix], b[prefix], flags)) : (prefix += 1) {}

    var a_end = a.len;
    var b_end = b.len;
    while (a_end > prefix and b_end > prefix and linesEqual(a[a_end - 1], b[b_end - 1], flags)) {
        a_end -= 1;
        b_end -= 1;
    }

    const ma = a_end - prefix;
    const mb = b_end - prefix;
    const cols = mb + 1;

    const dp = try allocator.alloc(u32, (ma + 1) * cols);
    defer allocator.free(dp);
    @memset(dp, 0);

    var i: usize = ma;
    while (i > 0) {
        i -= 1;
        var j: usize = mb;
        while (j > 0) {
            j -= 1;
            if (linesEqual(a[prefix + i], b[prefix + j], flags)) {
                dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1;
            } else {
                dp[i * cols + j] = @max(dp[(i + 1) * cols + j], dp[i * cols + (j + 1)]);
            }
        }
    }

    var edits: std.ArrayList(Edit) = .empty;
    errdefer edits.deinit(allocator);

    for (0..prefix) |k| {
        try edits.append(allocator, .{ .kind = .equal, .a_idx = k, .b_idx = k });
    }

    var ai: usize = 0;
    var bi: usize = 0;
    while (ai < ma or bi < mb) {
        if (ai < ma and bi < mb and linesEqual(a[prefix + ai], b[prefix + bi], flags)) {
            try edits.append(allocator, .{ .kind = .equal, .a_idx = prefix + ai, .b_idx = prefix + bi });
            ai += 1;
            bi += 1;
        } else if (ai < ma and (bi == mb or dp[(ai + 1) * cols + bi] >= dp[ai * cols + (bi + 1)])) {
            try edits.append(allocator, .{ .kind = .delete, .a_idx = prefix + ai, .b_idx = prefix + bi });
            ai += 1;
        } else {
            try edits.append(allocator, .{ .kind = .insert, .a_idx = prefix + ai, .b_idx = prefix + bi });
            bi += 1;
        }
    }

    var sa = a_end;
    var sb = b_end;
    while (sa < a.len) : ({
        sa += 1;
        sb += 1;
    }) {
        try edits.append(allocator, .{ .kind = .equal, .a_idx = sa, .b_idx = sb });
    }

    return edits.toOwnedSlice(allocator);
}

fn emitUnified(
    w: *std.Io.Writer,
    path_a: []const u8,
    path_b: []const u8,
    a: []const []const u8,
    b: []const []const u8,
    edits: []const Edit,
    ctx_n: usize,
) std.Io.Writer.Error!void {
    try w.print("--- {s}\n+++ {s}\n", .{ path_a, path_b });

    var i: usize = 0;
    while (i < edits.len) {
        if (edits[i].kind == .equal) {
            i += 1;
            continue;
        }
        const hunk_start = if (i > ctx_n) i - ctx_n else 0;
        var hunk_end = i;
        while (hunk_end < edits.len) {
            if (edits[hunk_end].kind != .equal) {
                hunk_end += 1;
                continue;
            }
            // Count consecutive equal lines.
            var eq_end = hunk_end;
            while (eq_end < edits.len and edits[eq_end].kind == .equal) : (eq_end += 1) {}
            if (eq_end < edits.len and eq_end - hunk_end <= ctx_n * 2) {
                hunk_end = eq_end;
            } else {
                hunk_end = @min(edits.len, hunk_end + ctx_n);
                break;
            }
        }

        const first = edits[hunk_start];
        var a_count: usize = 0;
        var b_count: usize = 0;
        for (edits[hunk_start..hunk_end]) |e| {
            switch (e.kind) {
                .equal => {
                    a_count += 1;
                    b_count += 1;
                },
                .delete => a_count += 1,
                .insert => b_count += 1,
            }
        }

        const a_start = if (a_count == 0) first.a_idx else first.a_idx + 1;
        const b_start = if (b_count == 0) first.b_idx else first.b_idx + 1;
        try w.print("@@ -{d},{d} +{d},{d} @@\n", .{ a_start, a_count, b_start, b_count });

        for (edits[hunk_start..hunk_end]) |e| {
            switch (e.kind) {
                .equal => try w.print(" {s}\n", .{a[e.a_idx]}),
                .delete => try w.print("-{s}\n", .{a[e.a_idx]}),
                .insert => try w.print("+{s}\n", .{b[e.b_idx]}),
            }
        }
        i = hunk_end;
    }
}

fn emitNormal(
    w: *std.Io.Writer,
    a: []const []const u8,
    b: []const []const u8,
    edits: []const Edit,
) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < edits.len) {
        if (edits[i].kind == .equal) {
            i += 1;
            continue;
        }
        const start = i;
        var del_start: usize = edits[i].a_idx;
        var del_count: usize = 0;
        var ins_start: usize = edits[i].b_idx;
        var ins_count: usize = 0;

        while (i < edits.len and edits[i].kind != .equal) : (i += 1) {
            if (edits[i].kind == .delete) {
                if (del_count == 0) del_start = edits[i].a_idx;
                del_count += 1;
            } else {
                if (ins_count == 0) ins_start = edits[i].b_idx;
                ins_count += 1;
            }
        }

        if (del_count > 0 and ins_count > 0) {
            try writeRange(w, del_start + 1, del_count);
            try w.writeByte('c');
            try writeRange(w, ins_start + 1, ins_count);
            try w.writeByte('\n');
            for (edits[start..i]) |e| {
                if (e.kind == .delete) try w.print("< {s}\n", .{a[e.a_idx]});
            }
            try w.writeAll("---\n");
            for (edits[start..i]) |e| {
                if (e.kind == .insert) try w.print("> {s}\n", .{b[e.b_idx]});
            }
        } else if (del_count > 0) {
            try writeRange(w, del_start + 1, del_count);
            try w.print("d{d}\n", .{ins_start});
            for (edits[start..i]) |e| {
                try w.print("< {s}\n", .{a[e.a_idx]});
            }
        } else {
            try w.print("{d}a", .{del_start});
            try writeRange(w, ins_start + 1, ins_count);
            try w.writeByte('\n');
            for (edits[start..i]) |e| {
                try w.print("> {s}\n", .{b[e.b_idx]});
            }
        }
    }
}

fn writeRange(w: *std.Io.Writer, start: usize, count: usize) std.Io.Writer.Error!void {
    if (count == 1) {
        try w.print("{d}", .{start});
    } else {
        try w.print("{d},{d}", .{ start, start + count - 1 });
    }
}

test "diff outputs normal and unified diffs with correct exit codes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "one\nTWO\nthree\n" });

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
        .prog_name = "diff",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-i", "a.txt", "b.txt" }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "a.txt", "b.txt" }));
    try std.testing.expectEqualStrings("2c2\n< two\n---\n> TWO\n", out_w.written());
}
