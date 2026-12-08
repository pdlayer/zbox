const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "expand",
    .summary = "convert tabs to spaces",
    .run = run,
};

const help_text =
    \\Usage: expand [OPTION]... [FILE]...
    \\Convert tabs in each FILE to spaces, writing to standard output.
    \\
    \\  -i, --initial   do not convert tabs after non blanks
    \\  -t, --tabs=N    have tabs N characters apart, not 8
    \\      --help      display this help and exit
    \\      --version   output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'i', .long = "initial" },
    .{ .short = 't', .long = "tabs", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var initial_only = false;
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
                        ctx.stdout.print("expand (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'i' => initial_only = true,
                    't' => {
                        tabstop = std.fmt.parseInt(usize, m.value.?, 10) catch return 1;
                        if (tabstop == 0) return 1;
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
            expandReader(ctx.stdin, ctx.stdout, tabstop, initial_only) catch {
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
            expandReader(&fr.interface, ctx.stdout, tabstop, initial_only) catch {
                status = 1;
            };
        }
    }
    return status;
}

fn expandReader(r: *std.Io.Reader, w: *std.Io.Writer, tabstop: usize, initial_only: bool) !void {
    var col: usize = 0;
    var seen_nonblank = false;
    var buf: [8192]u8 = undefined;

    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        for (buf[0..n]) |ch| {
            if (ch == '\n') {
                try w.writeByte('\n');
                col = 0;
                seen_nonblank = false;
            } else if (ch == '\t' and (!initial_only or !seen_nonblank)) {
                const spaces = tabstop - (col % tabstop);
                for (0..spaces) |_| try w.writeByte(' ');
                col += spaces;
            } else {
                if (ch != ' ' and ch != '\t') seen_nonblank = true;
                try w.writeByte(ch);
                col += 1;
            }
        }
    }
}
