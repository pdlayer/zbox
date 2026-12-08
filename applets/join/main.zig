const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "join",
    .summary = "join lines of two files on a common field",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = '1', .has_arg = .required },
    .{ .short = '2', .has_arg = .required },
    .{ .short = 'j', .has_arg = .required },
    .{ .short = 't', .has_arg = .required },
    .{ .short = 'a', .has_arg = .required },
    .{ .short = 'v', .has_arg = .required },
    .{ .short = 'e', .has_arg = .required },
    .{ .short = 'i', .long = "ignore-case" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Row = struct {
    fields: [][]const u8,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var f1_idx: usize = 0;
    var f2_idx: usize = 0;
    var sep: ?u8 = null;
    var print_unpaired_1 = false;
    var print_unpaired_2 = false;
    var only_unpaired = false;
    var empty_str: []const u8 = "";
    var ignore_case = false;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: join [-1 F] [-2 F] [-j F] [-t CHAR] [-a 1|2] [-v 1|2] [-e STR] [-i] FILE1 FILE2\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("join (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    '1' => f1_idx = (std.fmt.parseInt(usize, m.value.?, 10) catch return 1) -| 1,
                    '2' => f2_idx = (std.fmt.parseInt(usize, m.value.?, 10) catch return 1) -| 1,
                    'j' => {
                        const v = (std.fmt.parseInt(usize, m.value.?, 10) catch return 1) -| 1;
                        f1_idx = v;
                        f2_idx = v;
                    },
                    't' => sep = if (m.value.?.len > 0) m.value.?[0] else null,
                    'a' => {
                        if (std.mem.eql(u8, m.value.?, "1")) print_unpaired_1 = true else if (std.mem.eql(u8, m.value.?, "2")) print_unpaired_2 = true;
                    },
                    'v' => {
                        only_unpaired = true;
                        if (std.mem.eql(u8, m.value.?, "1")) print_unpaired_1 = true else if (std.mem.eql(u8, m.value.?, "2")) print_unpaired_2 = true;
                    },
                    'e' => empty_str = m.value.?,
                    'i' => ignore_case = true,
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

    if (files.items.len != 2) {
        ctx.errPrint("expected two file operands", .{});
        return 1;
    }

    const data1 = readAllFile(ctx, files.items[0]) catch return 1;
    defer ctx.allocator.free(data1);
    const data2 = readAllFile(ctx, files.items[1]) catch return 1;
    defer ctx.allocator.free(data2);

    var rows1 = parseRows(ctx.allocator, data1, sep) catch return 1;
    defer freeRows(ctx.allocator, &rows1);
    var rows2 = parseRows(ctx.allocator, data2, sep) catch return 1;
    defer freeRows(ctx.allocator, &rows2);

    const out_sep: u8 = sep orelse ' ';
    var i: usize = 0;
    var j: usize = 0;

    while (i < rows1.items.len and j < rows2.items.len) {
        const k1 = getField(rows1.items[i], f1_idx, empty_str);
        const k2 = getField(rows2.items[j], f2_idx, empty_str);
        const ord = cmpKey(k1, k2, ignore_case);
        switch (ord) {
            .lt => {
                if (print_unpaired_1) writeRow(ctx.stdout, rows1.items[i], f1_idx, out_sep) catch return 1;
                i += 1;
            },
            .gt => {
                if (print_unpaired_2) writeRow(ctx.stdout, rows2.items[j], f2_idx, out_sep) catch return 1;
                j += 1;
            },
            .eq => {
                var i_end = i + 1;
                while (i_end < rows1.items.len and cmpKey(getField(rows1.items[i_end], f1_idx, empty_str), k1, ignore_case) == .eq) : (i_end += 1) {}
                var j_end = j + 1;
                while (j_end < rows2.items.len and cmpKey(getField(rows2.items[j_end], f2_idx, empty_str), k2, ignore_case) == .eq) : (j_end += 1) {}

                if (!only_unpaired) {
                    for (rows1.items[i..i_end]) |r1| {
                        for (rows2.items[j..j_end]) |r2| {
                            writeJoined(ctx.stdout, k1, r1, f1_idx, r2, f2_idx, out_sep) catch return 1;
                        }
                    }
                }
                i = i_end;
                j = j_end;
            },
        }
    }

    while (i < rows1.items.len) : (i += 1) {
        if (print_unpaired_1) writeRow(ctx.stdout, rows1.items[i], f1_idx, out_sep) catch return 1;
    }
    while (j < rows2.items.len) : (j += 1) {
        if (print_unpaired_2) writeRow(ctx.stdout, rows2.items[j], f2_idx, out_sep) catch return 1;
    }
    return 0;
}

fn getField(row: Row, idx: usize, fallback: []const u8) []const u8 {
    return if (idx < row.fields.len) row.fields[idx] else fallback;
}

fn cmpKey(a: []const u8, b: []const u8, ignore_case: bool) std.math.Order {
    if (!ignore_case) return std.mem.order(u8, a, b);
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return std.math.order(ca, cb);
    }
    return std.math.order(a.len, b.len);
}

fn writeJoined(w: *std.Io.Writer, key: []const u8, r1: Row, f1: usize, r2: Row, f2: usize, sep: u8) !void {
    try w.writeAll(key);
    for (r1.fields, 0..) |field, idx| {
        if (idx == f1) continue;
        try w.writeByte(sep);
        try w.writeAll(field);
    }
    for (r2.fields, 0..) |field, idx| {
        if (idx == f2) continue;
        try w.writeByte(sep);
        try w.writeAll(field);
    }
    try w.writeByte('\n');
}

fn writeRow(w: *std.Io.Writer, r: Row, key_idx: usize, sep: u8) !void {
    const key = if (key_idx < r.fields.len) r.fields[key_idx] else "";
    try w.writeAll(key);
    for (r.fields, 0..) |field, idx| {
        if (idx == key_idx) continue;
        try w.writeByte(sep);
        try w.writeAll(field);
    }
    try w.writeByte('\n');
}

fn readAllFile(ctx: *Context, path: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    if (std.mem.eql(u8, path, "-")) {
        _ = try ctx.stdin.streamRemaining(&aw.writer);
    } else {
        var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            return err;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = try fr.interface.streamRemaining(&aw.writer);
    }
    return aw.toOwnedSlice();
}

fn parseRows(allocator: std.mem.Allocator, data: []const u8, sep: ?u8) !std.ArrayList(Row) {
    var rows: std.ArrayList(Row) = .empty;
    errdefer freeRows(allocator, &rows);

    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        const line = if (nl) |n| data[pos..n] else data[pos..];
        pos = if (nl) |n| n + 1 else data.len;

        var fields: std.ArrayList([]const u8) = .empty;
        errdefer fields.deinit(allocator);
        if (sep) |s| {
            var it = std.mem.splitScalar(u8, line, s);
            while (it.next()) |f| try fields.append(allocator, f);
        } else {
            var it = std.mem.tokenizeAny(u8, line, " \t");
            while (it.next()) |f| try fields.append(allocator, f);
        }
        try rows.append(allocator, .{ .fields = try fields.toOwnedSlice(allocator) });
    }
    return rows;
}

fn freeRows(allocator: std.mem.Allocator, rows: *std.ArrayList(Row)) void {
    for (rows.items) |r| allocator.free(r.fields);
    rows.deinit(allocator);
}
