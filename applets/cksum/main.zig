const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "cksum",
    .summary = "checksum and count the bytes in a file",
    .run = run,
};

const help_text =
    \\Usage: cksum [FILE]...
    \\Print POSIX CRC checksum and byte counts of each FILE.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(5000);
    var table: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| {
            if ((c & 0x8000_0000) != 0) {
                c = (c << 1) ^ 0x04C1_1DB7;
            } else {
                c <<= 1;
            }
        }
        table[i] = c;
    }
    break :blk table;
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("cksum (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    if (args.len == 0) {
        const res = cksumReader(ctx.stdin) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        ctx.stdout.print("{d} {d}\n", .{ res.crc, res.len }) catch return 1;
        return 0;
    }

    var status: u8 = 0;
    var rbuf: [16 * 1024]u8 = undefined;
    for (args) |path| {
        if (std.mem.eql(u8, path, "-")) {
            const res = cksumReader(ctx.stdin) catch |err| {
                ctx.errFile("-", err);
                status = 1;
                continue;
            };
            ctx.stdout.print("{d} {d} -\n", .{ res.crc, res.len }) catch return 1;
            continue;
        }
        var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer f.close(ctx.io);
        var fr = f.reader(ctx.io, &rbuf);
        const res = cksumReader(&fr.interface) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        ctx.stdout.print("{d} {d} {s}\n", .{ res.crc, res.len, path }) catch return 1;
    }
    return status;
}

fn cksumReader(r: *std.Io.Reader) !struct { crc: u32, len: u64 } {
    var crc: u32 = 0;
    var total_len: u64 = 0;
    var buf: [16 * 1024]u8 = undefined;

    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        total_len += n;
        for (buf[0..n]) |b| {
            crc = (crc << 8) ^ crc_table[((crc >> 24) ^ b) & 0xFF];
        }
    }

    // POSIX cksum folds the byte length (least significant byte first) into the CRC.
    var len_rem = total_len;
    while (len_rem > 0) : (len_rem >>= 8) {
        const b: u8 = @truncate(len_rem);
        crc = (crc << 8) ^ crc_table[((crc >> 24) ^ b) & 0xFF];
    }

    return .{ .crc = ~crc, .len = total_len };
}

test "cksum matches POSIX CRC-32 test vectors" {
    var r1: std.Io.Reader = .fixed("");
    const empty = try cksumReader(&r1);
    try std.testing.expectEqual(@as(u32, 4294967295), empty.crc);
    try std.testing.expectEqual(@as(u64, 0), empty.len);

    var r2: std.Io.Reader = .fixed("hello\n");
    const hello = try cksumReader(&r2);
    try std.testing.expectEqual(@as(u32, 3015617425), hello.crc);
    try std.testing.expectEqual(@as(u64, 6), hello.len);
}
