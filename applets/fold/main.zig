const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "fold",
    .summary = "wrap each input line to fit in specified width",
    .run = run,
};

const help_text =
    \\Usage: fold [OPTION]... [FILE]...
    \\Wrap input lines in each FILE, writing to standard output.
    \\
    \\  -b, --bytes         count bytes rather than columns
    \\  -s, --spaces        break at spaces
    \\  -w, --width=WIDTH   use WIDTH columns instead of 80
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "bytes" },
    .{ .short = 's', .long = "spaces" },
    .{ .short = 'w', .long = "width", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var count_bytes = false;
    var break_spaces = false;
    var width: usize = 80;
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
                        ctx.stdout.print("fold (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => count_bytes = true,
                    's' => break_spaces = true,
                    'w' => {
                        width = std.fmt.parseInt(usize, m.value.?, 10) catch return 1;
                        if (width == 0) return 1;
                    },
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
            foldLine(ctx.stdout, line, width, count_bytes, break_spaces) catch return 1;
            if (nl != null) ctx.stdout.writeByte('\n') catch return 1;
            pos = if (nl) |n| n + 1 else data.len;
        }
    }
    return status;
}

fn foldLine(w: *std.Io.Writer, line: []const u8, width: usize, count_bytes: bool, break_spaces: bool) std.Io.Writer.Error!void {
    var start: usize = 0;
    while (start < line.len) {
        var col: usize = 0;
        var i = start;
        var last_blank: ?usize = null;

        while (i < line.len) {
            const ch = line[i];
            const next_col: usize = if (count_bytes)
                col + 1
            else if (ch == '\t')
                (col + 8) & ~@as(usize, 7)
            else if (ch == 0x08)
                (if (col > 0) col - 1 else 0)
            else if (ch == '\r')
                0
            else
                col + 1;

            if (next_col > width and i > start) {
                if (break_spaces) {
                    if (last_blank) |lb| {
                        try w.writeAll(line[start .. lb + 1]);
                        try w.writeByte('\n');
                        start = lb + 1;
                        break;
                    }
                }
                try w.writeAll(line[start..i]);
                try w.writeByte('\n');
                start = i;
                break;
            }
            if (ch == ' ' or ch == '\t') last_blank = i;
            col = next_col;
            i += 1;
        } else {
            try w.writeAll(line[start..]);
            break;
        }
    }
}
