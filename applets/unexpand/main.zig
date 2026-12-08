const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "unexpand",
    .summary = "convert spaces to tabs",
    .run = run,
};

const help_text =
    \\Usage: unexpand [OPTION]... [FILE]...
    \\Convert blanks in each FILE to tabs, writing to standard output.
    \\
    \\  -a, --all      convert all blanks, instead of just initial blanks
    \\  -t, --tabs=N   have tabs N characters apart instead of 8 (enables -a)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "all" },
    .{ .short = 't', .long = "tabs", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var convert_all = false;
    var tabstop: usize = 8;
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
                        ctx.stdout.print("unexpand (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => convert_all = true,
                    't' => {
                        tabstop = std.fmt.parseInt(usize, m.value.?, 10) catch return 1;
                        if (tabstop == 0) return 1;
                        convert_all = true;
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
        var rbuf: [16 * 1024]u8 = undefined;
        if (std.mem.eql(u8, path, "-")) {
            unexpandReader(ctx.stdin, ctx.stdout, tabstop, convert_all) catch {
                status = 1;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            defer f.close(ctx.io);
            var fr = f.reader(ctx.io, &rbuf);
            unexpandReader(&fr.interface, ctx.stdout, tabstop, convert_all) catch {
                status = 1;
            };
        }
    }
    return status;
}

fn unexpandReader(r: *std.Io.Reader, w: *std.Io.Writer, tabstop: usize, convert_all: bool) !void {
    var col: usize = 0;
    var pending_spaces: usize = 0;
    var converting = true;
    var buf: [8192]u8 = undefined;

    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        for (buf[0..n]) |ch| {
            if (converting and ch == ' ') {
                col += 1;
                pending_spaces += 1;
                if (col % tabstop == 0) {
                    if (pending_spaces > 1) {
                        try w.writeByte('\t');
                    } else {
                        try w.writeByte(' ');
                    }
                    pending_spaces = 0;
                }
            } else if (converting and ch == '\t') {
                try w.writeByte('\t');
                pending_spaces = 0;
                col = ((col / tabstop) + 1) * tabstop;
            } else {
                for (0..pending_spaces) |_| try w.writeByte(' ');
                pending_spaces = 0;
                try w.writeByte(ch);
                if (ch == '\n') {
                    col = 0;
                    converting = true;
                } else {
                    col += 1;
                    if (!convert_all) converting = false;
                }
            }
        }
    }
    for (0..pending_spaces) |_| try w.writeByte(' ');
}
