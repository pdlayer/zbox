const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "hostid",
    .summary = "print the numeric identifier for the current host",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll("Usage: hostid\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("hostid (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
        ctx.errPrint("extra operand '{s}'", .{args[0]});
        return 1;
    }

    var id: u32 = 0;
    if (std.Io.Dir.openFileAbsolute(ctx.io, "/etc/hostid", .{})) |f| {
        defer f.close(ctx.io);
        var buf: [4]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &buf);
        var raw: [4]u8 = undefined;
        if (fr.interface.readSliceShort(&raw)) |n| {
            if (n == 4) id = std.mem.readInt(u32, &raw, .little);
        } else |_| {}
    } else |_| {}

    ctx.stdout.print("{x:0>8}\n", .{id}) catch return 1;
    return 0;
}
