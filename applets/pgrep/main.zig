const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const regex = @import("../../regex.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "pgrep",
    .summary = "look up processes based on name and other attributes",
    .run = runPgrep,
};

pub const pkill_applet: Applet = .{
    .name = "pkill",
    .summary = "signal processes based on name and other attributes",
    .run = runPkill,
};

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "full" },
    .{ .short = 'x', .long = "exact" },
    .{ .short = 'i', .long = "ignore-case" },
    .{ .short = 'v', .long = "inverse" },
    .{ .short = 'l', .long = "list-name" },
    .{ .short = 'a', .long = "list-full" },
    .{ .short = 'c', .long = "count" },
    .{ .short = 'n', .long = "newest" },
    .{ .short = 'o', .long = "oldest" },
    .{ .short = 'u', .long = "euid", .has_arg = .required },
    .{ .short = 'P', .long = "parent", .has_arg = .required },
    .{ .short = 'd', .long = "delimiter", .has_arg = .required },
    .{ .short = 's', .long = "signal", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const ProcInfo = struct {
    pid: u32,
    ppid: u32,
    uid: u32,
    comm: []u8,
    cmdline: []u8,
};

fn runPgrep(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, false);
}

fn runPkill(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true);
}

fn runCommon(ctx: *Context, args: []const []const u8, is_pkill: bool) u8 {
    var full = false;
    var exact = false;
    var ignore_case = false;
    var inverse = false;
    var list_name = false;
    var list_full = false;
    var count_only = false;
    var newest = false;
    var oldest = false;
    var filter_uid: ?u32 = null;
    var filter_ppid: ?u32 = null;
    var delim: []const u8 = "\n";
    var sig: i32 = @intCast(@backingInt(std.posix.SIG.TERM));

    // Support leading -SIGNAL for pkill (e.g. pkill -9 foo, pkill -TERM foo).
    var norm_args: std.ArrayList([]const u8) = .empty;
    defer norm_args.deinit(ctx.allocator);
    var arg_i: usize = 0;
    if (is_pkill and args.len > 0 and args[0].len > 1 and args[0][0] == '-' and args[0][1] != '-') {
        if (parseSignal(args[0][1..])) |s| {
            sig = s;
            arg_i = 1;
        }
    }
    while (arg_i < args.len) : (arg_i += 1) {
        norm_args.append(ctx.allocator, args[arg_i]) catch return 2;
    }

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();

    var parser = args_mod.Parser.init(&options, norm_args.items, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print(
                            "Usage: {s} [OPTION]... [PATTERN]\n  -f  match full command line\n  -x  exact match\n  -i  case-insensitive\n  -v  invert match\n  -l  list PID and process name\n  -c  count matching processes\n  -n  newest process only\n  -o  oldest process only\n  -u  match effective UID/user\n  -P  match parent PID\n",
                            .{ctx.prog_name},
                        ) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => full = true,
                    'x' => exact = true,
                    'i' => ignore_case = true,
                    'v' => inverse = true,
                    'l' => list_name = true,
                    'a' => list_full = true,
                    'c' => count_only = true,
                    'n' => newest = true,
                    'o' => oldest = true,
                    'd' => delim = m.value.?,
                    'u' => {
                        if (std.fmt.parseInt(u32, m.value.?, 10)) |u| {
                            filter_uid = u;
                        } else |_| {
                            id_cache.ensureLoaded(ctx.io);
                            filter_uid = if (id_cache.lookupUserByName(m.value.?)) |ue| ue.uid else {
                                ctx.errPrint("invalid user name: {s}", .{m.value.?});
                                return 2;
                            };
                        }
                    },
                    'P' => filter_ppid = std.fmt.parseInt(u32, m.value.?, 10) catch {
                        ctx.errPrint("invalid parent PID: {s}", .{m.value.?});
                        return 2;
                    },
                    's' => sig = parseSignal(m.value.?) orelse {
                        ctx.errPrint("invalid signal: {s}", .{m.value.?});
                        return 2;
                    },
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 2,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 2;
            },
        }
    }

    if (builtin.os.tag != .linux) {
        ctx.errPrint("/proc is required", .{});
        return 2;
    }

    if (pos.items.len == 0 and filter_uid == null and filter_ppid == null) {
        ctx.errPrint("no matching criteria specified", .{});
        return 2;
    }
    if (pos.items.len > 1) {
        ctx.errPrint("only one pattern can be provided", .{});
        return 2;
    }

    var compiled: ?regex.Regex = null;
    defer if (compiled) |*c| c.deinit(ctx.allocator);
    if (pos.items.len == 1) {
        const pat = if (exact)
            std.fmt.allocPrint(ctx.allocator, "^({s})$", .{pos.items[0]}) catch return 2
        else
            ctx.allocator.dupe(u8, pos.items[0]) catch return 2;
        defer ctx.allocator.free(pat);
        compiled = regex.Regex.compile(ctx.allocator, pat, .{
            .extended = true,
            .ignore_case = ignore_case,
        }) catch {
            ctx.errPrint("invalid regular expression", .{});
            return 2;
        };
    }

    const my_pid: u32 = @intCast(std.os.linux.getpid());
    var proc_dir = std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true }) catch |err| {
        ctx.errFile("/proc", err);
        return 2;
    };
    defer proc_dir.close(ctx.io);

    var matches: std.ArrayList(ProcInfo) = .empty;
    defer {
        for (matches.items) |m| {
            ctx.allocator.free(m.comm);
            ctx.allocator.free(m.cmdline);
        }
        matches.deinit(ctx.allocator);
    }

    var it = proc_dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (pid == my_pid) continue;
        const info = readProcInfo(ctx.allocator, ctx.io, pid) orelse continue;
        errdefer {
            ctx.allocator.free(info.comm);
            ctx.allocator.free(info.cmdline);
        }

        var ok = true;
        if (filter_uid) |u| if (info.uid != u) {
            ok = false;
        };
        if (filter_ppid) |pp| if (info.ppid != pp) {
            ok = false;
        };
        if (ok) {
            if (compiled) |*re| {
                const hay = if (full and info.cmdline.len > 0) info.cmdline else info.comm;
                ok = re.isMatch(ctx.allocator, hay) catch false;
            }
        }
        if (inverse) ok = !ok;

        if (ok) {
            matches.append(ctx.allocator, info) catch return 2;
        } else {
            ctx.allocator.free(info.comm);
            ctx.allocator.free(info.cmdline);
        }
    }

    std.mem.sort(ProcInfo, matches.items, {}, struct {
        fn lt(_: void, a: ProcInfo, b: ProcInfo) bool {
            return a.pid < b.pid;
        }
    }.lt);

    const selected: []const ProcInfo = if (matches.items.len == 0)
        &.{}
    else if (newest)
        matches.items[matches.items.len - 1 ..]
    else if (oldest)
        matches.items[0..1]
    else
        matches.items;

    if (is_pkill) {
        if (selected.len == 0) return 1;
        var signaled: usize = 0;
        for (selected) |m| {
            const rc = std.os.linux.kill(@intCast(m.pid), @fromBackingInt(@intCast(@as(u32, @intCast(sig)))));
            if (rc == 0) signaled += 1;
        }
        return if (signaled > 0) 0 else 1;
    }

    if (count_only) {
        ctx.stdout.print("{d}\n", .{selected.len}) catch return 1;
        return if (selected.len > 0) 0 else 1;
    }

    for (selected, 0..) |m, idx| {
        if (idx > 0) ctx.stdout.writeAll(delim) catch return 1;
        if (list_full) {
            const label = if (m.cmdline.len > 0) m.cmdline else m.comm;
            ctx.stdout.print("{d} {s}", .{ m.pid, label }) catch return 1;
        } else if (list_name) {
            ctx.stdout.print("{d} {s}", .{ m.pid, m.comm }) catch return 1;
        } else {
            ctx.stdout.print("{d}", .{m.pid}) catch return 1;
        }
    }
    if (selected.len > 0) ctx.stdout.writeByte('\n') catch return 1;
    return if (selected.len > 0) 0 else 1;
}

pub fn readProcInfo(allocator: std.mem.Allocator, io: std.Io, pid: u32) ?ProcInfo {
    var path_buf: [64]u8 = undefined;
    const stat_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    var stat_f = std.Io.Dir.openFileAbsolute(io, stat_path, .{}) catch return null;
    defer stat_f.close(io);

    var rbuf: [1024]u8 = undefined;
    var fr = stat_f.readerStreaming(io, &rbuf);
    var stat_aw: std.Io.Writer.Allocating = .init(allocator);
    defer stat_aw.deinit();
    _ = fr.interface.streamRemaining(&stat_aw.writer) catch return null;

    const s = stat_aw.written();
    const lparen = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    const rparen = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    if (rparen + 2 >= s.len) return null;
    const comm = allocator.dupe(u8, s[lparen + 1 .. rparen]) catch return null;
    errdefer allocator.free(comm);

    var fields = std.mem.tokenizeScalar(u8, s[rparen + 2 ..], ' ');
    _ = fields.next(); // state
    const ppid_s = fields.next() orelse "0";
    const ppid = std.fmt.parseInt(u32, ppid_s, 10) catch 0;

    var uid: u32 = 0;
    const status_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/status", .{pid}) catch return null;
    if (std.Io.Dir.openFileAbsolute(io, status_path, .{})) |sf| {
        defer sf.close(io);
        var sfr = sf.readerStreaming(io, &rbuf);
        var saw: std.Io.Writer.Allocating = .init(allocator);
        defer saw.deinit();
        if (sfr.interface.streamRemaining(&saw.writer)) |_| {
            var lines = std.mem.splitScalar(u8, saw.written(), '\n');
            while (lines.next()) |line| {
                if (std.mem.startsWith(u8, line, "Uid:")) {
                    var tok = std.mem.tokenizeAny(u8, line[4..], " \t");
                    _ = tok.next(); // real
                    if (tok.next()) |euid_s| uid = std.fmt.parseInt(u32, euid_s, 10) catch 0;
                    break;
                }
            }
        } else |_| {}
    } else |_| {}

    var cmdline: []u8 = allocator.dupe(u8, "") catch return null;
    const cmd_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return null;
    if (std.Io.Dir.openFileAbsolute(io, cmd_path, .{})) |cf| {
        defer cf.close(io);
        var cfr = cf.readerStreaming(io, &rbuf);
        var caw: std.Io.Writer.Allocating = .init(allocator);
        defer caw.deinit();
        if (cfr.interface.streamRemaining(&caw.writer)) |_| {
            const raw = std.mem.trimEnd(u8, caw.written(), "\x00");
            if (raw.len > 0) {
                allocator.free(cmdline);
                cmdline = allocator.dupe(u8, raw) catch return null;
                for (cmdline) |*ch| if (ch.* == 0) {
                    ch.* = ' ';
                };
            }
        } else |_| {}
    } else |_| {}

    return .{ .pid = pid, .ppid = ppid, .uid = uid, .comm = comm, .cmdline = cmdline };
}

pub fn parseSignal(raw: []const u8) ?i32 {
    if (std.fmt.parseInt(i32, raw, 10)) |n| return n else |_| {}
    const name = if (std.mem.startsWith(u8, raw, "SIG") or std.mem.startsWith(u8, raw, "sig")) raw[3..] else raw;
    const table = [_]struct { []const u8, std.posix.SIG }{
        .{ "HUP", .HUP },   .{ "INT", .INT },   .{ "QUIT", .QUIT },
        .{ "ILL", .ILL },   .{ "ABRT", .ABRT }, .{ "KILL", .KILL },
        .{ "USR1", .USR1 }, .{ "USR2", .USR2 }, .{ "PIPE", .PIPE },
        .{ "ALRM", .ALRM }, .{ "TERM", .TERM }, .{ "CONT", .CONT },
        .{ "STOP", .STOP }, .{ "TSTP", .TSTP },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry[0])) return @intCast(@backingInt(entry[1]));
    }
    return null;
}
