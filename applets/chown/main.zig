const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "chown",
    .summary = "change file owner and group",
    .run = run,
};

const help_text =
    \\Usage: chown [OPTION]... [OWNER][:[GROUP]] FILE...
    \\Change the owner and/or group of each FILE to OWNER and/or GROUP.
    \\
    \\  -f, --silent, --quiet  suppress most error messages
    \\  -h, --no-dereference   affect symbolic links instead of any referenced file
    \\  -R, --recursive        operate on files and directories recursively
    \\  -v, --verbose          output a diagnostic for every file processed
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "silent" },
    .{ .long = "quiet" },
    .{ .short = 'h', .long = "no-dereference" },
    .{ .short = 'R', .long = "recursive" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var quiet = false;
    var no_deref = false;
    var recursive = false;
    var verbose = false;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("chown (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "quiet")) {
                        quiet = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => quiet = true,
                    'h' => no_deref = true,
                    'R' => recursive = true,
                    'v' => verbose = true,
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (pos.items.len < 2) {
        if (!quiet) ctx.errPrint("missing operand", .{});
        return 1;
    }

    var cache = passwd.IdCache.init(ctx.allocator);
    defer cache.deinit();
    cache.ensureLoaded(ctx.io);

    const parsed = parseOwnerGroup(&cache, pos.items[0]) orelse {
        ctx.errPrint("invalid spec: '{s}'", .{pos.items[0]});
        return 1;
    };

    var status: u8 = 0;
    for (pos.items[1..]) |path| {
        if (!applyChown(ctx, path, parsed.uid, parsed.gid, no_deref, recursive, verbose, quiet)) {
            status = 1;
        }
    }
    return status;
}

fn parseOwnerGroup(cache: *const passwd.IdCache, spec: []const u8) ?struct { uid: ?u32, gid: ?u32 } {
    if (spec.len == 0) return null;
    const colon = std.mem.indexOfScalar(u8, spec, ':');
    const user_part = if (colon) |c| spec[0..c] else spec;
    const group_part: ?[]const u8 = if (colon) |c| spec[c + 1 ..] else null;

    var uid: ?u32 = null;
    var gid: ?u32 = null;

    if (user_part.len > 0) {
        if (std.fmt.parseInt(u32, user_part, 10)) |n| {
            uid = n;
        } else |_| {
            const entry = cache.lookupUserByName(user_part) orelse return null;
            uid = entry.uid;
            if (colon != null and group_part.?.len == 0) {
                gid = entry.gid;
            }
        }
    }

    if (group_part) |gp| {
        if (gp.len > 0) {
            if (std.fmt.parseInt(u32, gp, 10)) |n| {
                gid = n;
            } else |_| {
                var found: ?u32 = null;
                for (cache.group_entries.items) |g| {
                    if (std.mem.eql(u8, g.name, gp)) {
                        found = g.gid;
                        break;
                    }
                }
                gid = found orelse return null;
            }
        }
    }

    return .{ .uid = uid, .gid = gid };
}

fn applyChown(
    ctx: *Context,
    path: []const u8,
    uid: ?u32,
    gid: ?u32,
    no_deref: bool,
    recursive: bool,
    verbose: bool,
    quiet: bool,
) bool {
    chownAt(ctx.cwd.handle, path, uid, gid, no_deref) catch |err| {
        if (!quiet) ctx.errFile(path, err);
        return false;
    };
    if (verbose) {
        ctx.stdout.print("changed ownership of '{s}'\n", .{path}) catch return false;
    }

    var ok = true;
    if (recursive) {
        const st = ctx.cwd.statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return ok;
        if (st.kind == .directory) {
            var dir = ctx.cwd.openDir(ctx.io, path, .{ .iterate = true }) catch |err| {
                if (!quiet) ctx.errFile(path, err);
                return false;
            };
            defer dir.close(ctx.io);

            var it = dir.iterate();
            while (it.next(ctx.io) catch |err| {
                if (!quiet) ctx.errFile(path, err);
                return false;
            }) |entry| {
                const child = std.fs.path.join(ctx.allocator, &.{ path, entry.name }) catch return false;
                defer ctx.allocator.free(child);
                if (!applyChown(ctx, child, uid, gid, no_deref, true, verbose, quiet)) ok = false;
            }
        }
    }
    return ok;
}

fn chownAt(dir_fd: std.posix.fd_t, path: []const u8, uid: ?u32, gid: ?u32, no_deref: bool) !void {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    const u: std.posix.uid_t = if (uid) |v| @intCast(v) else @bitCast(@as(i32, -1));
    const g: std.posix.gid_t = if (gid) |v| @intCast(v) else @bitCast(@as(i32, -1));
    const flags: u32 = if (no_deref) std.posix.AT.SYMLINK_NOFOLLOW else 0;

    while (true) {
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.fchownat(dir_fd, path_z, u, g, flags)
        else
            std.posix.system.fchownat(dir_fd, path_z, u, g, flags);

        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NOTDIR => return error.NotDir,
            else => return error.InputOutput,
        }
    }
}

test "parseOwnerGroup handles numeric uid:gid specs" {
    var cache = passwd.IdCache.init(std.testing.allocator);
    defer cache.deinit();

    const p1 = parseOwnerGroup(&cache, "1000:100").?;
    try std.testing.expectEqual(@as(?u32, 1000), p1.uid);
    try std.testing.expectEqual(@as(?u32, 100), p1.gid);

    const p2 = parseOwnerGroup(&cache, ":200").?;
    try std.testing.expectEqual(@as(?u32, null), p2.uid);
    try std.testing.expectEqual(@as(?u32, 200), p2.gid);
}
