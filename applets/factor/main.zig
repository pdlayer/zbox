const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "factor",
    .summary = "factor numbers",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll("Usage: factor [NUMBER]...\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("factor (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var status: u8 = 0;
    if (args.len > 0) {
        for (args) |arg| {
            if (!factorOne(ctx, arg)) status = 1;
        }
        return status;
    }

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();
    _ = ctx.stdin.streamRemaining(&aw.writer) catch return 1;
    var it = std.mem.tokenizeAny(u8, aw.written(), " \t\r\n");
    while (it.next()) |tok| {
        if (!factorOne(ctx, tok)) status = 1;
    }
    return status;
}

fn factorOne(ctx: *Context, s: []const u8) bool {
    const n = std.fmt.parseInt(u128, s, 10) catch {
        ctx.errPrint("'{s}' is not a valid positive integer", .{s});
        return false;
    };
    ctx.stdout.print("{d}:", .{n}) catch return false;
    if (n >= 2) {
        var rem = n;
        while (rem % 2 == 0) {
            ctx.stdout.writeAll(" 2") catch return false;
            rem /= 2;
        }
        var d: u128 = 3;
        while (d * d <= rem) : (d += 2) {
            while (rem % d == 0) {
                ctx.stdout.print(" {d}", .{d}) catch return false;
                rem /= d;
            }
        }
        if (rem > 1) {
            ctx.stdout.print(" {d}", .{rem}) catch return false;
        }
    }
    ctx.stdout.writeByte('\n') catch return false;
    return true;
}
