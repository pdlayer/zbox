const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "renice",
    .summary = "alter priority of running processes",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("usage: renice [-n] priority [-p|-g|-u] who...", .{});
        return 1;
    }
    if (std.mem.eql(u8, args[0], "--help")) {
        ctx.stdout.writeAll("Usage: renice [-n] PRIORITY [-p|-g|-u] ID...\n") catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, args[0], "--version")) {
        ctx.stdout.print("renice (zbox) {s}\n", .{build_options.version}) catch return 1;
        return 0;
    }

    if (builtin.os.tag != .linux) {
        ctx.errPrint("renice requires Linux", .{});
        return 1;
    }

    var idx: usize = 0;
    var relative = false;
    if (std.mem.eql(u8, args[0], "-n")) {
        relative = true;
        idx = 1;
    }
    if (idx >= args.len) {
        ctx.errPrint("missing priority", .{});
        return 1;
    }
    const prio = std.fmt.parseInt(i32, args[idx], 10) catch {
        ctx.errPrint("invalid priority: '{s}'", .{args[idx]});
        return 1;
    };
    idx += 1;

    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();

    var which: u32 = 0; // PRIO_PROCESS = 0, PRIO_PGRP = 1, PRIO_USER = 2
    var status: u8 = 0;
    var processed: usize = 0;

    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "-p")) {
            which = 0;
            continue;
        }
        if (std.mem.eql(u8, arg, "-g")) {
            which = 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "-u")) {
            which = 2;
            continue;
        }
        const who: u32 = if (which == 2) blk: {
            if (std.fmt.parseInt(u32, arg, 10)) |u| break :blk u else |_| {}
            id_cache.ensureLoaded(ctx.io);
            break :blk if (id_cache.lookupUserByName(arg)) |ue| ue.uid else {
                ctx.errPrint("unknown user: {s}", .{arg});
                status = 1;
                continue;
            };
        } else std.fmt.parseInt(u32, arg, 10) catch {
            ctx.errPrint("invalid id: '{s}'", .{arg});
            status = 1;
            continue;
        };

        var new_prio = prio;
        if (relative) {
            const cur_rc = std.os.linux.syscall2(.getpriority, which, who);
            const signed_cur: isize = @bitCast(cur_rc);
            if (signed_cur >= 0) {
                const cur_nice: i32 = 20 - @as(i32, @intCast(signed_cur));
                new_prio = cur_nice + prio;
            }
        }
        new_prio = std.math.clamp(new_prio, -20, 19);
        const rc = std.os.linux.syscall3(.setpriority, which, who, @bitCast(@as(isize, new_prio)));
        if (@as(isize, @bitCast(rc)) < 0) {
            ctx.errPrint("failed to set priority for {d}", .{who});
            status = 1;
        }
        processed += 1;
    }

    if (processed == 0 and status == 0) {
        ctx.errPrint("missing target ID", .{});
        return 1;
    }
    return status;
}
