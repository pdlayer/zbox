const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "chgrp",
    .summary = "change group ownership",
    .run = run,
};

const help_text =
    \\Usage: chgrp [OPTION]... GROUP FILE...
    \\Change the group of each FILE to GROUP.
    \\
    \\  -f, --silent, --quiet  suppress most error messages
    \\  -h, --no-dereference   affect symbolic links instead of referenced files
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
                        ctx.stdout.print("chgrp (zbox) {s}\n", .{build_options.version}) catch return 1;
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

    const gid: u32 = std.fmt.parseInt(u32, pos.items[0], 10) catch blk: {
        var found: ?u32 = null;
        for (cache.group_entries.items) |g| {
            if (std.mem.eql(u8, g.name, pos.items[0])) {
                found = g.gid;
                break;
            }
        }
        break :blk found orelse {
            ctx.errPrint("invalid group: '{s}'", .{pos.items[0]});
            return 1;
        };
    };

    var status: u8 = 0;
    for (pos.items[1..]) |path| {
        if (!applyChgrp(ctx, path, gid, no_deref, recursive, verbose, quiet)) status = 1;
    }
    return status;
}

fn applyChgrp(ctx: *Context, path: []const u8, gid: u32, no_deref: bool, recursive: bool, verbose: bool, quiet: bool) bool {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = buf[0..path.len :0];
    const u_unchanged: std.posix.uid_t = @bitCast(@as(i32, -1));
    const g: std.posix.gid_t = @intCast(gid);
    const flags: u32 = if (no_deref) std.posix.AT.SYMLINK_NOFOLLOW else 0;

    const rc = if (builtin.os.tag == .linux)
        std.os.linux.fchownat(ctx.cwd.handle, z, u_unchanged, g, flags)
    else
        std.posix.system.fchownat(ctx.cwd.handle, z, u_unchanged, g, flags);

    if (std.posix.errno(rc) != .SUCCESS) {
        if (!quiet) ctx.errFile(path, error.AccessDenied);
        return false;
    }
    if (verbose) ctx.stdout.print("changed group of '{s}'\n", .{path}) catch return false;

    var ok = true;
    if (recursive) {
        const st = ctx.cwd.statFile(ctx.io, path, .{ .follow_symlinks = false }) catch return ok;
        if (st.kind == .directory) {
            var dir = ctx.cwd.openDir(ctx.io, path, .{ .iterate = true }) catch return false;
            defer dir.close(ctx.io);
            var it = dir.iterate();
            while (it.next(ctx.io) catch return false) |entry| {
                const child = std.fs.path.join(ctx.allocator, &.{ path, entry.name }) catch return false;
                defer ctx.allocator.free(child);
                if (!applyChgrp(ctx, child, gid, no_deref, true, verbose, quiet)) ok = false;
            }
        }
    }
    return ok;
}
