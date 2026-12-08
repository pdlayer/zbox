const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "column",
    .summary = "columnate lists",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 't', .long = "table" },
    .{ .short = 's', .long = "separator", .has_arg = .required },
    .{ .short = 'o', .long = "output-separator", .has_arg = .required },
    .{ .short = 'c', .long = "output-width", .has_arg = .required },
    .{ .short = 'x', .long = "fillrows" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var table_mode = false;
    var sep_chars: []const u8 = " \t";
    var out_sep: []const u8 = "  ";
    var width: usize = ctx.term_width;
    var fill_rows = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: column [-tx] [-c WIDTH] [-s SEP] [-o OUTSEP] [FILE...]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("column (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    't' => table_mode = true,
                    's' => sep_chars = m.value.?,
                    'o' => out_sep = m.value.?,
                    'c' => width = std.fmt.parseInt(usize, m.value.?, 10) catch 80,
                    'x' => fill_rows = true,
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

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();

    const targets: []const []const u8 = if (files.items.len == 0) &.{"-"} else files.items;
    for (targets) |path| {
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch return 1;
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.readerStreaming(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch return 1;
        }
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(ctx.allocator);
    const data = aw.written();
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        const line = if (nl) |n| data[pos..n] else data[pos..];
        pos = if (nl) |n| n + 1 else data.len;
        if (line.len > 0) lines.append(ctx.allocator, line) catch return 1;
    }

    if (lines.items.len == 0) return 0;

    if (table_mode) {
        return runTable(ctx, lines.items, sep_chars, out_sep);
    }

    var max_len: usize = 0;
    for (lines.items) |l| if (l.len > max_len) {
        max_len = l.len;
    };
    const col_w = ((max_len + 8) / 8) * 8;
    const ncols = @max(@as(usize, 1), width / @max(@as(usize, 1), col_w));
    const nrows = (lines.items.len + ncols - 1) / ncols;

    if (fill_rows) {
        for (lines.items, 0..) |l, idx| {
            const col = idx % ncols;
            ctx.stdout.writeAll(l) catch return 1;
            if (col + 1 == ncols or idx + 1 == lines.items.len) {
                ctx.stdout.writeByte('\n') catch return 1;
            } else {
                const pad = col_w - l.len;
                for (0..pad) |_| ctx.stdout.writeByte(' ') catch return 1;
            }
        }
    } else {
        for (0..nrows) |r| {
            var c: usize = 0;
            while (c < ncols) : (c += 1) {
                const idx = c * nrows + r;
                if (idx >= lines.items.len) break;
                const l = lines.items[idx];
                ctx.stdout.writeAll(l) catch return 1;
                if ((c + 1) * nrows + r < lines.items.len) {
                    const pad = col_w - l.len;
                    for (0..pad) |_| ctx.stdout.writeByte(' ') catch return 1;
                }
            }
            ctx.stdout.writeByte('\n') catch return 1;
        }
    }
    return 0;
}

fn runTable(ctx: *Context, lines: []const []const u8, sep_chars: []const u8, out_sep: []const u8) u8 {
    var rows: std.ArrayList([][]const u8) = .empty;
    defer {
        for (rows.items) |r| ctx.allocator.free(r);
        rows.deinit(ctx.allocator);
    }

    var widths: std.ArrayList(usize) = .empty;
    defer widths.deinit(ctx.allocator);

    for (lines) |line| {
        var cols: std.ArrayList([]const u8) = .empty;
        errdefer cols.deinit(ctx.allocator);
        var it = std.mem.tokenizeAny(u8, line, sep_chars);
        while (it.next()) |tok| {
            const ci = cols.items.len;
            cols.append(ctx.allocator, tok) catch return 1;
            if (ci >= widths.items.len) {
                widths.append(ctx.allocator, tok.len) catch return 1;
            } else if (tok.len > widths.items[ci]) {
                widths.items[ci] = tok.len;
            }
        }
        rows.append(ctx.allocator, cols.toOwnedSlice(ctx.allocator) catch return 1) catch return 1;
    }

    for (rows.items) |row| {
        for (row, 0..) |cell, ci| {
            ctx.stdout.writeAll(cell) catch return 1;
            if (ci + 1 < row.len) {
                const pad = widths.items[ci] - cell.len;
                for (0..pad) |_| ctx.stdout.writeByte(' ') catch return 1;
                ctx.stdout.writeAll(out_sep) catch return 1;
            }
        }
        ctx.stdout.writeByte('\n') catch return 1;
    }
    return 0;
}
