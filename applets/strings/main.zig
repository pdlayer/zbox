const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "strings",
    .summary = "print the sequences of printable characters in files",
    .run = run,
};

const help_text =
    \\Usage: strings [OPTION]... [FILE]...
    \\Print sequences of printable characters in each FILE.
    \\
    \\  -n, --bytes=MIN   locate & print sequences of at least MIN chars (default 4)
    \\  -t, --radix=FMT   print offset before each string: o (oct), d (dec), x (hex)
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'n', .long = "bytes", .has_arg = .required },
    .{ .short = 't', .long = "radix", .has_arg = .required },
    .{ .short = 'a', .long = "all" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Radix = enum { none, oct, dec, hex };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var min_len: usize = 4;
    var radix: Radix = .none;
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
                        ctx.stdout.print("strings (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'n' => {
                        min_len = std.fmt.parseInt(usize, m.value.?, 10) catch return 1;
                        if (min_len == 0) return 1;
                    },
                    't' => {
                        const v = m.value.?;
                        if (std.mem.eql(u8, v, "o")) {
                            radix = .oct;
                        } else if (std.mem.eql(u8, v, "d")) {
                            radix = .dec;
                        } else if (std.mem.eql(u8, v, "x")) {
                            radix = .hex;
                        } else {
                            ctx.errPrint("invalid radix: '{s}'", .{v});
                            return 1;
                        }
                    },
                    'a' => {},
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
            scanStrings(ctx.allocator, ctx.stdin, ctx.stdout, min_len, radix) catch {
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
            scanStrings(ctx.allocator, &fr.interface, ctx.stdout, min_len, radix) catch {
                status = 1;
            };
        }
    }
    return status;
}

fn scanStrings(allocator: std.mem.Allocator, r: *std.Io.Reader, w: *std.Io.Writer, min_len: usize, radix: Radix) !void {
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);

    var offset: u64 = 0;
    var start_offset: u64 = 0;
    var buf: [8192]u8 = undefined;

    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        for (buf[0..n]) |b| {
            if ((b >= 0x20 and b <= 0x7E) or b == '\t') {
                if (cur.items.len == 0) start_offset = offset;
                try cur.append(allocator, b);
            } else {
                if (cur.items.len >= min_len) {
                    try emitString(w, start_offset, cur.items, radix);
                }
                cur.clearRetainingCapacity();
            }
            offset += 1;
        }
    }
    if (cur.items.len >= min_len) {
        try emitString(w, start_offset, cur.items, radix);
    }
}

fn emitString(w: *std.Io.Writer, off: u64, s: []const u8, radix: Radix) std.Io.Writer.Error!void {
    switch (radix) {
        .none => {},
        .oct => try w.print("{o:>7} ", .{off}),
        .dec => try w.print("{d:>7} ", .{off}),
        .hex => try w.print("{x:>7} ", .{off}),
    }
    try w.writeAll(s);
    try w.writeByte('\n');
}
