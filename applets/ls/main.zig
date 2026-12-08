const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "ls",
    .summary = "list directory contents",
    .run = run,
};

pub const dir_applet: Applet = .{
    .name = "dir",
    .summary = "list directory contents",
    .run = run,
};

pub const vdir_applet: Applet = .{
    .name = "vdir",
    .summary = "list directory contents in long format",
    .run = runVdir,
};

const help_text =
    \\Usage: ls [OPTION]... [FILE]...
    \\List information about the FILEs (the current directory by default).
    \\
    \\  -a, --all                  do not ignore entries starting with .
    \\  -A, --almost-all           do not list implied . and ..
    \\  -d, --directory            list directories themselves, not their contents
    \\  -F, --classify             append indicator (one of */=>@|) to entries
    \\  -h, --human-readable       with -l, print sizes like 1K 234M 2G
    \\  -l                         use a long listing format
    \\  -r, --reverse              reverse order while sorting
    \\  -R, --recursive            list subdirectories recursively
    \\  -S                         sort by file size, largest first
    \\  -t                         sort by time, newest first
    \\  -1                         list one file per line
    \\      --color[=WHEN]         colorize output; WHEN can be 'always', 'auto', or 'never'
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "all" },
    .{ .short = 'A', .long = "almost-all" },
    .{ .short = 'd', .long = "directory" },
    .{ .short = 'F', .long = "classify" },
    .{ .short = 'h', .long = "human-readable" },
    .{ .short = 'l' },
    .{ .short = 'r', .long = "reverse" },
    .{ .short = 'R', .long = "recursive" },
    .{ .short = 'S' },
    .{ .short = 't' },
    .{ .short = '1' },
    .{ .long = "color", .has_arg = .optional },
    .{ .long = "help" },
    .{ .long = "version" },
};

const ColorMode = enum { auto, always, never };
const SortBy = enum { name, mtime, size };

const Flags = struct {
    all: bool = false,
    almost_all: bool = false,
    directory: bool = false,
    classify: bool = false,
    human_readable: bool = false,
    long_format: bool = false,
    one_per_line: bool = false,
    reverse: bool = false,
    recursive: bool = false,
    sort_by: SortBy = .name,
    color: ColorMode = .auto,

    fn useColor(self: Flags, ctx: *const Context) bool {
        return switch (self.color) {
            .always => true,
            .never => false,
            .auto => ctx.stdout_is_tty,
        };
    }
};

const Entry = struct {
    name: []const u8,
    link_target: ?[]const u8 = null,
    mode: u32 = 0,
    nlink: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    size: u64 = 0,
    blocks: u64 = 0,
    mtime_sec: i64 = 0,
    has_stat: bool = false,

    fn isDir(self: Entry) bool {
        return (self.mode & std.posix.S.IFMT) == std.posix.S.IFDIR;
    }

    fn isSymlink(self: Entry) bool {
        return (self.mode & std.posix.S.IFMT) == std.posix.S.IFLNK;
    }

    fn isExec(self: Entry) bool {
        return (self.mode & std.posix.S.IFMT) == std.posix.S.IFREG and (self.mode & 0o111) != 0;
    }

    fn classifyChar(self: Entry) ?u8 {
        return switch (self.mode & std.posix.S.IFMT) {
            std.posix.S.IFDIR => '/',
            std.posix.S.IFLNK => '@',
            std.posix.S.IFIFO => '|',
            std.posix.S.IFSOCK => '=',
            std.posix.S.IFREG => if ((self.mode & 0o111) != 0) '*' else null,
            else => null,
        };
    }

    fn colorSeq(self: Entry) ?[]const u8 {
        return switch (self.mode & std.posix.S.IFMT) {
            std.posix.S.IFDIR => "\x1b[1;34m",
            std.posix.S.IFLNK => "\x1b[1;36m",
            std.posix.S.IFIFO => "\x1b[33m",
            std.posix.S.IFSOCK => "\x1b[1;35m",
            std.posix.S.IFBLK, std.posix.S.IFCHR => "\x1b[1;33m",
            std.posix.S.IFREG => if ((self.mode & 0o111) != 0) "\x1b[1;32m" else null,
            else => null,
        };
    }
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    return runWithFlags(ctx, args, .{});
}

pub fn runVdir(ctx: *Context, args: []const []const u8) u8 {
    return runWithFlags(ctx, args, .{ .long_format = true });
}

fn runWithFlags(ctx: *Context, args: []const []const u8, initial_flags: Flags) u8 {
    var flags: Flags = initial_flags;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(ctx.allocator);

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
                        ctx.stdout.print("ls (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "color")) {
                        const when = m.value orelse "always";
                        if (std.mem.eql(u8, when, "always") or std.mem.eql(u8, when, "yes") or std.mem.eql(u8, when, "force")) {
                            flags.color = .always;
                        } else if (std.mem.eql(u8, when, "auto") or std.mem.eql(u8, when, "tty")) {
                            flags.color = .auto;
                        } else if (std.mem.eql(u8, when, "never") or std.mem.eql(u8, when, "no") or std.mem.eql(u8, when, "none")) {
                            flags.color = .never;
                        } else {
                            ctx.errPrint("invalid argument '{s}' for '--color'", .{when});
                            return 1;
                        }
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => flags.all = true,
                    'A' => flags.almost_all = true,
                    'd' => flags.directory = true,
                    'F' => flags.classify = true,
                    'h' => flags.human_readable = true,
                    'l' => {
                        flags.long_format = true;
                        flags.one_per_line = false;
                    },
                    '1' => {
                        flags.one_per_line = true;
                        flags.long_format = false;
                    },
                    'r' => flags.reverse = true,
                    'R' => flags.recursive = true,
                    'S' => flags.sort_by = .size,
                    't' => flags.sort_by = .mtime,
                    else => {},
                };
            },
            .positional => |p| paths.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (paths.items.len == 0) {
        paths.append(ctx.allocator, ".") catch return 1;
    }

    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();
    if (flags.long_format) {
        id_cache.ensureLoaded(ctx.io);
    }

    const now_sec: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s));

    var file_entries: std.ArrayList(Entry) = .empty;
    defer file_entries.deinit(ctx.allocator);
    var dir_paths: std.ArrayList([]const u8) = .empty;
    defer dir_paths.deinit(ctx.allocator);

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();

    var status: u8 = 0;
    for (paths.items) |path| {
        const entry = statEntry(ctx, arena.allocator(), ctx.cwd, path, flags.long_format or flags.classify or flags.useColor(ctx)) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };

        if (!flags.directory and entry.isDir()) {
            dir_paths.append(ctx.allocator, path) catch return 1;
        } else {
            file_entries.append(ctx.allocator, entry) catch return 1;
        }
    }

    if (file_entries.items.len > 0) {
        sortEntries(file_entries.items, flags);
        printEntries(ctx, file_entries.items, flags, &id_cache, now_sec, false) catch return 1;
    }

    const show_dir_headers = flags.recursive or paths.items.len > 1;
    var printed_section = file_entries.items.len > 0;

    for (dir_paths.items) |dir_path| {
        if (listDir(ctx, dir_path, flags, &id_cache, now_sec, show_dir_headers, &printed_section)) |ok| {
            if (!ok) status = 1;
        } else |_| {
            return 1;
        }
    }

    return status;
}

fn listDir(
    ctx: *Context,
    dir_path: []const u8,
    flags: Flags,
    id_cache: *const passwd.IdCache,
    now_sec: i64,
    show_header: bool,
    printed_section: *bool,
) !bool {
    var dir = ctx.cwd.openDir(ctx.io, dir_path, .{ .iterate = true }) catch |err| {
        ctx.errFile(dir_path, err);
        return false;
    };
    defer dir.close(ctx.io);

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var entries: std.ArrayList(Entry) = .empty;
    const need_stat = flags.long_format or flags.classify or flags.useColor(ctx) or
        flags.sort_by != .name or flags.recursive;

    if (flags.all) {
        for ([_][]const u8{ ".", ".." }) |dot| {
            const e = if (need_stat)
                statEntry(ctx, alloc, dir, dot, flags.long_format) catch Entry{ .name = dot }
            else
                Entry{ .name = dot };
            try entries.append(alloc, e);
        }
    }

    var it = dir.iterate();
    while (it.next(ctx.io) catch |err| {
        ctx.errFile(dir_path, err);
        return false;
    }) |dirent| {
        const is_hidden = dirent.name.len > 0 and dirent.name[0] == '.';
        if (is_hidden and !flags.all and !flags.almost_all) continue;

        const name_copy = try alloc.dupe(u8, dirent.name);
        const e = if (need_stat)
            statEntry(ctx, alloc, dir, name_copy, flags.long_format) catch Entry{ .name = name_copy }
        else
            Entry{ .name = name_copy };
        try entries.append(alloc, e);
    }

    sortEntries(entries.items, flags);

    if (printed_section.*) {
        try ctx.stdout.writeByte('\n');
    }
    printed_section.* = true;

    if (show_header) {
        try ctx.stdout.print("{s}:\n", .{dir_path});
    }

    try printEntries(ctx, entries.items, flags, id_cache, now_sec, flags.long_format);

    var ok = true;
    if (flags.recursive) {
        for (entries.items) |e| {
            if (!e.isDir()) continue;
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            const child_path = if (std.mem.eql(u8, dir_path, "/"))
                try std.fmt.allocPrint(alloc, "/{s}", .{e.name})
            else
                try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, e.name });

            const child_ok = try listDir(ctx, child_path, flags, id_cache, now_sec, true, printed_section);
            if (!child_ok) ok = false;
        }
    }

    return ok;
}

const FileMeta = struct {
    mode: u32,
    nlink: u64,
    uid: u32,
    gid: u32,
    size: u64,
    blocks: u64,
    mtime_sec: i64,
};

fn statAtNoFollow(dir_fd: std.posix.fd_t, path: []const u8) !FileMeta {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        while (true) {
            const rc = linux.statx(dir_fd, path_z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &stx);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return .{
                    .mode = @intCast(stx.mode),
                    .nlink = @intCast(stx.nlink),
                    .uid = @intCast(stx.uid),
                    .gid = @intCast(stx.gid),
                    .size = stx.size,
                    .blocks = stx.blocks,
                    .mtime_sec = @intCast(stx.mtime.sec),
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .PERM => return error.PermissionDenied,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                .LOOP => return error.SymLinkLoop,
                .NOMEM => return error.OutOfMemory,
                else => return error.InputOutput,
            }
        }
    } else {
        const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
        var st: std.posix.Stat = undefined;
        while (true) {
            switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, std.posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => {
                    const mtime_ts = st.mtime();
                    return .{
                        .mode = @intCast(st.mode),
                        .nlink = @intCast(st.nlink),
                        .uid = @intCast(st.uid),
                        .gid = @intCast(st.gid),
                        .size = if (st.size >= 0) @intCast(st.size) else 0,
                        .blocks = if (st.blocks >= 0) @intCast(st.blocks) else 0,
                        .mtime_sec = @intCast(mtime_ts.sec),
                    };
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .PERM => return error.PermissionDenied,
                .NOTDIR => return error.NotDir,
                .NAMETOOLONG => return error.NameTooLong,
                .LOOP => return error.SymLinkLoop,
                .NOMEM => return error.OutOfMemory,
                else => return error.InputOutput,
            }
        }
    }
}

fn statEntry(
    ctx: *Context,
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    name: []const u8,
    read_link: bool,
) !Entry {
    const meta = try statAtNoFollow(dir.handle, name);

    var target: ?[]const u8 = null;
    if (read_link and (meta.mode & std.posix.S.IFMT) == std.posix.S.IFLNK) {
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (dir.readLink(ctx.io, name, &link_buf)) |len| {
            target = try alloc.dupe(u8, link_buf[0..len]);
        } else |_| {}
    }

    return .{
        .name = name,
        .link_target = target,
        .mode = meta.mode,
        .nlink = meta.nlink,
        .uid = meta.uid,
        .gid = meta.gid,
        .size = meta.size,
        .blocks = meta.blocks,
        .mtime_sec = meta.mtime_sec,
        .has_stat = true,
    };
}

fn sortEntries(entries: []Entry, flags: Flags) void {
    const CmpCtx = struct {
        sort_by: SortBy,
        reverse: bool,
    };
    std.mem.sort(Entry, entries, CmpCtx{ .sort_by = flags.sort_by, .reverse = flags.reverse }, struct {
        fn lessThan(c: CmpCtx, a: Entry, b: Entry) bool {
            const ord: std.math.Order = switch (c.sort_by) {
                .name => std.mem.order(u8, a.name, b.name),
                .mtime => blk: {
                    const t = std.math.order(b.mtime_sec, a.mtime_sec);
                    break :blk if (t != .eq) t else std.mem.order(u8, a.name, b.name);
                },
                .size => blk: {
                    const s = std.math.order(b.size, a.size);
                    break :blk if (s != .eq) s else std.mem.order(u8, a.name, b.name);
                },
            };
            return if (c.reverse) ord == .gt else ord == .lt;
        }
    }.lessThan);
}

fn printEntries(
    ctx: *Context,
    entries: []const Entry,
    flags: Flags,
    id_cache: *const passwd.IdCache,
    now_sec: i64,
    show_total: bool,
) !void {
    const use_color = flags.useColor(ctx);

    if (flags.long_format) {
        if (show_total) {
            var total_blocks: u64 = 0;
            for (entries) |e| total_blocks += e.blocks;
            // POSIX stat blocks are 512-byte blocks; GNU ls displays 1024-byte blocks.
            try ctx.stdout.print("total {d}\n", .{total_blocks / 2});
        }

        var max_nlink: usize = 1;
        var max_user: usize = 1;
        var max_group: usize = 1;
        var max_size: usize = 1;

        var tmp_buf: [32]u8 = undefined;
        for (entries) |e| {
            const nl = std.fmt.bufPrint(&tmp_buf, "{d}", .{e.nlink}) catch "";
            max_nlink = @max(max_nlink, nl.len);

            const u = id_cache.userName(e.uid, &tmp_buf);
            max_user = @max(max_user, u.len);

            const g = id_cache.groupName(e.gid, &tmp_buf);
            max_group = @max(max_group, g.len);

            const sz = if (flags.human_readable)
                fmt_mod.formatHumanSize(e.size, &tmp_buf)
            else
                std.fmt.bufPrint(&tmp_buf, "{d}", .{e.size}) catch "";
            max_size = @max(max_size, sz.len);
        }

        for (entries) |e| {
            var mode_str: [10]u8 = undefined;
            formatMode(e.mode, &mode_str);
            try ctx.stdout.writeAll(&mode_str);
            try ctx.stdout.writeByte(' ');

            const nl = std.fmt.bufPrint(&tmp_buf, "{d}", .{e.nlink}) catch "?";
            try writePadLeft(ctx.stdout, nl, max_nlink);
            try ctx.stdout.writeByte(' ');

            var u_buf: [16]u8 = undefined;
            const u = id_cache.userName(e.uid, &u_buf);
            try writePadRight(ctx.stdout, u, max_user);
            try ctx.stdout.writeByte(' ');

            var g_buf: [16]u8 = undefined;
            const g = id_cache.groupName(e.gid, &g_buf);
            try writePadRight(ctx.stdout, g, max_group);
            try ctx.stdout.writeByte(' ');

            var sz_buf: [32]u8 = undefined;
            const sz = if (flags.human_readable)
                fmt_mod.formatHumanSize(e.size, &sz_buf)
            else
                std.fmt.bufPrint(&sz_buf, "{d}", .{e.size}) catch "?";
            try writePadLeft(ctx.stdout, sz, max_size);
            try ctx.stdout.writeByte(' ');

            var time_buf: [16]u8 = undefined;
            const time_str = formatMtime(e.mtime_sec, now_sec, &time_buf);
            try ctx.stdout.writeAll(time_str);
            try ctx.stdout.writeByte(' ');

            try writeEntryName(ctx.stdout, e, flags.classify, use_color);
            if (e.link_target) |target| {
                try ctx.stdout.print(" -> {s}", .{target});
            }
            try ctx.stdout.writeByte('\n');
        }
        return;
    }

    if (flags.one_per_line or !ctx.stdout_is_tty or entries.len <= 1) {
        for (entries) |e| {
            try writeEntryName(ctx.stdout, e, flags.classify, use_color);
            try ctx.stdout.writeByte('\n');
        }
        return;
    }

    // Simple multi-column layout for TTY output.
    var max_len: usize = 0;
    for (entries) |e| {
        const extra: usize = if (flags.classify and e.classifyChar() != null) 1 else 0;
        max_len = @max(max_len, e.name.len + extra);
    }
    const col_width = max_len + 2;
    const cols: usize = @max(1, @as(usize, ctx.term_width) / col_width);
    const rows: usize = (entries.len + cols - 1) / cols;

    var r: usize = 0;
    while (r < rows) : (r += 1) {
        var c: usize = 0;
        while (c < cols) : (c += 1) {
            const idx = c * rows + r;
            if (idx >= entries.len) break;
            const e = entries[idx];
            try writeEntryName(ctx.stdout, e, flags.classify, use_color);
            const has_next = (c + 1) * rows + r < entries.len;
            if (has_next) {
                const extra: usize = if (flags.classify and e.classifyChar() != null) 1 else 0;
                const used = e.name.len + extra;
                var pad = if (col_width > used) col_width - used else 1;
                while (pad > 0) : (pad -= 1) {
                    try ctx.stdout.writeByte(' ');
                }
            }
        }
        try ctx.stdout.writeByte('\n');
    }
}

fn writeEntryName(w: *std.Io.Writer, e: Entry, classify: bool, use_color: bool) std.Io.Writer.Error!void {
    const color = if (use_color) e.colorSeq() else null;
    if (color) |seq| try w.writeAll(seq);
    try w.writeAll(e.name);
    if (color != null) try w.writeAll("\x1b[0m");
    if (classify) {
        if (e.classifyChar()) |ch| try w.writeByte(ch);
    }
}

fn writePadLeft(w: *std.Io.Writer, s: []const u8, width: usize) std.Io.Writer.Error!void {
    if (s.len < width) {
        var pad = width - s.len;
        while (pad > 0) : (pad -= 1) try w.writeByte(' ');
    }
    try w.writeAll(s);
}

fn writePadRight(w: *std.Io.Writer, s: []const u8, width: usize) std.Io.Writer.Error!void {
    try w.writeAll(s);
    if (s.len < width) {
        var pad = width - s.len;
        while (pad > 0) : (pad -= 1) try w.writeByte(' ');
    }
}

fn formatMode(mode: u32, out: *[10]u8) void {
    out[0] = switch (mode & std.posix.S.IFMT) {
        std.posix.S.IFDIR => 'd',
        std.posix.S.IFLNK => 'l',
        std.posix.S.IFCHR => 'c',
        std.posix.S.IFBLK => 'b',
        std.posix.S.IFIFO => 'p',
        std.posix.S.IFSOCK => 's',
        else => '-',
    };
    out[1] = if (mode & 0o400 != 0) 'r' else '-';
    out[2] = if (mode & 0o200 != 0) 'w' else '-';
    out[3] = if (mode & 0o4000 != 0)
        (if (mode & 0o100 != 0) 's' else 'S')
    else
        (if (mode & 0o100 != 0) 'x' else '-');

    out[4] = if (mode & 0o040 != 0) 'r' else '-';
    out[5] = if (mode & 0o020 != 0) 'w' else '-';
    out[6] = if (mode & 0o2000 != 0)
        (if (mode & 0o010 != 0) 's' else 'S')
    else
        (if (mode & 0o010 != 0) 'x' else '-');

    out[7] = if (mode & 0o004 != 0) 'r' else '-';
    out[8] = if (mode & 0o002 != 0) 'w' else '-';
    out[9] = if (mode & 0o1000 != 0)
        (if (mode & 0o001 != 0) 't' else 'T')
    else
        (if (mode & 0o001 != 0) 'x' else '-');
}

fn formatMtime(mtime_sec: i64, now_sec: i64, buf: []u8) []const u8 {
    const months = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    const sec_u64: u64 = if (mtime_sec > 0) @intCast(mtime_sec) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = sec_u64 };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    const month_name = months[md.month.numeric() - 1];
    const day = md.day_index + 1;

    const six_months: i64 = 180 * 24 * 60 * 60;
    const diff = now_sec - mtime_sec;
    if (diff >= -six_months and diff <= six_months) {
        return std.fmt.bufPrint(buf, "{s} {d:>2} {d:0>2}:{d:0>2}", .{
            month_name,
            day,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
        }) catch "??? ?? ??:??";
    }
    return std.fmt.bufPrint(buf, "{s} {d:>2}  {d:>4}", .{
        month_name,
        day,
        yd.year,
    }) catch "??? ??  ????";
}

test "formatMode formats POSIX permission bits" {
    var buf: [10]u8 = undefined;
    formatMode(std.posix.S.IFDIR | 0o755, &buf);
    try std.testing.expectEqualStrings("drwxr-xr-x", &buf);

    formatMode(std.posix.S.IFREG | 0o4755, &buf);
    try std.testing.expectEqualStrings("-rwsr-xr-x", &buf);

    formatMode(std.posix.S.IFLNK | 0o777, &buf);
    try std.testing.expectEqualStrings("lrwxrwxrwx", &buf);
}

test "ls lists files, filters dotfiles, and classifies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "beta.txt", .data = "hello" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "hi" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".hidden", .data = "secret" });
    try tmp.dir.createDir(std.testing.io, "subdir", .default_dir);

    // Default (sorted, no dotfiles)
    {
        var in_r: std.Io.Reader = .fixed("");
        var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out_w.deinit();
        var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err_w.deinit();

        var ctx: Context = .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .cwd = tmp.dir,
            .stdin = &in_r,
            .stdout = &out_w.writer,
            .stderr = &err_w.writer,
            .prog_name = "ls",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-F"}));
        try std.testing.expectEqualStrings("alpha.txt\nbeta.txt\nsubdir/\n", out_w.written());
    }

    // -A includes .hidden but excludes . and ..
    {
        var in_r: std.Io.Reader = .fixed("");
        var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out_w.deinit();
        var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer err_w.deinit();

        var ctx: Context = .{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .cwd = tmp.dir,
            .stdin = &in_r,
            .stdout = &out_w.writer,
            .stderr = &err_w.writer,
            .prog_name = "ls",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-Ar"}));
        try std.testing.expectEqualStrings("subdir\nbeta.txt\nalpha.txt\n.hidden\n", out_w.written());
    }
}
