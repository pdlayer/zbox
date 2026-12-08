const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "shuf",
    .summary = "generate random permutations",
    .run = run,
};

const help_text =
    \\Usage: shuf [OPTION]... [FILE]
    \\  or:  shuf -e [OPTION]... [ARG]...
    \\  or:  shuf -i LO-HI [OPTION]...
    \\Write a random permutation of the input lines to standard output.
    \\
    \\  -e, --echo                treat each ARG as an input line
    \\  -i, --input-range=LO-HI   treat each number LO through HI as an input line
    \\  -n, --head-count=COUNT    output at most COUNT lines
    \\  -r, --repeat              output lines can be repeated
    \\  -z, --zero-terminated     line delimiter is NUL, not newline
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'e', .long = "echo" },
    .{ .short = 'i', .long = "input-range", .has_arg = .required },
    .{ .short = 'n', .long = "head-count", .has_arg = .required },
    .{ .short = 'r', .long = "repeat" },
    .{ .short = 'z', .long = "zero-terminated" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var echo_mode = false;
    var range_str: ?[]const u8 = null;
    var head_count: ?usize = null;
    var repeat = false;
    var delim: u8 = '\n';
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
                        ctx.stdout.print("shuf (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'e' => echo_mode = true,
                    'i' => range_str = m.value.?,
                    'n' => head_count = std.fmt.parseInt(usize, m.value.?, 10) catch return 1,
                    'r' => repeat = true,
                    'z' => delim = 0,
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var seed_bytes: [8]u8 = undefined;
    ctx.io.random(&seed_bytes);
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_bytes, .little));
    const rand = prng.random();

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var lines: std.ArrayList([]const u8) = .empty;

    if (range_str) |rs| {
        const dash = std.mem.indexOfScalar(u8, rs, '-') orelse {
            ctx.errPrint("invalid input range: '{s}'", .{rs});
            return 1;
        };
        const lo = std.fmt.parseInt(i64, rs[0..dash], 10) catch return 1;
        const hi = std.fmt.parseInt(i64, rs[dash + 1 ..], 10) catch return 1;
        if (hi < lo) return 0;
        var v = lo;
        while (v <= hi) : (v += 1) {
            const s = std.fmt.allocPrint(alloc, "{d}", .{v}) catch return 1;
            lines.append(alloc, s) catch return 1;
        }
    } else if (echo_mode) {
        lines.appendSlice(alloc, pos.items) catch return 1;
    } else {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        if (pos.items.len == 0 or std.mem.eql(u8, pos.items[0], "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch return 1;
        } else {
            var f = ctx.cwd.openFile(ctx.io, pos.items[0], .{}) catch |err| {
                ctx.errFile(pos.items[0], err);
                return 1;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch return 1;
        }
        const data = aw.written();
        var p: usize = 0;
        while (p < data.len) {
            const nl = std.mem.indexOfScalarPos(u8, data, p, delim);
            if (nl) |n| {
                lines.append(alloc, data[p..n]) catch return 1;
                p = n + 1;
            } else {
                lines.append(alloc, data[p..]) catch return 1;
                break;
            }
        }
    }

    if (lines.items.len == 0) return 0;

    if (repeat) {
        const limit = head_count orelse lines.items.len;
        for (0..limit) |_| {
            const idx = rand.uintLessThan(usize, lines.items.len);
            ctx.stdout.writeAll(lines.items[idx]) catch return 1;
            ctx.stdout.writeByte(delim) catch return 1;
        }
        return 0;
    }

    // Fisher-Yates shuffle
    var i = lines.items.len;
    while (i > 1) {
        i -= 1;
        const j = rand.uintLessThan(usize, i + 1);
        std.mem.swap([]const u8, &lines.items[i], &lines.items[j]);
    }

    const emit_n = if (head_count) |hc| @min(hc, lines.items.len) else lines.items.len;
    for (lines.items[0..emit_n]) |line| {
        ctx.stdout.writeAll(line) catch return 1;
        ctx.stdout.writeByte(delim) catch return 1;
    }
    return 0;
}
