const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "du",
    .summary = "estimate file space usage",
    .run = run,
};

const help_text =
    \\Usage: du [OPTION]... [FILE]...
    \\Summarize device usage of the set of FILEs, recursively for directories.
    \\
    \\  -a, --all             write counts for all files, not just directories
    \\  -b, --bytes           print apparent size in bytes
    \\  -c, --total           produce a grand total
    \\  -d, --max-depth=N     print the total for a directory only if it is N or
    \\                        fewer levels below the command line argument
    \\  -h, --human-readable  print sizes in human readable format (e.g., 1K 234M)
    \\  -k                    like --block-size=1K (default)
    \\  -s, --summarize       display only a total for each argument
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "all" },
    .{ .short = 'b', .long = "bytes" },
    .{ .short = 'c', .long = "total" },
    .{ .short = 'd', .long = "max-depth", .has_arg = .required },
    .{ .short = 'h', .long = "human-readable" },
    .{ .short = 'k' },
    .{ .short = 's', .long = "summarize" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Flags = struct {
    all: bool = false,
    bytes: bool = false,
    total: bool = false,
    human: bool = false,
    summarize: bool = false,
    max_depth: ?usize = null,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var flags: Flags = .{};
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
                        ctx.stdout.print("du (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => flags.all = true,
                    'b' => flags.bytes = true,
                    'c' => flags.total = true,
                    'h' => flags.human = true,
                    'k' => flags.bytes = false,
                    's' => flags.summarize = true,
                    'd' => {
                        flags.max_depth = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid maximum depth '{s}'", .{m.value.?});
                            return 1;
                        };
                    },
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

    var seen_inodes: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen_inodes.deinit(ctx.allocator);

    var grand_total: u64 = 0;
    var status: u8 = 0;

    for (paths.items) |path| {
        const res = duWalk(ctx, path, 0, flags, &seen_inodes);
        if (!res.ok) status = 1;
        grand_total += res.usage;
    }

    if (flags.total) {
        printUsage(ctx.stdout, grand_total, "total", flags) catch return 1;
    }

    return status;
}

fn duWalk(
    ctx: *Context,
    path: []const u8,
    depth: usize,
    flags: Flags,
    seen_inodes: *std.AutoHashMapUnmanaged(u64, void),
) struct { usage: u64, ok: bool } {
    const info = statBlocks(ctx.cwd.handle, path) catch |err| {
        ctx.errFile(path, err);
        return .{ .usage = 0, .ok = false };
    };

    const own_usage: u64 = if (flags.bytes) info.size else info.blocks * 512;

    if (!info.is_dir) {
        if (info.nlink > 1) {
            if (seen_inodes.contains(info.ino)) {
                return .{ .usage = 0, .ok = true };
            }
            seen_inodes.put(ctx.allocator, info.ino, {}) catch {};
        }
        const should_print = depth == 0 or (flags.all and !flags.summarize and (flags.max_depth == null or depth <= flags.max_depth.?));
        if (should_print) {
            printUsage(ctx.stdout, own_usage, path, flags) catch return .{ .usage = own_usage, .ok = false };
        }
        return .{ .usage = own_usage, .ok = true };
    }

    var dir = ctx.cwd.openDir(ctx.io, path, .{ .iterate = true }) catch |err| {
        ctx.errFile(path, err);
        return .{ .usage = own_usage, .ok = false };
    };
    defer dir.close(ctx.io);

    var total: u64 = own_usage;
    var ok = true;
    var it = dir.iterate();
    while (it.next(ctx.io) catch |err| {
        ctx.errFile(path, err);
        return .{ .usage = total, .ok = false };
    }) |entry| {
        const child = if (std.mem.eql(u8, path, "/"))
            std.fmt.allocPrint(ctx.allocator, "/{s}", .{entry.name}) catch return .{ .usage = total, .ok = false }
        else
            std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ path, entry.name }) catch return .{ .usage = total, .ok = false };
        defer ctx.allocator.free(child);

        const sub = duWalk(ctx, child, depth + 1, flags, seen_inodes);
        if (!sub.ok) ok = false;
        total += sub.usage;
    }

    const should_print = depth == 0 or (!flags.summarize and (flags.max_depth == null or depth <= flags.max_depth.?));
    if (should_print) {
        printUsage(ctx.stdout, total, path, flags) catch return .{ .usage = total, .ok = false };
    }

    return .{ .usage = total, .ok = ok };
}

fn printUsage(w: *std.Io.Writer, usage_bytes: u64, path: []const u8, flags: Flags) std.Io.Writer.Error!void {
    if (flags.human) {
        var buf: [32]u8 = undefined;
        const s = fmt_mod.formatHumanSize(usage_bytes, &buf);
        try w.print("{s}\t{s}\n", .{ s, path });
    } else if (flags.bytes) {
        try w.print("{d}\t{s}\n", .{ usage_bytes, path });
    } else {
        // 1024-byte blocks (ceiling division for non-zero)
        const kb = (usage_bytes + 1023) / 1024;
        try w.print("{d}\t{s}\n", .{ kb, path });
    }
}

fn statBlocks(dir_fd: std.posix.fd_t, path: []const u8) !struct {
    ino: u64,
    nlink: u64,
    size: u64,
    blocks: u64,
    is_dir: bool,
} {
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
                    .ino = stx.ino,
                    .nlink = stx.nlink,
                    .size = stx.size,
                    .blocks = stx.blocks,
                    .is_dir = (stx.mode & std.posix.S.IFMT) == std.posix.S.IFDIR,
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                else => return error.InputOutput,
            }
        }
    } else {
        const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
        var st: std.posix.Stat = undefined;
        while (true) {
            switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, std.posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => return .{
                    .ino = @intCast(st.ino),
                    .nlink = @intCast(st.nlink),
                    .size = if (st.size >= 0) @intCast(st.size) else 0,
                    .blocks = if (st.blocks >= 0) @intCast(st.blocks) else 0,
                    .is_dir = (st.mode & std.posix.S.IFMT) == std.posix.S.IFDIR,
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                else => return error.InputOutput,
            }
        }
    }
}

test "du -b reports apparent file size" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.bin", .data = "0123456789" });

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
        .prog_name = "du",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-b", "a.bin" }));
    try std.testing.expectEqualStrings("10\ta.bin\n", out_w.written());
}
