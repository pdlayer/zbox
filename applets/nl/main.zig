const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "nl",
    .summary = "number lines of files",
    .run = run,
};

const help_text =
    \\Usage: nl [OPTION]... [FILE]...
    \\Write each FILE to standard output, with line numbers added.
    \\
    \\  -b STYLE   body numbering: a (all), t (non-empty, default), n (none)
    \\  -i NUM     line number increment (default 1)
    \\  -n FORMAT  ln (left), rn (right, default), rz (right zero-padded)
    \\  -s SEP     add SEP after line number (default TAB)
    \\  -v NUM     first line number (default 1)
    \\  -w NUM     number of columns for line numbers (default 6)
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "body-numbering", .has_arg = .required },
    .{ .short = 'i', .long = "line-increment", .has_arg = .required },
    .{ .short = 'n', .long = "number-format", .has_arg = .required },
    .{ .short = 's', .long = "number-separator", .has_arg = .required },
    .{ .short = 'v', .long = "starting-line-number", .has_arg = .required },
    .{ .short = 'w', .long = "number-width", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const BodyStyle = enum { all, non_empty, none };
const NumFmt = enum { ln, rn, rz };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var style: BodyStyle = .non_empty;
    var fmt: NumFmt = .rn;
    var sep: []const u8 = "\t";
    var line_num: i64 = 1;
    var incr: i64 = 1;
    var width: usize = 6;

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
                        ctx.stdout.print("nl (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => {
                        const v = m.value.?;
                        if (std.mem.eql(u8, v, "a")) {
                            style = .all;
                        } else if (std.mem.eql(u8, v, "t")) {
                            style = .non_empty;
                        } else if (std.mem.eql(u8, v, "n")) {
                            style = .none;
                        } else {
                            ctx.errPrint("invalid body numbering style: '{s}'", .{v});
                            return 1;
                        }
                    },
                    'n' => {
                        const v = m.value.?;
                        if (std.mem.eql(u8, v, "ln")) {
                            fmt = .ln;
                        } else if (std.mem.eql(u8, v, "rn")) {
                            fmt = .rn;
                        } else if (std.mem.eql(u8, v, "rz")) {
                            fmt = .rz;
                        } else {
                            ctx.errPrint("invalid number format: '{s}'", .{v});
                            return 1;
                        }
                    },
                    's' => sep = m.value.?,
                    'v' => line_num = std.fmt.parseInt(i64, m.value.?, 10) catch return 1,
                    'i' => incr = std.fmt.parseInt(i64, m.value.?, 10) catch return 1,
                    'w' => width = std.fmt.parseInt(usize, m.value.?, 10) catch return 1,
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

    const targets: []const []const u8 = if (files.items.len == 0) &.{"-"} else files.items;
    var status: u8 = 0;

    for (targets) |path| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer aw.deinit();
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile("-", err);
                status = 1;
                continue;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
        }

        const data = aw.written();
        var pos: usize = 0;
        while (pos < data.len) {
            const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
            const line = if (nl) |n| data[pos..n] else data[pos..];
            pos = if (nl) |n| n + 1 else data.len;

            const should_num = switch (style) {
                .all => true,
                .non_empty => line.len > 0,
                .none => false,
            };

            if (should_num) {
                writeLineNum(ctx.stdout, line_num, width, fmt) catch return 1;
                ctx.stdout.writeAll(sep) catch return 1;
                line_num += incr;
            } else {
                for (0..width) |_| ctx.stdout.writeByte(' ') catch return 1;
                ctx.stdout.writeAll(sep) catch return 1;
            }
            ctx.stdout.writeAll(line) catch return 1;
            ctx.stdout.writeByte('\n') catch return 1;
        }
    }
    return status;
}

fn writeLineNum(w: *std.Io.Writer, num: i64, width: usize, fmt: NumFmt) std.Io.Writer.Error!void {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{num}) catch unreachable;
    if (s.len >= width) return w.writeAll(s);
    const pad = width - s.len;
    switch (fmt) {
        .ln => {
            try w.writeAll(s);
            for (0..pad) |_| try w.writeByte(' ');
        },
        .rn => {
            for (0..pad) |_| try w.writeByte(' ');
            try w.writeAll(s);
        },
        .rz => {
            for (0..pad) |_| try w.writeByte('0');
            try w.writeAll(s);
        },
    }
}
