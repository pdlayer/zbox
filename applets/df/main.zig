const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "df",
    .summary = "report file system disk space usage",
    .run = run,
};

const help_text =
    \\Usage: df [OPTION]... [FILE]...
    \\Show information about the file system on which each FILE resides,
    \\or all file systems by default.
    \\
    \\  -h, --human-readable  print sizes in powers of 1024 (e.g., 1023M)
    \\  -i, --inodes          list inode information instead of block usage
    \\  -k                    like --block-size=1K (default)
    \\  -P, --portability     use the POSIX output format
    \\  -T, --print-type      print file system type
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'h', .long = "human-readable" },
    .{ .short = 'i', .long = "inodes" },
    .{ .short = 'k' },
    .{ .short = 'P', .long = "portability" },
    .{ .short = 'T', .long = "print-type" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const FsStats = struct {
    bsize: u64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var human = false;
    var inodes = false;
    var print_type = false;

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
                        ctx.stdout.print("df (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'h' => human = true,
                    'i' => inodes = true,
                    'k' => human = false,
                    'P' => {},
                    'T' => print_type = true,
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

    if (inodes) {
        if (print_type) {
            ctx.stdout.writeAll("Filesystem     Type       Inodes    IUsed    IFree IUse% Mounted on\n") catch return 1;
        } else {
            ctx.stdout.writeAll("Filesystem        Inodes    IUsed    IFree IUse% Mounted on\n") catch return 1;
        }
    } else if (human) {
        if (print_type) {
            ctx.stdout.writeAll("Filesystem     Type       Size  Used Avail Use% Mounted on\n") catch return 1;
        } else {
            ctx.stdout.writeAll("Filesystem      Size  Used Avail Use% Mounted on\n") catch return 1;
        }
    } else {
        if (print_type) {
            ctx.stdout.writeAll("Filesystem     Type     1K-blocks      Used Available Use% Mounted on\n") catch return 1;
        } else {
            ctx.stdout.writeAll("Filesystem     1K-blocks      Used Available Use% Mounted on\n") catch return 1;
        }
    }

    var status: u8 = 0;

    if (paths.items.len > 0) {
        for (paths.items) |p| {
            const fs = statFs(p) catch |err| {
                ctx.errFile(p, err);
                status = 1;
                continue;
            };
            printRow(ctx.stdout, p, "-", p, fs, human, inodes, print_type) catch return 1;
        }
        return status;
    }

    // Default: read /proc/mounts on Linux.
    var mounts_file = std.Io.Dir.openFileAbsolute(ctx.io, "/proc/mounts", .{}) catch {
        const fs = statFs("/") catch |err| {
            ctx.errFile("/", err);
            return 1;
        };
        printRow(ctx.stdout, "/", "-", "/", fs, human, inodes, print_type) catch return 1;
        return 0;
    };
    defer mounts_file.close(ctx.io);

    var rbuf: [4096]u8 = undefined;
    var reader = mounts_file.reader(ctx.io, &rbuf);
    var content: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer content.deinit();
    _ = reader.interface.streamRemaining(&content.writer) catch return 1;

    var lines = std.mem.splitScalar(u8, content.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const dev = fields.next() orelse continue;
        const mnt = fields.next() orelse continue;
        const fstype = fields.next() orelse continue;

        const fs = statFs(mnt) catch continue;
        if (fs.blocks == 0) continue;
        printRow(ctx.stdout, dev, fstype, mnt, fs, human, inodes, print_type) catch return 1;
    }

    return status;
}

fn printRow(
    w: *std.Io.Writer,
    dev: []const u8,
    fstype: []const u8,
    mnt: []const u8,
    fs: FsStats,
    human: bool,
    inodes: bool,
    print_type: bool,
) std.Io.Writer.Error!void {
    if (inodes) {
        const used = if (fs.files >= fs.ffree) fs.files - fs.ffree else 0;
        const pct: u64 = if (fs.files > 0) (used * 100 + fs.files - 1) / fs.files else 0;
        if (print_type) {
            try w.print("{s:<14} {s:<8} {d:>8} {d:>8} {d:>8} {d:>3}% {s}\n", .{ dev, fstype, fs.files, used, fs.ffree, pct, mnt });
        } else {
            try w.print("{s:<14} {d:>9} {d:>8} {d:>8} {d:>3}% {s}\n", .{ dev, fs.files, used, fs.ffree, pct, mnt });
        }
        return;
    }

    const total_bytes = fs.blocks *| fs.bsize;
    const free_bytes = fs.bfree *| fs.bsize;
    const avail_bytes = fs.bavail *| fs.bsize;
    const used_bytes = if (total_bytes >= free_bytes) total_bytes - free_bytes else 0;
    const nonroot_total = used_bytes +| avail_bytes;
    const pct: u64 = if (nonroot_total > 0) (used_bytes * 100 + nonroot_total - 1) / nonroot_total else 0;

    if (human) {
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        var b3: [32]u8 = undefined;
        const s_tot = fmt_mod.formatHumanSize(total_bytes, &b1);
        const s_used = fmt_mod.formatHumanSize(used_bytes, &b2);
        const s_avail = fmt_mod.formatHumanSize(avail_bytes, &b3);
        if (print_type) {
            try w.print("{s:<14} {s:<8} {s:>5} {s:>5} {s:>5} {d:>3}% {s}\n", .{ dev, fstype, s_tot, s_used, s_avail, pct, mnt });
        } else {
            try w.print("{s:<14} {s:>5} {s:>5} {s:>5} {d:>3}% {s}\n", .{ dev, s_tot, s_used, s_avail, pct, mnt });
        }
    } else {
        const k_tot = total_bytes / 1024;
        const k_used = used_bytes / 1024;
        const k_avail = avail_bytes / 1024;
        if (print_type) {
            try w.print("{s:<14} {s:<8} {d:>9} {d:>9} {d:>9} {d:>3}% {s}\n", .{ dev, fstype, k_tot, k_used, k_avail, pct, mnt });
        } else {
            try w.print("{s:<14} {d:>9} {d:>9} {d:>9} {d:>3}% {s}\n", .{ dev, k_tot, k_used, k_avail, pct, mnt });
        }
    }
}

const LinuxStatfs = extern struct {
    f_type: isize,
    f_bsize: isize,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: isize,
    f_frsize: isize,
    f_flags: isize,
    f_spare: [4]isize,
};

fn statFs(path: []const u8) !FsStats {
    if (builtin.os.tag != .linux) return error.Unsupported;
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;

    var buf: LinuxStatfs = std.mem.zeroes(LinuxStatfs);
    const rc = std.os.linux.syscall2(.statfs, @intFromPtr(&path_buf), @intFromPtr(&buf));
    switch (std.posix.errno(rc)) {
        .SUCCESS => return .{
            .bsize = if (buf.f_frsize > 0) @intCast(buf.f_frsize) else @intCast(@max(buf.f_bsize, 1)),
            .blocks = buf.f_blocks,
            .bfree = buf.f_bfree,
            .bavail = buf.f_bavail,
            .files = buf.f_files,
            .ffree = buf.f_ffree,
        },
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        else => return error.InputOutput,
    }
}

test "df / outputs header and root filesystem row" {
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
        .prog_name = "df",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"/"}));
    try std.testing.expect(std.mem.startsWith(u8, out_w.written(), "Filesystem"));
}
