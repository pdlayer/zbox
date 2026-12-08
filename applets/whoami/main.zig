const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "whoami",
    .summary = "print effective user name",
    .run = run,
};

const help_text =
    \\Usage: whoami [OPTION]...
    \\Print the user name associated with the current effective user ID.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("whoami (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    if (args.len > 0) {
        ctx.errPrint("extra operand '{s}'", .{args[0]});
        return 1;
    }

    const euid: u32 = if (builtin.os.tag == .linux)
        @intCast(std.os.linux.geteuid())
    else
        @intCast(std.posix.system.geteuid());

    var cache = passwd.IdCache.init(ctx.allocator);
    defer cache.deinit();
    cache.ensureLoaded(ctx.io);

    const name = cache.userNameExact(euid) orelse {
        ctx.errPrint("cannot find name for user ID {d}", .{euid});
        return 1;
    };

    ctx.stdout.print("{s}\n", .{name}) catch return 1;
    return 0;
}

test "whoami prints current user name" {
    var in_r: std.Io.Reader = .fixed("");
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
        .prog_name = "whoami",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expect(out_w.written().len > 1);
}
