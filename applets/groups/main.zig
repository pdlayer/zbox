const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "groups",
    .summary = "print the groups a user is in",
    .run = run,
};

const help_text =
    \\Usage: groups [OPTION]... [USERNAME]...
    \\Print group memberships for each USERNAME or, if no USERNAME is specified,
    \\for the current process.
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
            ctx.stdout.print("groups (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var cache = passwd.IdCache.init(ctx.allocator);
    defer cache.deinit();
    cache.ensureLoaded(ctx.io);

    if (args.len == 0) {
        const egid: u32 = if (builtin.os.tag == .linux)
            @intCast(std.os.linux.getegid())
        else
            @intCast(std.posix.system.getegid());

        var gids: std.ArrayList(u32) = .empty;
        defer gids.deinit(ctx.allocator);
        gids.append(ctx.allocator, egid) catch return 1;

        var raw_buf: [128]std.posix.gid_t = undefined;
        const count: usize = if (builtin.os.tag == .linux) blk: {
            const rc = std.os.linux.syscall2(.getgroups, raw_buf.len, @intFromPtr(&raw_buf));
            if (std.posix.errno(rc) != .SUCCESS) break :blk 0;
            break :blk rc;
        } else blk: {
            const rc = std.posix.system.getgroups(@intCast(raw_buf.len), &raw_buf);
            if (rc < 0) break :blk 0;
            break :blk @intCast(rc);
        };

        for (raw_buf[0..count]) |g| {
            const g32: u32 = @intCast(g);
            var exists = false;
            for (gids.items) |ex| {
                if (ex == g32) {
                    exists = true;
                    break;
                }
            }
            if (!exists) gids.append(ctx.allocator, g32) catch return 1;
        }

        printGroupNames(ctx.stdout, &cache, gids.items) catch return 1;
        return 0;
    }

    var status: u8 = 0;
    for (args) |uname| {
        const entry = cache.lookupUserByName(uname) orelse {
            ctx.errPrint("'{s}': no such user", .{uname});
            status = 1;
            continue;
        };
        var gids: std.ArrayList(u32) = .empty;
        defer gids.deinit(ctx.allocator);
        cache.collectSupplementaryGroups(ctx.allocator, entry.name, entry.gid, &gids) catch return 1;

        if (args.len > 1) {
            ctx.stdout.print("{s} : ", .{uname}) catch return 1;
        }
        printGroupNames(ctx.stdout, &cache, gids.items) catch return 1;
    }
    return status;
}

fn printGroupNames(w: *std.Io.Writer, cache: *const passwd.IdCache, gids: []const u32) std.Io.Writer.Error!void {
    var buf: [16]u8 = undefined;
    for (gids, 0..) |g, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeAll(cache.groupName(g, &buf));
    }
    try w.writeByte('\n');
}
