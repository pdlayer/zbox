const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "link",
    .summary = "call the link function to create a link to a file",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll("Usage: link FILE1 FILE2\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("link (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    var rest = args;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
    if (rest.len != 2) {
        ctx.errPrint("expected exactly two operands", .{});
        return 1;
    }

    ctx.cwd.hardLink(rest[0], ctx.cwd, rest[1], ctx.io, .{}) catch |err| {
        ctx.errFile(rest[1], err);
        return 1;
    };
    return 0;
}
