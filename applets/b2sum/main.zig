const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const hashsum = @import("../../hashsum.zig");

pub const applet: Applet = .{
    .name = "b2sum",
    .summary = "compute and check BLAKE2 message digest",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    return hashsum.runHash(ctx, args, .blake2b, .gnu);
}
