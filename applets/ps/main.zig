const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "ps",
    .summary = "report a snapshot of the current processes",
    .run = run,
};

const help_text =
    \\Usage: ps [OPTION]...
    \\Report a snapshot of current processes (reads /proc).
    \\
    \\  -e, -A     select all processes
    \\  -f         full-format listing
    \\  -a, -x     select processes (accepted for compatibility)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'e' },
    .{ .short = 'A' },
    .{ .short = 'f' },
    .{ .short = 'a' },
    .{ .short = 'x' },
    .{ .short = 'u' },
    .{ .long = "help" },
    .{ .long = "version" },
};

const ProcRow = struct {
    pid: u32,
    ppid: u32,
    uid: u32,
    state: u8,
    cmd: []u8,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var all_procs = false;
    var full_fmt = false;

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
                        ctx.stdout.print("ps (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'e', 'A', 'a', 'x' => all_procs = true,
                    'f', 'u' => full_fmt = true,
                    else => {},
                };
            },
            .positional => |p| {
                // Support BSD-style options without leading '-' like `ps aux`.
                for (p) |ch| switch (ch) {
                    'a', 'x', 'e' => all_procs = true,
                    'u', 'f' => full_fmt = true,
                    else => {},
                };
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (builtin.os.tag != .linux) {
        ctx.errPrint("/proc is required", .{});
        return 1;
    }

    const my_uid: u32 = @intCast(std.os.linux.getuid());
    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();
    if (full_fmt) id_cache.ensureLoaded(ctx.io);

    var proc_dir = std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true }) catch |err| {
        ctx.errFile("/proc", err);
        return 1;
    };
    defer proc_dir.close(ctx.io);

    var rows: std.ArrayList(ProcRow) = .empty;
    defer {
        for (rows.items) |r| ctx.allocator.free(r.cmd);
        rows.deinit(ctx.allocator);
    }

    var it = proc_dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        const row = readProc(ctx.allocator, ctx.io, pid) orelse continue;
        if (!all_procs and row.uid != my_uid) {
            ctx.allocator.free(row.cmd);
            continue;
        }
        rows.append(ctx.allocator, row) catch {
            ctx.allocator.free(row.cmd);
            return 1;
        };
    }

    std.mem.sort(ProcRow, rows.items, {}, struct {
        fn lt(_: void, a: ProcRow, b: ProcRow) bool {
            return a.pid < b.pid;
        }
    }.lt);

    if (full_fmt) {
        ctx.stdout.writeAll("UID        PID  PPID S CMD\n") catch return 1;
        var ubuf: [16]u8 = undefined;
        for (rows.items) |r| {
            const uname = id_cache.userName(r.uid, &ubuf);
            ctx.stdout.print("{s:<9} {d:>5} {d:>5} {c} {s}\n", .{ uname, r.pid, r.ppid, r.state, r.cmd }) catch return 1;
        }
    } else {
        ctx.stdout.writeAll("  PID S CMD\n") catch return 1;
        for (rows.items) |r| {
            ctx.stdout.print("{d:>5} {c} {s}\n", .{ r.pid, r.state, r.cmd }) catch return 1;
        }
    }
    return 0;
}

fn readProc(allocator: std.mem.Allocator, io: std.Io, pid: u32) ?ProcRow {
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
    const comm = s[lparen + 1 .. rparen];

    var fields = std.mem.tokenizeScalar(u8, s[rparen + 2 ..], ' ');
    const state_s = fields.next() orelse return null;
    const ppid_s = fields.next() orelse return null;
    const state: u8 = if (state_s.len > 0) state_s[0] else '?';
    const ppid = std.fmt.parseInt(u32, ppid_s, 10) catch 0;

    // Read UID from /proc/<pid>/status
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
                    if (tok.next()) |u_s| uid = std.fmt.parseInt(u32, u_s, 10) catch 0;
                    break;
                }
            }
        } else |_| {}
    } else |_| {}

    // Read cmdline (fallback to [comm])
    const cmd_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return null;
    var cmd_owned: ?[]u8 = null;
    if (std.Io.Dir.openFileAbsolute(io, cmd_path, .{})) |cf| {
        defer cf.close(io);
        var cfr = cf.readerStreaming(io, &rbuf);
        var caw: std.Io.Writer.Allocating = .init(allocator);
        defer caw.deinit();
        if (cfr.interface.streamRemaining(&caw.writer)) |_| {
            const raw = std.mem.trimEnd(u8, caw.written(), "\x00");
            if (raw.len > 0) {
                const dup = allocator.dupe(u8, raw) catch return null;
                for (dup) |*ch| if (ch.* == 0) {
                    ch.* = ' ';
                };
                cmd_owned = dup;
            }
        } else |_| {}
    } else |_| {}

    const final_cmd = cmd_owned orelse (std.fmt.allocPrint(allocator, "[{s}]", .{comm}) catch return null);
    return .{
        .pid = pid,
        .ppid = ppid,
        .uid = uid,
        .state = state,
        .cmd = final_cmd,
    };
}
