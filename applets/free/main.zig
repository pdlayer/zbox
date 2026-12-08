const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "free",
    .summary = "display amount of free and used memory in the system",
    .run = run,
};

const help_text =
    \\Usage: free [OPTION]...
    \\Display amount of free and used memory (reads /proc/meminfo).
    \\
    \\  -b, --bytes   show output in bytes
    \\  -k, --kibi    show output in kibibytes (default)
    \\  -m, --mebi    show output in mebibytes
    \\  -g, --gibi    show output in gibibytes
    \\  -h, --human   show human-readable output
    \\      --help    display this help and exit
    \\      --version output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "bytes" },
    .{ .short = 'k', .long = "kibi" },
    .{ .short = 'm', .long = "mebi" },
    .{ .short = 'g', .long = "gibi" },
    .{ .short = 'h', .long = "human" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Unit = enum { bytes, kibi, mebi, gibi, human };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var unit: Unit = .kibi;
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
                        ctx.stdout.print("free (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => unit = .bytes,
                    'k' => unit = .kibi,
                    'm' => unit = .mebi,
                    'g' => unit = .gibi,
                    'h' => unit = .human,
                    else => {},
                };
            },
            .positional => |p| {
                ctx.errPrint("unexpected argument '{s}'", .{p});
                return 1;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var f = std.Io.Dir.openFileAbsolute(ctx.io, "/proc/meminfo", .{}) catch |err| {
        ctx.errFile("/proc/meminfo", err);
        return 1;
    };
    defer f.close(ctx.io);

    var rbuf: [4096]u8 = undefined;
    var fr = f.readerStreaming(ctx.io, &rbuf);
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    _ = fr.interface.streamRemaining(&aw.writer) catch return 1;

    var mem_total: u64 = 0;
    var mem_free: u64 = 0;
    var mem_avail: u64 = 0;
    var buffers: u64 = 0;
    var cached: u64 = 0;
    var sreclaim: u64 = 0;
    var shmem: u64 = 0;
    var swap_total: u64 = 0;
    var swap_free: u64 = 0;

    var lines = std.mem.splitScalar(u8, aw.written(), '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        var tok = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        const val_s = tok.next() orelse continue;
        const kb = std.fmt.parseInt(u64, val_s, 10) catch continue;
        const bytes = kb * 1024;

        if (std.mem.eql(u8, key, "MemTotal")) mem_total = bytes else if (std.mem.eql(u8, key, "MemFree")) mem_free = bytes else if (std.mem.eql(u8, key, "MemAvailable")) mem_avail = bytes else if (std.mem.eql(u8, key, "Buffers")) buffers = bytes else if (std.mem.eql(u8, key, "Cached")) cached = bytes else if (std.mem.eql(u8, key, "SReclaimable")) sreclaim = bytes else if (std.mem.eql(u8, key, "Shmem")) shmem = bytes else if (std.mem.eql(u8, key, "SwapTotal")) swap_total = bytes else if (std.mem.eql(u8, key, "SwapFree")) swap_free = bytes;
    }

    const buff_cache = buffers + cached + sreclaim;
    const mem_used = if (mem_total >= mem_free + buff_cache) mem_total - mem_free - buff_cache else 0;
    const swap_used = if (swap_total >= swap_free) swap_total - swap_free else 0;

    ctx.stdout.writeAll("               total        used        free      shared  buff/cache   available\n") catch return 1;
    var b: [6][32]u8 = undefined;
    ctx.stdout.print("Mem:     {s:>11} {s:>11} {s:>11} {s:>11} {s:>11} {s:>11}\n", .{
        fmtVal(mem_total, unit, &b[0]),
        fmtVal(mem_used, unit, &b[1]),
        fmtVal(mem_free, unit, &b[2]),
        fmtVal(shmem, unit, &b[3]),
        fmtVal(buff_cache, unit, &b[4]),
        fmtVal(mem_avail, unit, &b[5]),
    }) catch return 1;
    ctx.stdout.print("Swap:    {s:>11} {s:>11} {s:>11}\n", .{
        fmtVal(swap_total, unit, &b[0]),
        fmtVal(swap_used, unit, &b[1]),
        fmtVal(swap_free, unit, &b[2]),
    }) catch return 1;
    return 0;
}

fn fmtVal(bytes: u64, unit: Unit, buf: []u8) []const u8 {
    return switch (unit) {
        .human => fmt_mod.formatHumanSize(bytes, buf),
        .bytes => std.fmt.bufPrint(buf, "{d}", .{bytes}) catch "0",
        .kibi => std.fmt.bufPrint(buf, "{d}", .{bytes / 1024}) catch "0",
        .mebi => std.fmt.bufPrint(buf, "{d}", .{bytes / (1024 * 1024)}) catch "0",
        .gibi => std.fmt.bufPrint(buf, "{d}", .{bytes / (1024 * 1024 * 1024)}) catch "0",
    };
}
