const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const gzip = @import("../gzip/main.zig");
const xz = @import("../xz/main.zig");
const zstd = @import("../zstd/main.zig");
const flate = std.compress.flate;

pub const applet: Applet = .{
    .name = "tar",
    .summary = "archiving utility",
    .run = run,
};

const Action = enum { none, create, extract, list };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var action: Action = .none;
    var archive_path: ?[]const u8 = null;
    var chdir_path: ?[]const u8 = null;
    var verbose = false;
    var use_gzip = false;
    var use_xz = false;
    var use_zstd = false;
    var strip_components: u32 = 0;

    var operands: std.ArrayList([]const u8) = .empty;
    defer operands.deinit(ctx.allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help")) {
            ctx.stdout.writeAll("Usage: tar [-c|-x|-t] [-z|-J|--zstd] [-v] [-f ARCHIVE] [-C DIR] [--strip-components=N] [FILE...]\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            ctx.stdout.print("tar (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, arg, "--zstd")) {
            use_zstd = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--strip-components=")) {
            strip_components = std.fmt.parseInt(u32, arg["--strip-components=".len..], 10) catch {
                ctx.errPrint("invalid --strip-components value", .{});
                return 1;
            };
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) operands.append(ctx.allocator, args[i]) catch return 1;
            break;
        }

        // First argument without '-' is traditional tar keyletters (e.g. `tar czf out.tar.gz dir`).
        const is_flag_cluster = (arg.len > 1 and arg[0] == '-' and arg[1] != '-') or
            (i == 0 and action == .none and arg.len > 0 and arg[0] != '-');

        if (is_flag_cluster) {
            const flags = if (arg[0] == '-') arg[1..] else arg;
            var fi: usize = 0;
            while (fi < flags.len) : (fi += 1) {
                switch (flags[fi]) {
                    'c' => action = .create,
                    'x' => action = .extract,
                    't' => action = .list,
                    'v' => verbose = true,
                    'z' => use_gzip = true,
                    'J' => use_xz = true,
                    'p', 'o', 'm' => {},
                    'f' => {
                        if (fi + 1 < flags.len) {
                            archive_path = flags[fi + 1 ..];
                            break;
                        }
                        if (i + 1 >= args.len) {
                            ctx.errPrint("option -f requires an argument", .{});
                            return 1;
                        }
                        i += 1;
                        archive_path = args[i];
                    },
                    'C' => {
                        if (fi + 1 < flags.len) {
                            chdir_path = flags[fi + 1 ..];
                            break;
                        }
                        if (i + 1 >= args.len) {
                            ctx.errPrint("option -C requires an argument", .{});
                            return 1;
                        }
                        i += 1;
                        chdir_path = args[i];
                    },
                    else => {
                        ctx.errPrint("invalid option -- '{c}'", .{flags[fi]});
                        return 1;
                    },
                }
            }
        } else {
            operands.append(ctx.allocator, arg) catch return 1;
        }
    }

    if (action == .none) {
        ctx.errPrint("you must specify one of -c, -t, -x", .{});
        return 1;
    }

    var work_dir = ctx.cwd;
    var opened_dir = false;
    if (chdir_path) |cp| {
        work_dir = ctx.cwd.openDir(ctx.io, cp, .{ .iterate = true }) catch |err| {
            ctx.errFile(cp, err);
            return 1;
        };
        opened_dir = true;
    }
    defer if (opened_dir) work_dir.close(ctx.io);

    return switch (action) {
        .create => blk: {
            if (use_xz or use_zstd) {
                ctx.errPrint("xz/zstd compression is not supported (use -z for gzip)", .{});
                break :blk 1;
            }
            break :blk runCreate(ctx, work_dir, archive_path, operands.items, use_gzip, verbose);
        },
        .list => runList(ctx, archive_path, use_gzip, use_xz, use_zstd, verbose),
        .extract => runExtract(ctx, work_dir, archive_path, use_gzip, use_xz, use_zstd, verbose, strip_components),
        .none => 1,
    };
}

fn runCreate(
    ctx: *Context,
    work_dir: std.Io.Dir,
    archive_path: ?[]const u8,
    operands: []const []const u8,
    use_gzip: bool,
    verbose: bool,
) u8 {
    if (operands.len == 0) {
        ctx.errPrint("cowardly refusing to create an empty archive", .{});
        return 1;
    }

    var tar_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer tar_aw.deinit();

    var tw: std.tar.Writer = .{ .underlying_writer = &tar_aw.writer };
    for (operands) |path| {
        addPathToTar(ctx, work_dir, &tw, path, verbose) catch |err| {
            ctx.errFile(path, err);
            return 1;
        };
    }
    tw.finishPedantically() catch return 1;

    const tar_bytes = tar_aw.written();

    const to_stdout = archive_path == null or std.mem.eql(u8, archive_path.?, "-");
    if (to_stdout) {
        if (use_gzip) {
            var r: std.Io.Reader = .fixed(tar_bytes);
            gzip.compressStream(ctx.allocator, &r, ctx.stdout, .default) catch return 1;
        } else {
            ctx.stdout.writeAll(tar_bytes) catch return 1;
        }
        return 0;
    }

    var out_f = ctx.cwd.createFile(ctx.io, archive_path.?, .{ .truncate = true }) catch |err| {
        ctx.errFile(archive_path.?, err);
        return 1;
    };
    defer out_f.close(ctx.io);
    var wbuf: [16 * 1024]u8 = undefined;
    var fw = out_f.writerStreaming(ctx.io, &wbuf);
    if (use_gzip) {
        var r: std.Io.Reader = .fixed(tar_bytes);
        gzip.compressStream(ctx.allocator, &r, &fw.interface, .default) catch return 1;
    } else {
        fw.interface.writeAll(tar_bytes) catch return 1;
    }
    fw.interface.flush() catch return 1;
    return 0;
}

fn addPathToTar(
    ctx: *Context,
    dir: std.Io.Dir,
    tw: *std.tar.Writer,
    rel_path: []const u8,
    verbose: bool,
) anyerror!void {
    const clean = std.mem.trimEnd(u8, rel_path, "/");
    if (clean.len == 0) return;

    const st = try dir.statFile(ctx.io, clean, .{ .follow_symlinks = false });
    const mode: u32 = @intCast(@backingInt(st.permissions));
    const mtime: u64 = @intCast(@max(@as(i96, 0), @divFloor(st.mtime.nanoseconds, std.time.ns_per_s)));

    switch (st.kind) {
        .sym_link => {
            var lbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try dir.readLink(ctx.io, clean, &lbuf);
            if (verbose) ctx.stderr.print("{s}\n", .{clean}) catch {};
            try tw.writeLink(clean, lbuf[0..n], .{ .mode = mode, .mtime = mtime });
        },
        .file => {
            if (verbose) ctx.stderr.print("{s}\n", .{clean}) catch {};
            var f = try dir.openFile(ctx.io, clean, .{});
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.readerStreaming(ctx.io, &rbuf);
            try tw.writeFileStream(clean, st.size, &fr.interface, .{ .mode = mode, .mtime = mtime });
        },
        .directory => {
            if (verbose) ctx.stderr.print("{s}/\n", .{clean}) catch {};
            try tw.writeDir(clean, .{ .mode = mode, .mtime = mtime });
            var sub = try dir.openDir(ctx.io, clean, .{ .iterate = true });
            defer sub.close(ctx.io);

            var child_names: std.ArrayList([]u8) = .empty;
            defer {
                for (child_names.items) |cn| ctx.allocator.free(cn);
                child_names.deinit(ctx.allocator);
            }
            var it = sub.iterate();
            while (it.next(ctx.io) catch null) |entry| {
                const joined = try std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ clean, entry.name });
                try child_names.append(ctx.allocator, joined);
            }
            std.mem.sort([]u8, child_names.items, {}, struct {
                fn lt(_: void, a: []u8, b: []u8) bool {
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lt);
            for (child_names.items) |child| {
                try addPathToTar(ctx, dir, tw, child, verbose);
            }
        },
        else => {},
    }
}

fn readArchiveData(
    ctx: *Context,
    archive_path: ?[]const u8,
    force_gzip: bool,
    force_xz: bool,
    force_zstd: bool,
) ![]u8 {
    var raw_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer raw_aw.deinit();

    if (archive_path == null or std.mem.eql(u8, archive_path.?, "-")) {
        _ = try ctx.stdin.streamRemaining(&raw_aw.writer);
    } else {
        var f = ctx.cwd.openFile(ctx.io, archive_path.?, .{}) catch |err| {
            ctx.errFile(archive_path.?, err);
            return err;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = try fr.interface.streamRemaining(&raw_aw.writer);
    }

    const raw = raw_aw.written();
    const is_gz = force_gzip or (raw.len >= 2 and raw[0] == 0x1f and raw[1] == 0x8b);
    const is_xz = force_xz or (raw.len >= 6 and std.mem.eql(u8, raw[0..6], &.{ 0xFD, '7', 'z', 'X', 'Z', 0x00 }));
    const is_zst = force_zstd or (raw.len >= 4 and std.mem.eql(u8, raw[0..4], &.{ 0x28, 0xB5, 0x2F, 0xFD }));

    if (!is_gz and !is_xz and !is_zst) {
        return raw_aw.toOwnedSlice();
    }

    var out_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out_aw.deinit();
    var r: std.Io.Reader = .fixed(raw);
    if (is_gz) {
        try gzip.decompressStream(ctx.allocator, &r, &out_aw.writer);
    } else if (is_xz) {
        try xz.decompressStream(ctx.allocator, &r, &out_aw.writer);
    } else {
        try zstd.decompressStream(ctx.allocator, &r, &out_aw.writer);
    }
    return out_aw.toOwnedSlice();
}

fn runList(
    ctx: *Context,
    archive_path: ?[]const u8,
    use_gzip: bool,
    use_xz: bool,
    use_zstd: bool,
    verbose: bool,
) u8 {
    const tar_data = readArchiveData(ctx, archive_path, use_gzip, use_xz, use_zstd) catch return 1;
    defer ctx.allocator.free(tar_data);

    var r: std.Io.Reader = .fixed(tar_data);
    var fname_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var lname_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(&r, .{
        .file_name_buffer = &fname_buf,
        .link_name_buffer = &lname_buf,
    });

    while (it.next() catch |err| {
        ctx.errPrint("tar error: {s}", .{@errorName(err)});
        return 1;
    }) |entry| {
        if (verbose) {
            const k: u8 = switch (entry.kind) {
                .directory => 'd',
                .sym_link => 'l',
                .file => '-',
            };
            ctx.stdout.print("{c}{o:0>4} {d:>8} {s}\n", .{ k, entry.mode & 0o7777, entry.size, entry.name }) catch return 1;
        } else {
            ctx.stdout.print("{s}\n", .{entry.name}) catch return 1;
        }
    }
    return 0;
}

fn runExtract(
    ctx: *Context,
    work_dir: std.Io.Dir,
    archive_path: ?[]const u8,
    use_gzip: bool,
    use_xz: bool,
    use_zstd: bool,
    verbose: bool,
    strip_components: u32,
) u8 {
    const tar_data = readArchiveData(ctx, archive_path, use_gzip, use_xz, use_zstd) catch return 1;
    defer ctx.allocator.free(tar_data);

    if (verbose) {
        var r_list: std.Io.Reader = .fixed(tar_data);
        var fbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var lbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var lit: std.tar.Iterator = .init(&r_list, .{
            .file_name_buffer = &fbuf,
            .link_name_buffer = &lbuf,
        });
        while (lit.next() catch null) |entry| {
            ctx.stdout.print("{s}\n", .{entry.name}) catch {};
        }
    }

    var r: std.Io.Reader = .fixed(tar_data);
    std.tar.extract(ctx.io, work_dir, &r, .{
        .strip_components = strip_components,
    }) catch |err| {
        ctx.errPrint("tar extract failed: {s}", .{@errorName(err)});
        return 1;
    };
    return 0;
}

test "tar create list extract roundtrip with gzip" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hello.txt", .data = "hello tar\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/deep.txt", .data = "deep\n" });
    try tmp.dir.createDirPath(io, "dst");

    var empty_r: std.Io.Reader = .fixed("");
    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    defer out_aw.deinit();
    var err_aw: std.Io.Writer.Allocating = .init(allocator);
    defer err_aw.deinit();
    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .environ_map = &env_map,
        .cwd = tmp.dir,
        .stdin = &empty_r,
        .stdout = &out_aw.writer,
        .stderr = &err_aw.writer,
        .prog_name = "tar",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "czf", "arc.tar.gz", "src" }));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "xzf", "arc.tar.gz", "-C", "dst" }));

    const got = try tmp.dir.readFileAlloc(io, "dst/src/hello.txt", allocator, .unlimited);
    defer allocator.free(got);
    try std.testing.expectEqualStrings("hello tar\n", got);
}
