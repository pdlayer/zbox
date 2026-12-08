const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "base64",
    .summary = "base64 encode/decode data and print to standard output",
    .run = run,
};

const help_text =
    \\Usage: base64 [OPTION]... [FILE]
    \\Base64 encode or decode FILE, or standard input, to standard output.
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
                        ctx.stdout.print("base64 (zbox) {s}\n", .{build_options.version}) catch return 1;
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
        var cleaned: std.ArrayList(u8) = .empty;
        defer cleaned.deinit(ctx.allocator);
        for (all_in.written()) |b| {
            if (b == '\n' or b == '\r') continue;
            if (isBase64Char(b)) {
                cleaned.append(ctx.allocator, b) catch return 1;
            } else if (!ignore_garbage) {
                ctx.errPrint("invalid input", .{});
                return 1;
            }
        }
        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(cleaned.items) catch {
            ctx.errPrint("invalid input", .{});
            return 1;
        };
        const out_buf = ctx.allocator.alloc(u8, dec_len) catch return 1;
        defer ctx.allocator.free(out_buf);
        std.base64.standard.Decoder.decode(out_buf, cleaned.items) catch {
            ctx.errPrint("invalid input", .{});
            return 1;
        };
        ctx.stdout.writeAll(out_buf) catch return 1;
        return 0;
    }

    const enc_len = std.base64.standard.Encoder.calcSize(all_in.written().len);
    const enc_buf = ctx.allocator.alloc(u8, enc_len) catch return 1;
    defer ctx.allocator.free(enc_buf);
    const encoded = std.base64.standard.Encoder.encode(enc_buf, all_in.written());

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

fn isBase64Char(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or
        (b >= '0' and b <= '9') or b == '+' or b == '/' or b == '=';
}

test "base64 roundtrips encode and decode" {
    var in_r: std.Io.Reader = .fixed("hello zig\n");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "base64",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expectEqualStrings("aGVsbG8gemlnCg==\n", out_w.written());

    var dec_in: std.Io.Reader = .fixed(out_w.written());
    var dec_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer dec_out.deinit();
    ctx.stdin = &dec_in;
    ctx.stdout = &dec_out.writer;
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-d"}));
    try std.testing.expectEqualStrings("hello zig\n", dec_out.written());
}
