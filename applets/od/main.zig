const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "od",
    .summary = "dump files in octal and other formats",
    .run = run,
};

const help_text =
    \\Usage: od [OPTION]... [FILE]...
    \\Write an unambiguous representation of FILE to standard output.
    \\
    \\  -A, --address-radix=RADIX  o (octal), d (dec), x (hex), n (none)
    \\  -j, --skip-bytes=BYTES     skip BYTES input bytes first
    \\  -N, --read-bytes=BYTES     limit dump to BYTES input bytes
    \\  -t, --format=TYPE          x1, x2, o1, o2, d1, u1, c
    \\  -x                         same as -t x2
    \\  -o                         same as -t o2
    \\  -c                         same as -t c
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'A', .long = "address-radix", .has_arg = .required },
    .{ .short = 'j', .long = "skip-bytes", .has_arg = .required },
    .{ .short = 'N', .long = "read-bytes", .has_arg = .required },
    .{ .short = 't', .long = "format", .has_arg = .required },
    .{ .short = 'x' },
    .{ .short = 'o' },
    .{ .short = 'c' },
    .{ .long = "help" },
    .{ .long = "version" },
};

const AddrRadix = enum { oct, dec, hex, none };
const OutFmt = enum { o2, o1, x2, x1, d1, u1, c };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var addr_radix: AddrRadix = .oct;
    var out_fmt: OutFmt = .o2;
    var skip_bytes: usize = 0;
    var max_bytes: ?usize = null;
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
                        ctx.stdout.print("od (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'A' => {
                        const v = m.value.?;
                        if (std.mem.eql(u8, v, "o")) {
                            addr_radix = .oct;
                        } else if (std.mem.eql(u8, v, "d")) {
                            addr_radix = .dec;
                        } else if (std.mem.eql(u8, v, "x")) {
                            addr_radix = .hex;
                        } else if (std.mem.eql(u8, v, "n")) {
                            addr_radix = .none;
                        } else {
                            ctx.errPrint("invalid address radix '{s}'", .{v});
                            return 1;
                        }
                    },
                    'j' => skip_bytes = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
                    'N' => max_bytes = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
                    't' => {
                        const v = m.value.?;
                        if (std.mem.eql(u8, v, "x1")) {
                            out_fmt = .x1;
                        } else if (std.mem.eql(u8, v, "x2") or std.mem.eql(u8, v, "x")) {
                            out_fmt = .x2;
                        } else if (std.mem.eql(u8, v, "o1")) {
                            out_fmt = .o1;
                        } else if (std.mem.eql(u8, v, "o2") or std.mem.eql(u8, v, "o")) {
                            out_fmt = .o2;
                        } else if (std.mem.eql(u8, v, "d1")) {
                            out_fmt = .d1;
                        } else if (std.mem.eql(u8, v, "u1")) {
                            out_fmt = .u1;
                        } else if (std.mem.eql(u8, v, "c")) {
                            out_fmt = .c;
                        } else {
                            ctx.errPrint("unsupported format '{s}'", .{v});
                            return 1;
                        }
                    },
                    'x' => out_fmt = .x2,
                    'o' => out_fmt = .o2,
                    'c' => out_fmt = .c,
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

    var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_in.deinit();

    const targets: []const []const u8 = if (files.items.len == 0) &.{"-"} else files.items;
    for (targets) |path| {
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
                ctx.errFile("-", err);
                return 1;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&all_in.writer) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
        }
    }

    const full = all_in.written();
    const start = @min(skip_bytes, full.len);
    const end = if (max_bytes) |mb| @min(full.len, start + mb) else full.len;
    const data = full[start..end];

    var pos: usize = 0;
    while (pos < data.len) {
        const chunk_end = @min(data.len, pos + 16);
        const chunk = data[pos..chunk_end];

        writeAddr(ctx.stdout, start + pos, addr_radix) catch return 1;

        switch (out_fmt) {
            .x1 => {
                for (chunk) |b| ctx.stdout.print(" {x:0>2}", .{b}) catch return 1;
            },
            .o1 => {
                for (chunk) |b| ctx.stdout.print(" {o:0>3}", .{b}) catch return 1;
            },
            .u1 => {
                for (chunk) |b| ctx.stdout.print(" {d:>3}", .{b}) catch return 1;
            },
            .d1 => {
                for (chunk) |b| ctx.stdout.print(" {d:>4}", .{@as(i8, @bitCast(b))}) catch return 1;
            },
            .x2 => {
                var i: usize = 0;
                while (i < chunk.len) : (i += 2) {
                    const lo: u16 = chunk[i];
                    const hi: u16 = if (i + 1 < chunk.len) chunk[i + 1] else 0;
                    const val: u16 = lo | (hi << 8);
                    ctx.stdout.print(" {x:0>4}", .{val}) catch return 1;
                }
            },
            .o2 => {
                var i: usize = 0;
                while (i < chunk.len) : (i += 2) {
                    const lo: u16 = chunk[i];
                    const hi: u16 = if (i + 1 < chunk.len) chunk[i + 1] else 0;
                    const val: u16 = lo | (hi << 8);
                    ctx.stdout.print(" {o:0>6}", .{val}) catch return 1;
                }
            },
            .c => {
                for (chunk) |b| {
                    switch (b) {
                        0 => ctx.stdout.writeAll("  \\0") catch return 1,
                        '\n' => ctx.stdout.writeAll("  \\n") catch return 1,
                        '\r' => ctx.stdout.writeAll("  \\r") catch return 1,
                        '\t' => ctx.stdout.writeAll("  \\t") catch return 1,
                        0x07 => ctx.stdout.writeAll("  \\a") catch return 1,
                        0x08 => ctx.stdout.writeAll("  \\b") catch return 1,
                        0x0C => ctx.stdout.writeAll("  \\f") catch return 1,
                        0x0B => ctx.stdout.writeAll("  \\v") catch return 1,
                        0x20...0x7E => ctx.stdout.print("   {c}", .{b}) catch return 1,
                        else => ctx.stdout.print(" {o:0>3}", .{b}) catch return 1,
                    }
                }
            },
        }
        ctx.stdout.writeByte('\n') catch return 1;
        pos = chunk_end;
    }

    if (addr_radix != .none) {
        writeAddr(ctx.stdout, start + data.len, addr_radix) catch return 1;
        ctx.stdout.writeByte('\n') catch return 1;
    }
    return 0;
}

fn writeAddr(w: *std.Io.Writer, addr: usize, radix: AddrRadix) std.Io.Writer.Error!void {
    switch (radix) {
        .oct => try w.print("{o:0>7}", .{addr}),
        .dec => try w.print("{d:0>7}", .{addr}),
        .hex => try w.print("{x:0>6}", .{addr}),
        .none => {},
    }
}
