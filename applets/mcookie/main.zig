const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "mcookie",
    .summary = "generate magic cookies for xauth",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "file", .has_arg = .required },
    .{ .short = 'm', .long = "max-size", .has_arg = .required },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var extra_files: std.ArrayList([]const u8) = .empty;
    defer extra_files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: mcookie [-f FILE] [-v]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("mcookie (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => extra_files.append(ctx.allocator, m.value.?) catch return 1,
                    'm', 'v' => {},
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

    var hasher = std.crypto.hash.Md5.init(.{});
    var rand_bytes: [32]u8 = undefined;
    ctx.io.random(&rand_bytes);
    hasher.update(&rand_bytes);

    for (extra_files.items) |path| {
        if (ctx.cwd.openFile(ctx.io, path, .{})) |f| {
            defer f.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var fr = f.readerStreaming(ctx.io, &rbuf);
            var chunk: [4096]u8 = undefined;
            const n = fr.interface.readSliceShort(&chunk) catch 0;
            if (n > 0) hasher.update(chunk[0..n]);
        } else |_| {}
    }

    var digest: [16]u8 = undefined;
    hasher.final(&digest);
    const hex_chars = "0123456789abcdef";
    var out: [32]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0xf];
    }
    ctx.stdout.print("{s}\n", .{out}) catch return 1;
    return 0;
}
