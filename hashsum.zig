const std = @import("std");
const build_options = @import("build_options");
const Context = @import("ctx.zig").Context;
const args_mod = @import("args.zig");

pub const Algo = enum {
    md5,
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,
    blake2b,

    pub fn tagName(self: Algo) []const u8 {
        return switch (self) {
            .md5 => "MD5",
            .sha1 => "SHA1",
            .sha224 => "SHA224",
            .sha256 => "SHA256",
            .sha384 => "SHA384",
            .sha512 => "SHA512",
            .blake2b => "BLAKE2b",
        };
    }

    pub fn digestLen(self: Algo) usize {
        return switch (self) {
            .md5 => std.crypto.hash.Md5.digest_length,
            .sha1 => std.crypto.hash.Sha1.digest_length,
            .sha224 => std.crypto.hash.sha2.Sha224.digest_length,
            .sha256 => std.crypto.hash.sha2.Sha256.digest_length,
            .sha384 => std.crypto.hash.sha2.Sha384.digest_length,
            .sha512 => std.crypto.hash.sha2.Sha512.digest_length,
            .blake2b => std.crypto.hash.blake2.Blake2b512.digest_length,
        };
    }
};

pub const Style = enum { gnu, bsd };

const gnu_options = [_]args_mod.Option{
    .{ .short = 'b', .long = "binary" },
    .{ .short = 'c', .long = "check" },
    .{ .short = 't', .long = "text" },
    .{ .long = "tag" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 's', .long = "status" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const bsd_options = [_]args_mod.Option{
    .{ .short = 'q' },
    .{ .short = 'r' },
    .{ .short = 's', .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn runHash(ctx: *Context, args: []const []const u8, comptime algo: Algo, comptime style: Style) u8 {
    return switch (style) {
        .gnu => runGnu(ctx, args, algo),
        .bsd => runBsd(ctx, args, algo),
    };
}

fn runGnu(ctx: *Context, args: []const []const u8, comptime algo: Algo) u8 {
    var check_mode = false;
    var tag_mode = false;
    var quiet = false;
    var status_only = false;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&gnu_options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print(
                            "Usage: {s} [OPTION]... [FILE]...\nPrint or check {s} checksums.\n\n  -c, --check   read checksums from the FILEs and check them\n      --tag     create a BSD-style checksum\n  -q, --quiet   don't print OK for each successfully verified file\n  -s, --status  don't output anything, status code shows success\n      --help    display this help and exit\n      --version output version information and exit\n",
                            .{ ctx.prog_name, algo.tagName() },
                        ) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "tag")) {
                        tag_mode = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'c' => check_mode = true,
                    'q' => quiet = true,
                    's' => status_only = true,
                    'b', 't' => {},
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

    if (check_mode) {
        return checkFiles(ctx, files.items, algo, quiet, status_only);
    }

    var hex_buf: [128]u8 = undefined;
    if (files.items.len == 0) {
        const hex = hashReaderHex(algo, ctx.stdin, &hex_buf) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        if (tag_mode) {
            ctx.stdout.print("{s} (-) = {s}\n", .{ algo.tagName(), hex }) catch return 1;
        } else {
            ctx.stdout.print("{s}  -\n", .{hex}) catch return 1;
        }
        return 0;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        const hex = hashPathHex(ctx, algo, path, &hex_buf) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        if (tag_mode) {
            ctx.stdout.print("{s} ({s}) = {s}\n", .{ algo.tagName(), path, hex }) catch return 1;
        } else {
            ctx.stdout.print("{s}  {s}\n", .{ hex, path }) catch return 1;
        }
    }
    return status;
}

fn runBsd(ctx: *Context, args: []const []const u8, comptime algo: Algo) u8 {
    var quiet = false;
    var reverse = false;
    var string_arg: ?[]const u8 = null;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&bsd_options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print(
                            "Usage: {s} [-qr] [-s string] [file ...]\nCalculate {s} message digests (BSD-style).\n",
                            .{ ctx.prog_name, algo.tagName() },
                        ) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'q' => quiet = true,
                    'r' => reverse = true,
                    's' => string_arg = m.value.?,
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

    var hex_buf: [128]u8 = undefined;
    if (string_arg) |s| {
        var r: std.Io.Reader = .fixed(s);
        const hex = hashReaderHex(algo, &r, &hex_buf) catch return 1;
        if (quiet) {
            ctx.stdout.print("{s}\n", .{hex}) catch return 1;
        } else if (reverse) {
            ctx.stdout.print("{s} \"{s}\"\n", .{ hex, s }) catch return 1;
        } else {
            ctx.stdout.print("{s} (\"{s}\") = {s}\n", .{ algo.tagName(), s, hex }) catch return 1;
        }
        if (files.items.len == 0) return 0;
    }

    if (files.items.len == 0) {
        const hex = hashReaderHex(algo, ctx.stdin, &hex_buf) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        ctx.stdout.print("{s}\n", .{hex}) catch return 1;
        return 0;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        const hex = hashPathHex(ctx, algo, path, &hex_buf) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        if (quiet) {
            ctx.stdout.print("{s}\n", .{hex}) catch return 1;
        } else if (reverse) {
            ctx.stdout.print("{s} {s}\n", .{ hex, path }) catch return 1;
        } else {
            ctx.stdout.print("{s} ({s}) = {s}\n", .{ algo.tagName(), path, hex }) catch return 1;
        }
    }
    return status;
}

fn checkFiles(ctx: *Context, files: []const []const u8, comptime algo: Algo, quiet: bool, status_only: bool) u8 {
    const list: []const []const u8 = if (files.len == 0) &.{"-"} else files;
    var failed: usize = 0;
    var total: usize = 0;

    for (list) |chk_path| {
        var content: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer content.deinit();

        if (std.mem.eql(u8, chk_path, "-")) {
            _ = ctx.stdin.streamRemaining(&content.writer) catch |err| {
                ctx.errFile("-", err);
                return 1;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, chk_path, .{}) catch |err| {
                ctx.errFile(chk_path, err);
                return 1;
            };
            defer f.close(ctx.io);
            var rbuf: [8192]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&content.writer) catch |err| {
                ctx.errFile(chk_path, err);
                return 1;
            };
        }

        const expected_hex_len = algo.digestLen() * 2;
        var lines = std.mem.splitScalar(u8, content.written(), '\n');
        var hex_buf: [128]u8 = undefined;

        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;

            // Support GNU `<hex>  <path>` and `<hex> *<path>`.
            if (line.len < expected_hex_len + 3) continue;
            const expected_hex = line[0..expected_hex_len];
            if (line[expected_hex_len] != ' ') continue;
            if (line[expected_hex_len + 1] != ' ' and line[expected_hex_len + 1] != '*') continue;
            const target_path = line[expected_hex_len + 2 ..];
            total += 1;

            const actual = hashPathHex(ctx, algo, target_path, &hex_buf) catch {
                failed += 1;
                if (!status_only) {
                    ctx.stdout.print("{s}: FAILED open or read\n", .{target_path}) catch return 1;
                }
                continue;
            };

            if (std.ascii.eqlIgnoreCase(actual, expected_hex)) {
                if (!quiet and !status_only) {
                    ctx.stdout.print("{s}: OK\n", .{target_path}) catch return 1;
                }
            } else {
                failed += 1;
                if (!status_only) {
                    ctx.stdout.print("{s}: FAILED\n", .{target_path}) catch return 1;
                }
            }
        }
    }

    if (total == 0) {
        if (!status_only) ctx.errPrint("no properly formatted checksum lines found", .{});
        return 1;
    }
    if (failed > 0) {
        if (!status_only) {
            ctx.errPrint("WARNING: {d} computed checksum(s) did NOT match", .{failed});
        }
        return 1;
    }
    return 0;
}

fn hashPathHex(ctx: *Context, comptime algo: Algo, path: []const u8, hex_buf: *[128]u8) ![]const u8 {
    if (std.mem.eql(u8, path, "-")) {
        return hashReaderHex(algo, ctx.stdin, hex_buf);
    }
    var file = try ctx.cwd.openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = file.reader(ctx.io, &rbuf);
    return hashReaderHex(algo, &fr.interface, hex_buf);
}

pub fn hashReaderHex(comptime algo: Algo, r: *std.Io.Reader, hex_buf: *[128]u8) ![]const u8 {
    const Hasher = switch (algo) {
        .md5 => std.crypto.hash.Md5,
        .sha1 => std.crypto.hash.Sha1,
        .sha224 => std.crypto.hash.sha2.Sha224,
        .sha256 => std.crypto.hash.sha2.Sha256,
        .sha384 => std.crypto.hash.sha2.Sha384,
        .sha512 => std.crypto.hash.sha2.Sha512,
        .blake2b => std.crypto.hash.blake2.Blake2b512,
    };

    var hasher = Hasher.init(.{});
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }

    var digest: [Hasher.digest_length]u8 = undefined;
    hasher.final(&digest);

    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        hex_buf[i * 2] = hex_chars[b >> 4];
        hex_buf[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    return hex_buf[0 .. Hasher.digest_length * 2];
}

test "hashsum computes known MD5 and SHA256 digests" {
    var r1: std.Io.Reader = .fixed("hello\n");
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("b1946ac92492d2347c6235b4d2611184", try hashReaderHex(.md5, &r1, &buf));

    var r2: std.Io.Reader = .fixed("hello\n");
    try std.testing.expectEqualStrings(
        "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03",
        try hashReaderHex(.sha256, &r2, &buf),
    );
}
