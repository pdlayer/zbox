const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "base32",
    .summary = "base32 encode/decode data and print to standard output",
    .run = run,
};

const help_text =
    \\Usage: base32 [OPTION]... [FILE]
    \\Base32 encode or decode FILE, or standard input, to standard output.
    \\
    \\  -d, --decode          decode data
    \\  -i, --ignore-garbage  when decoding, ignore non-alphabet characters
    \\  -w, --wrap=COLS       wrap encoded lines after COLS characters (default 76).
    \\                        Use 0 to disable line wrapping
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "decode" },
    .{ .short = 'i', .long = "ignore-garbage" },
    .{ .short = 'w', .long = "wrap", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var decode = false;
    var ignore_garbage = false;
    var wrap: usize = 76;
    var file_path: ?[]const u8 = null;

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
                        ctx.stdout.print("base32 (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => decode = true,
                    'i' => ignore_garbage = true,
                    'w' => {
                        wrap = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid wrap size: '{s}'", .{m.value.?});
                            return 1;
                        };
                    },
                    else => {},
                };
            },
            .positional => |p| {
                if (file_path != null) {
                    ctx.errPrint("extra operand '{s}'", .{p});
                    return 1;
                }
                file_path = p;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_in.deinit();

    if (file_path == null or std.mem.eql(u8, file_path.?, "-")) {
        _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
    } else {
        var f = ctx.cwd.openFile(ctx.io, file_path.?, .{}) catch |err| {
            ctx.errFile(file_path.?, err);
            return 1;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.reader(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&all_in.writer) catch |err| {
            ctx.errFile(file_path.?, err);
            return 1;
        };
    }

    if (decode) {
        const decoded = decodeBase32(ctx.allocator, all_in.written(), ignore_garbage) catch {
            ctx.errPrint("invalid input", .{});
            return 1;
        };
        defer ctx.allocator.free(decoded);
        ctx.stdout.writeAll(decoded) catch return 1;
        return 0;
    }

    const encoded = encodeBase32(ctx.allocator, all_in.written()) catch return 1;
    defer ctx.allocator.free(encoded);

    if (wrap == 0) {
        ctx.stdout.writeAll(encoded) catch return 1;
        if (encoded.len > 0) ctx.stdout.writeByte('\n') catch return 1;
        return 0;
    }

    var pos: usize = 0;
    while (pos < encoded.len) {
        const end = @min(encoded.len, pos + wrap);
        ctx.stdout.writeAll(encoded[pos..end]) catch return 1;
        ctx.stdout.writeByte('\n') catch return 1;
        pos = end;
    }
    return 0;
}

fn encodeBase32(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < data.len) : (i += 5) {
        const rem = @min(5, data.len - i);
        var b: [5]u8 = .{ 0, 0, 0, 0, 0 };
        @memcpy(b[0..rem], data[i .. i + rem]);

        var chunk: [8]u8 = undefined;
        chunk[0] = alphabet[b[0] >> 3];
        chunk[1] = alphabet[((b[0] & 0x07) << 2) | (b[1] >> 6)];
        chunk[2] = if (rem >= 2) alphabet[(b[1] >> 1) & 0x1F] else '=';
        chunk[3] = if (rem >= 2) alphabet[((b[1] & 0x01) << 4) | (b[2] >> 4)] else '=';
        chunk[4] = if (rem >= 3) alphabet[((b[2] & 0x0F) << 1) | (b[3] >> 7)] else '=';
        chunk[5] = if (rem >= 4) alphabet[(b[3] >> 2) & 0x1F] else '=';
        chunk[6] = if (rem >= 4) alphabet[((b[3] & 0x03) << 3) | (b[4] >> 5)] else '=';
        chunk[7] = if (rem >= 5) alphabet[b[4] & 0x1F] else '=';
        try out.appendSlice(allocator, &chunk);
    }
    return out.toOwnedSlice(allocator);
}

fn decodeVal(ch: u8) ?u5 {
    return switch (ch) {
        'A'...'Z' => @intCast(ch - 'A'),
        '2'...'7' => @intCast(ch - '2' + 26),
        else => null,
    };
}

fn decodeBase32(allocator: std.mem.Allocator, data: []const u8, ignore_garbage: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var acc: u32 = 0;
    var bits: u5 = 0;
    for (data) |ch| {
        if (ch == '\n' or ch == '\r' or ch == '=') continue;
        const val = decodeVal(ch) orelse {
            if (ignore_garbage) continue;
            return error.InvalidInput;
        };
        acc = (acc << 5) | val;
        bits += 5;
        if (bits >= 8) {
            bits -= 8;
            try out.append(allocator, @truncate(acc >> bits));
        }
    }
    return out.toOwnedSlice(allocator);
}

test "base32 roundtrips RFC 4648 vector" {
    const enc = try encodeBase32(std.testing.allocator, "foobar");
    defer std.testing.allocator.free(enc);
    try std.testing.expectEqualStrings("MZXW6YTBOI======", enc);

    const dec = try decodeBase32(std.testing.allocator, enc, false);
    defer std.testing.allocator.free(dec);
    try std.testing.expectEqualStrings("foobar", dec);
}
