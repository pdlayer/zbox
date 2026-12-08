const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "id",
    .summary = "print real and effective user and group IDs",
    .run = run,
};

const help_text =
    \\Usage: id [OPTION]... [USER]
    \\Print user and group information for the specified USER,
    \\or (when USER omitted) for the current user.
    \\
    \\  -g, --group    print only the effective group ID
    \\  -G, --groups   print all group IDs
    \\  -n, --name     print a name instead of a number, for -ugG
    \\  -r, --real     print the real ID instead of the effective ID, with -ugG
    \\  -u, --user     print only the effective user ID
    \\  -z, --zero     delimit entries with NUL characters, not whitespace
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'g', .long = "group" },
    .{ .short = 'G', .long = "groups" },
    .{ .short = 'n', .long = "name" },
    .{ .short = 'r', .long = "real" },
    .{ .short = 'u', .long = "user" },
    .{ .short = 'z', .long = "zero" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Mode = enum { default, user, group, groups };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode: Mode = .default;
    var print_name = false;
    var print_real = false;
    var zero = false;
    var user_arg: ?[]const u8 = null;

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
                        ctx.stdout.print("id (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'u' => {
                        if (mode != .default) {
                            ctx.errPrint("cannot print \"only\" of more than one choice", .{});
                            return 1;
                        }
                        mode = .user;
                    },
                    'g' => {
                        if (mode != .default) {
                            ctx.errPrint("cannot print \"only\" of more than one choice", .{});
                            return 1;
                        }
                        mode = .group;
                    },
                    'G' => {
                        if (mode != .default) {
                            ctx.errPrint("cannot print \"only\" of more than one choice", .{});
                            return 1;
                        }
                        mode = .groups;
                    },
                    'n' => print_name = true,
                    'r' => print_real = true,
                    'z' => zero = true,
                    else => {},
                };
            },
            .positional => |p| {
                if (user_arg != null) {
                    ctx.errPrint("extra operand '{s}'", .{p});
                    return 1;
                }
                user_arg = p;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (mode == .default and (print_name or print_real)) {
        ctx.errPrint("cannot print only names or real IDs in default format", .{});
        return 1;
    }

    var cache = passwd.IdCache.init(ctx.allocator);
    defer cache.deinit();
    cache.ensureLoaded(ctx.io);

    var uid: u32 = undefined;
    var gid: u32 = undefined;
    var gids: std.ArrayList(u32) = .empty;
    defer gids.deinit(ctx.allocator);

    if (user_arg) |uname| {
        const entry = cache.lookupUserByName(uname) orelse {
            ctx.errPrint("'{s}': no such user", .{uname});
            return 1;
        };
        uid = entry.uid;
        gid = entry.gid;
        cache.collectSupplementaryGroups(ctx.allocator, entry.name, entry.gid, &gids) catch return 1;
    } else {
        uid = if (print_real) getUid() else getEuid();
        gid = if (print_real) getGid() else getEgid();
        collectProcessGroups(ctx.allocator, gid, &gids) catch return 1;
    }

    const end_delim: u8 = if (zero) 0 else '\n';
    const sep_delim: u8 = if (zero) 0 else ' ';

    switch (mode) {
        .user => {
            var buf: [16]u8 = undefined;
            if (print_name) {
                ctx.stdout.writeAll(cache.userName(uid, &buf)) catch return 1;
            } else {
                ctx.stdout.print("{d}", .{uid}) catch return 1;
            }
            ctx.stdout.writeByte(end_delim) catch return 1;
        },
        .group => {
            var buf: [16]u8 = undefined;
            if (print_name) {
                ctx.stdout.writeAll(cache.groupName(gid, &buf)) catch return 1;
            } else {
                ctx.stdout.print("{d}", .{gid}) catch return 1;
            }
            ctx.stdout.writeByte(end_delim) catch return 1;
        },
        .groups => {
            var buf: [16]u8 = undefined;
            for (gids.items, 0..) |g, i| {
                if (i > 0) ctx.stdout.writeByte(sep_delim) catch return 1;
                if (print_name) {
                    ctx.stdout.writeAll(cache.groupName(g, &buf)) catch return 1;
                } else {
                    ctx.stdout.print("{d}", .{g}) catch return 1;
                }
            }
            ctx.stdout.writeByte(end_delim) catch return 1;
        },
        .default => {
            ctx.stdout.print("uid={d}", .{uid}) catch return 1;
            if (cache.userNameExact(uid)) |u| {
                ctx.stdout.print("({s})", .{u}) catch return 1;
            }
            ctx.stdout.print(" gid={d}", .{gid}) catch return 1;
            if (cache.groupNameExact(gid)) |g| {
                ctx.stdout.print("({s})", .{g}) catch return 1;
            }
            if (gids.items.len > 0) {
                ctx.stdout.writeAll(" groups=") catch return 1;
                for (gids.items, 0..) |g, i| {
                    if (i > 0) ctx.stdout.writeByte(',') catch return 1;
                    ctx.stdout.print("{d}", .{g}) catch return 1;
                    if (cache.groupNameExact(g)) |gn| {
                        ctx.stdout.print("({s})", .{gn}) catch return 1;
                    }
                }
            }
            ctx.stdout.writeByte(end_delim) catch return 1;
        },
    }

    return 0;
}

fn getUid() u32 {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getuid()) else @intCast(std.posix.system.getuid());
}

fn getEuid() u32 {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.geteuid()) else @intCast(std.posix.system.geteuid());
}

fn getGid() u32 {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getgid()) else @intCast(std.posix.system.getgid());
}

fn getEgid() u32 {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getegid()) else @intCast(std.posix.system.getegid());
}

fn collectProcessGroups(allocator: std.mem.Allocator, primary_gid: u32, out: *std.ArrayList(u32)) !void {
    try out.append(allocator, primary_gid);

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
        const gid_u32: u32 = @intCast(g);
        var exists = false;
        for (out.items) |existing| {
            if (existing == gid_u32) {
                exists = true;
                break;
            }
        }
        if (!exists) try out.append(allocator, gid_u32);
    }
}

test "id -u prints numeric uid" {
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
        .prog_name = "id",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-u"}));
    const trimmed = std.mem.trimEnd(u8, out_w.written(), "\n");
    _ = try std.fmt.parseInt(u32, trimmed, 10);
}
