const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "stat",
    .summary = "display file or file system status",
    .run = run,
};

const help_text =
    \\Usage: stat [OPTION]... FILE...
    \\Display file status.
    \\
    \\  -L, --dereference     follow links
    \\  -c, --format=FORMAT   use the specified FORMAT instead of the default
    \\  -t, --terse           print the information in terse form
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'L', .long = "dereference" },
    .{ .short = 'c', .long = "format", .has_arg = .required },
    .{ .short = 't', .long = "terse" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const StatMeta = struct {
    ino: u64,
    mode: u32,
    nlink: u64,
    uid: u32,
    gid: u32,
    size: u64,
    blksize: u64,
    blocks: u64,
    atime_sec: i64,
    mtime_sec: i64,
    ctime_sec: i64,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var follow = false;
    var terse = false;
    var fmt_str: ?[]const u8 = null;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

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
                        ctx.stdout.print("stat (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'L' => follow = true,
                    't' => terse = true,
                    'c' => fmt_str = m.value.?,
                    else => {},
                };
            },
            .positional => |p| files.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (files.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();
    id_cache.ensureLoaded(ctx.io);

    var status: u8 = 0;
    for (files.items) |path| {
        const meta = statAt(ctx.cwd.handle, path, follow) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };

        if (fmt_str) |f| {
            printFormatted(ctx.stdout, f, path, meta, &id_cache) catch return 1;
            ctx.stdout.writeByte('\n') catch return 1;
        } else if (terse) {
            ctx.stdout.print("{s} {d} {d} {x} {d} {d} {d} {d} {d} {d} {d}\n", .{
                path,
                meta.size,
                meta.blocks,
                meta.mode,
                meta.uid,
                meta.gid,
                meta.ino,
                meta.nlink,
                meta.atime_sec,
                meta.mtime_sec,
                meta.ctime_sec,
            }) catch return 1;
        } else {
            var mode_buf: [10]u8 = undefined;
            formatMode(meta.mode, &mode_buf);
            var u_buf: [16]u8 = undefined;
            var g_buf: [16]u8 = undefined;
            ctx.stdout.print(
                "  File: {s}\n  Size: {d:<14} Blocks: {d:<10} IO Block: {d:<6} {s}\nInode: {d:<12} Links: {d}\nAccess: ({o:0>4}/{s})  Uid: ({d:>5}/{s:>8})   Gid: ({d:>5}/{s:>8})\n",
                .{
                    path,
                    meta.size,
                    meta.blocks,
                    meta.blksize,
                    kindLabel(meta.mode),
                    meta.ino,
                    meta.nlink,
                    meta.mode & 0o7777,
                    &mode_buf,
                    meta.uid,
                    id_cache.userName(meta.uid, &u_buf),
                    meta.gid,
                    id_cache.groupName(meta.gid, &g_buf),
                },
            ) catch return 1;
        }
    }

    return status;
}

fn printFormatted(w: *std.Io.Writer, fmt: []const u8, path: []const u8, m: StatMeta, cache: *const passwd.IdCache) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try w.writeByte(fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        var buf: [16]u8 = undefined;
        switch (fmt[i]) {
            '%' => try w.writeByte('%'),
            'n' => try w.writeAll(path),
            's' => try w.print("{d}", .{m.size}),
            'b' => try w.print("{d}", .{m.blocks}),
            'B' => try w.writeAll("512"),
            'f' => try w.print("{x}", .{m.mode}),
            'a' => try w.print("{o}", .{m.mode & 0o7777}),
            'A' => {
                var mb: [10]u8 = undefined;
                formatMode(m.mode, &mb);
                try w.writeAll(&mb);
            },
            'F' => try w.writeAll(kindLabel(m.mode)),
            'u' => try w.print("{d}", .{m.uid}),
            'U' => try w.writeAll(cache.userName(m.uid, &buf)),
            'g' => try w.print("{d}", .{m.gid}),
            'G' => try w.writeAll(cache.groupName(m.gid, &buf)),
            'h' => try w.print("{d}", .{m.nlink}),
            'i' => try w.print("{d}", .{m.ino}),
            'X' => try w.print("{d}", .{m.atime_sec}),
            'Y' => try w.print("{d}", .{m.mtime_sec}),
            'Z' => try w.print("{d}", .{m.ctime_sec}),
            else => |ch| {
                try w.writeByte('%');
                try w.writeByte(ch);
            },
        }
        i += 1;
    }
}

fn kindLabel(mode: u32) []const u8 {
    return switch (mode & std.posix.S.IFMT) {
        std.posix.S.IFDIR => "directory",
        std.posix.S.IFLNK => "symbolic link",
        std.posix.S.IFCHR => "character special file",
        std.posix.S.IFBLK => "block special file",
        std.posix.S.IFIFO => "fifo",
        std.posix.S.IFSOCK => "socket",
        std.posix.S.IFREG => "regular file",
        else => "unknown",
    };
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
    out[3] = if (mode & 0o100 != 0) 'x' else '-';
    out[4] = if (mode & 0o040 != 0) 'r' else '-';
    out[5] = if (mode & 0o020 != 0) 'w' else '-';
    out[6] = if (mode & 0o010 != 0) 'x' else '-';
    out[7] = if (mode & 0o004 != 0) 'r' else '-';
    out[8] = if (mode & 0o002 != 0) 'w' else '-';
    out[9] = if (mode & 0o001 != 0) 'x' else '-';
}

fn statAt(dir_fd: std.posix.fd_t, path: []const u8, follow: bool) !StatMeta {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        while (true) {
            const rc = linux.statx(dir_fd, path_z, flags, linux.STATX.BASIC_STATS, &stx);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return .{
                    .ino = stx.ino,
                    .mode = @intCast(stx.mode),
                    .nlink = @intCast(stx.nlink),
                    .uid = @intCast(stx.uid),
                    .gid = @intCast(stx.gid),
                    .size = stx.size,
                    .blksize = stx.blksize,
                    .blocks = stx.blocks,
                    .atime_sec = @intCast(stx.atime.sec),
                    .mtime_sec = @intCast(stx.mtime.sec),
                    .ctime_sec = @intCast(stx.ctime.sec),
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                .NOTDIR => return error.NotDir,
                else => return error.InputOutput,
            }
        }
    } else {
        const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
        const flags: u32 = if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW;
        var st: std.posix.Stat = undefined;
        while (true) {
            switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, flags))) {
                .SUCCESS => return .{
                    .ino = @intCast(st.ino),
                    .mode = @intCast(st.mode),
                    .nlink = @intCast(st.nlink),
                    .uid = @intCast(st.uid),
                    .gid = @intCast(st.gid),
                    .size = if (st.size >= 0) @intCast(st.size) else 0,
                    .blksize = if (st.blksize >= 0) @intCast(st.blksize) else 4096,
                    .blocks = if (st.blocks >= 0) @intCast(st.blocks) else 0,
                    .atime_sec = @intCast(st.atime().sec),
                    .mtime_sec = @intCast(st.mtime().sec),
                    .ctime_sec = @intCast(st.ctime().sec),
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                else => return error.InputOutput,
            }
        }
    }
}

test "stat -c formats size and name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = "12345" });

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
        .prog_name = "stat",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-c", "%n:%s", "f.txt" }));
    try std.testing.expectEqualStrings("f.txt:5\n", out_w.written());
}
