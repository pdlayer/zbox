const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("ctx.zig").Context;
const registry = @import("registry.zig");
const fmt_mod = @import("fmt.zig");

const help_text =
    \\zbox — multicall POSIX + GNU-flavored coreutils in Zig
    \\
    \\Usage:
    \\  zbox <applet> [args...]
    \\  <applet> [args...]        (when invoked via symlink)
    \\
    \\Options:
    \\  -h, --help                         Show this help message
    \\  -v, --version                      Show version
    \\      --list                         List all compiled-in applets
    \\      --install [-f] [-r] DIR        Create symlinks for all applets in DIR
    \\        -f, --force                  Overwrite existing symlinks
    \\        -r, --relative               Point symlinks to 'zbox' (for DESTDIR/cports)
    \\        --target=PATH                Use custom symlink target path
    \\      --uninstall DIR                Remove zbox symlinks from DIR
    \\
;

pub fn main(init: std.process.Init) u8 {
    const allocator = init.gpa;
    const io = init.io;

    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(allocator);

    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    while (args_it.next()) |arg| {
        args_list.append(allocator, arg) catch return 1;
    }

    var stdin_buf: [16 * 1024]u8 = undefined;
    var stdout_buf: [16 * 1024]u8 = undefined;
    var stderr_buf: [1024]u8 = undefined;

    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);

    const stdout_is_tty = std.Io.File.stdout().isTty(io) catch false;
    const term_width: u16 = if (stdout_is_tty) detectTermWidth() else 80;

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .environ_map = init.environ_map,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &stdin_reader.interface,
        .stdout = &stdout_writer.interface,
        .stderr = &stderr_writer.interface,
        .prog_name = "zbox",
        .stdout_is_tty = stdout_is_tty,
        .term_width = term_width,
    };

    const code = dispatch(&ctx, args_list.items);
    _ = ctx.flush();
    ctx.stderr.flush() catch {};
    return code;
}

pub fn dispatch(ctx: *Context, argv: []const []const u8) u8 {
    if (argv.len == 0) {
        return printHelp(ctx);
    }

    const invoked = std.fs.path.basename(argv[0]);
    if (registry.find(invoked)) |applet| {
        ctx.prog_name = applet.name;
        return applet.run(ctx, argv[1..]);
    }

    ctx.prog_name = if (invoked.len > 0) invoked else "zbox";
    const rest = argv[1..];
    if (rest.len == 0) {
        return printHelp(ctx);
    }

    const first = rest[0];
    if (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help")) {
        return printHelp(ctx);
    }
    if (std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "--version")) {
        ctx.stdout.print("zbox {s}\n", .{build_options.version}) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, first, "--list")) {
        for (registry.applets) |applet| {
            ctx.stdout.print("{s}\n", .{applet.name}) catch return 1;
        }
        return 0;
    }
    if (std.mem.eql(u8, first, "--install")) {
        return installSymlinks(ctx, rest[1..]);
    }
    if (std.mem.eql(u8, first, "--uninstall")) {
        return uninstallSymlinks(ctx, rest[1..]);
    }

    if (registry.find(first)) |applet| {
        ctx.prog_name = applet.name;
        return applet.run(ctx, rest[1..]);
    }

    ctx.errPrint("applet not found: {s}", .{first});
    return 127;
}

fn printHelp(ctx: *Context) u8 {
    ctx.stdout.writeAll(help_text) catch return 1;
    ctx.stdout.writeAll("\nCompiled-in applets:\n") catch return 1;
    for (registry.applets) |applet| {
        ctx.stdout.print("  {s:<10} {s}\n", .{ applet.name, applet.summary }) catch return 1;
    }
    return 0;
}

fn installSymlinks(ctx: *Context, args: []const []const u8) u8 {
    var force = false;
    var relative = false;
    var custom_target: ?[]const u8 = null;
    var target_dir: ?[]const u8 = null;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--relative")) {
            relative = true;
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            custom_target = arg["--target=".len..];
        } else if (target_dir == null) {
            target_dir = arg;
        } else {
            ctx.errPrint("too many arguments for --install", .{});
            return 1;
        }
    }

    const dir_path = target_dir orelse {
        ctx.errPrint("usage: zbox --install [-f] [-r|--relative] [--target=PATH] <dir>", .{});
        return 1;
    };

    var exe_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const link_target: []const u8 = if (custom_target) |ct|
        ct
    else if (relative)
        "zbox"
    else blk: {
        const exe_len = std.process.executablePath(ctx.io, &exe_path_buf) catch |err| {
            ctx.errPrint("cannot determine executable path: {s}", .{fmt_mod.errorMessage(err)});
            return 1;
        };
        break :blk exe_path_buf[0..exe_len];
    };

    var dir = ctx.cwd.openDir(ctx.io, dir_path, .{}) catch |err| {
        ctx.errFile(dir_path, err);
        return 1;
    };
    defer dir.close(ctx.io);

    var status: u8 = 0;
    for (registry.applets) |applet| {
        if (force) {
            dir.deleteFile(ctx.io, applet.name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    ctx.errFile(applet.name, err);
                    status = 1;
                    continue;
                },
            };
        }
        dir.symLink(ctx.io, link_target, applet.name, .{}) catch |err| {
            ctx.errFile(applet.name, err);
            status = 1;
            continue;
        };
    }
    return status;
}

fn uninstallSymlinks(ctx: *Context, args: []const []const u8) u8 {
    if (args.len != 1) {
        ctx.errPrint("usage: zbox --uninstall <dir>", .{});
        return 1;
    }
    const dir_path = args[0];
    var dir = ctx.cwd.openDir(ctx.io, dir_path, .{}) catch |err| {
        ctx.errFile(dir_path, err);
        return 1;
    };
    defer dir.close(ctx.io);

    var status: u8 = 0;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (registry.applets) |applet| {
        const n = dir.readLink(ctx.io, applet.name, &link_buf) catch continue;
        const target = link_buf[0..n];
        if (!std.mem.eql(u8, std.fs.path.basename(target), "zbox")) continue;
        dir.deleteFile(ctx.io, applet.name) catch |err| {
            ctx.errFile(applet.name, err);
            status = 1;
        };
    }
    return status;
}

fn detectTermWidth() u16 {
    if (builtin.os.tag == .windows) return 80;
    var ws: std.posix.winsize = std.mem.zeroes(std.posix.winsize);
    const rc = std.posix.system.ioctl(std.posix.STDOUT_FILENO, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (rc == 0 and ws.col > 0) return ws.col;
    return 80;
}

test {
    _ = @import("fmt.zig");
    _ = @import("args.zig");
    _ = @import("ctx.zig");
    _ = @import("passwd.zig");
    _ = @import("hashsum.zig");
    _ = @import("regex.zig");
    _ = @import("registry.zig");
    if (build_options.enable_arch) _ = @import("applets/arch/main.zig");
    if (build_options.enable_awk) _ = @import("applets/awk/main.zig");
    if (build_options.enable_b2sum) _ = @import("applets/b2sum/main.zig");
    if (build_options.enable_base32) _ = @import("applets/base32/main.zig");
    if (build_options.enable_base64) _ = @import("applets/base64/main.zig");
    if (build_options.enable_basename) _ = @import("applets/basename/main.zig");
    if (build_options.enable_cal) _ = @import("applets/cal/main.zig");
    if (build_options.enable_cat) _ = @import("applets/cat/main.zig");
    if (build_options.enable_chgrp) _ = @import("applets/chgrp/main.zig");
    if (build_options.enable_chmod) _ = @import("applets/chmod/main.zig");
    if (build_options.enable_chown) _ = @import("applets/chown/main.zig");
    if (build_options.enable_chroot) _ = @import("applets/chroot/main.zig");
    if (build_options.enable_cksum) _ = @import("applets/cksum/main.zig");
    if (build_options.enable_clear) _ = @import("applets/clear/main.zig");
    if (build_options.enable_cmp) _ = @import("applets/cmp/main.zig");
    if (build_options.enable_column) _ = @import("applets/column/main.zig");
    if (build_options.enable_comm) _ = @import("applets/comm/main.zig");
    if (build_options.enable_cp) _ = @import("applets/cp/main.zig");
    if (build_options.enable_cut) _ = @import("applets/cut/main.zig");
    if (build_options.enable_date) _ = @import("applets/date/main.zig");
    if (build_options.enable_dd) _ = @import("applets/dd/main.zig");
    if (build_options.enable_df) _ = @import("applets/df/main.zig");
    if (build_options.enable_diff) _ = @import("applets/diff/main.zig");
    if (build_options.enable_dirname) _ = @import("applets/dirname/main.zig");
    if (build_options.enable_du) _ = @import("applets/du/main.zig");
    if (build_options.enable_echo) _ = @import("applets/echo/main.zig");
    if (build_options.enable_env) _ = @import("applets/env/main.zig");
    if (build_options.enable_expand) _ = @import("applets/expand/main.zig");
    if (build_options.enable_expr) _ = @import("applets/expr/main.zig");
    if (build_options.enable_factor) _ = @import("applets/factor/main.zig");
    if (build_options.enable_fallocate) _ = @import("applets/fallocate/main.zig");
    if (build_options.enable_false) _ = @import("applets/false/main.zig");
    if (build_options.enable_find) _ = @import("applets/find/main.zig");
    if (build_options.enable_flock) _ = @import("applets/flock/main.zig");
    if (build_options.enable_fmt) _ = @import("applets/fmt/main.zig");
    if (build_options.enable_fold) _ = @import("applets/fold/main.zig");
    if (build_options.enable_free) _ = @import("applets/free/main.zig");
    if (build_options.enable_getopt) _ = @import("applets/getopt/main.zig");
    if (build_options.enable_grep or build_options.enable_egrep or build_options.enable_fgrep) _ = @import("applets/grep/main.zig");
    if (build_options.enable_groups) _ = @import("applets/groups/main.zig");
    if (build_options.enable_gzip or build_options.enable_gunzip or build_options.enable_zcat) _ = @import("applets/gzip/main.zig");
    if (build_options.enable_head) _ = @import("applets/head/main.zig");
    if (build_options.enable_hexdump or build_options.enable_hd) _ = @import("applets/hexdump/main.zig");
    if (build_options.enable_hostid) _ = @import("applets/hostid/main.zig");
    if (build_options.enable_hostname) _ = @import("applets/hostname/main.zig");
    if (build_options.enable_id) _ = @import("applets/id/main.zig");
    if (build_options.enable_install) _ = @import("applets/install/main.zig");
    if (build_options.enable_join) _ = @import("applets/join/main.zig");
    if (build_options.enable_kill) _ = @import("applets/kill/main.zig");
    if (build_options.enable_killall) _ = @import("applets/killall/main.zig");
    if (build_options.enable_link) _ = @import("applets/link/main.zig");
    if (build_options.enable_ln) _ = @import("applets/ln/main.zig");
    if (build_options.enable_logname) _ = @import("applets/logname/main.zig");
    if (build_options.enable_ls or build_options.enable_dir or build_options.enable_vdir) _ = @import("applets/ls/main.zig");
    if (build_options.enable_mcookie) _ = @import("applets/mcookie/main.zig");
    if (build_options.enable_md5) _ = @import("applets/md5/main.zig");
    if (build_options.enable_md5sum) _ = @import("applets/md5sum/main.zig");
    if (build_options.enable_mkdir) _ = @import("applets/mkdir/main.zig");
    if (build_options.enable_mkfifo) _ = @import("applets/mkfifo/main.zig");
    if (build_options.enable_mknod) _ = @import("applets/mknod/main.zig");
    if (build_options.enable_mktemp) _ = @import("applets/mktemp/main.zig");
    if (build_options.enable_mv) _ = @import("applets/mv/main.zig");
    if (build_options.enable_nice) _ = @import("applets/nice/main.zig");
    if (build_options.enable_nl) _ = @import("applets/nl/main.zig");
    if (build_options.enable_nohup) _ = @import("applets/nohup/main.zig");
    if (build_options.enable_nproc) _ = @import("applets/nproc/main.zig");
    if (build_options.enable_od) _ = @import("applets/od/main.zig");
    if (build_options.enable_paste) _ = @import("applets/paste/main.zig");
    if (build_options.enable_patch) _ = @import("applets/patch/main.zig");
    if (build_options.enable_pathchk) _ = @import("applets/pathchk/main.zig");
    if (build_options.enable_pgrep or build_options.enable_pkill) _ = @import("applets/pgrep/main.zig");
    if (build_options.enable_pidof) _ = @import("applets/pidof/main.zig");
    if (build_options.enable_printenv) _ = @import("applets/printenv/main.zig");
    if (build_options.enable_printf) _ = @import("applets/printf/main.zig");
    if (build_options.enable_ps) _ = @import("applets/ps/main.zig");
    if (build_options.enable_pwd) _ = @import("applets/pwd/main.zig");
    if (build_options.enable_readlink) _ = @import("applets/readlink/main.zig");
    if (build_options.enable_realpath) _ = @import("applets/realpath/main.zig");
    if (build_options.enable_renice) _ = @import("applets/renice/main.zig");
    if (build_options.enable_rev) _ = @import("applets/rev/main.zig");
    if (build_options.enable_rm) _ = @import("applets/rm/main.zig");
    if (build_options.enable_rmdir) _ = @import("applets/rmdir/main.zig");
    if (build_options.enable_sed) _ = @import("applets/sed/main.zig");
    if (build_options.enable_seq) _ = @import("applets/seq/main.zig");
    if (build_options.enable_setsid) _ = @import("applets/setsid/main.zig");
    if (build_options.enable_sha1) _ = @import("applets/sha1/main.zig");
    if (build_options.enable_sha1sum) _ = @import("applets/sha1sum/main.zig");
    if (build_options.enable_sha224) _ = @import("applets/sha224/main.zig");
    if (build_options.enable_sha224sum) _ = @import("applets/sha224sum/main.zig");
    if (build_options.enable_sha256) _ = @import("applets/sha256/main.zig");
    if (build_options.enable_sha256sum) _ = @import("applets/sha256sum/main.zig");
    if (build_options.enable_sha384) _ = @import("applets/sha384/main.zig");
    if (build_options.enable_sha384sum) _ = @import("applets/sha384sum/main.zig");
    if (build_options.enable_sha512) _ = @import("applets/sha512/main.zig");
    if (build_options.enable_sha512sum) _ = @import("applets/sha512sum/main.zig");
    if (build_options.enable_shred) _ = @import("applets/shred/main.zig");
    if (build_options.enable_shuf) _ = @import("applets/shuf/main.zig");
    if (build_options.enable_sleep) _ = @import("applets/sleep/main.zig");
    if (build_options.enable_sort) _ = @import("applets/sort/main.zig");
    if (build_options.enable_split) _ = @import("applets/split/main.zig");
    if (build_options.enable_stat) _ = @import("applets/stat/main.zig");
    if (build_options.enable_strings) _ = @import("applets/strings/main.zig");
    if (build_options.enable_stty) _ = @import("applets/stty/main.zig");
    if (build_options.enable_sum) _ = @import("applets/sum/main.zig");
    if (build_options.enable_sync) _ = @import("applets/sync/main.zig");
    if (build_options.enable_tac) _ = @import("applets/tac/main.zig");
    if (build_options.enable_tail) _ = @import("applets/tail/main.zig");
    if (build_options.enable_tar) _ = @import("applets/tar/main.zig");
    if (build_options.enable_tee) _ = @import("applets/tee/main.zig");
    if (build_options.enable_test or build_options.enable_lbracket) _ = @import("applets/test/main.zig");
    if (build_options.enable_time) _ = @import("applets/time/main.zig");
    if (build_options.enable_timeout) _ = @import("applets/timeout/main.zig");
    if (build_options.enable_touch) _ = @import("applets/touch/main.zig");
    if (build_options.enable_tr) _ = @import("applets/tr/main.zig");
    if (build_options.enable_true) _ = @import("applets/true/main.zig");
    if (build_options.enable_truncate) _ = @import("applets/truncate/main.zig");
    if (build_options.enable_tsort) _ = @import("applets/tsort/main.zig");
    if (build_options.enable_tty) _ = @import("applets/tty/main.zig");
    if (build_options.enable_uname) _ = @import("applets/uname/main.zig");
    if (build_options.enable_unexpand) _ = @import("applets/unexpand/main.zig");
    if (build_options.enable_uniq) _ = @import("applets/uniq/main.zig");
    if (build_options.enable_unlink) _ = @import("applets/unlink/main.zig");
    if (build_options.enable_uptime) _ = @import("applets/uptime/main.zig");
    if (build_options.enable_watch) _ = @import("applets/watch/main.zig");
    if (build_options.enable_wc) _ = @import("applets/wc/main.zig");
    if (build_options.enable_which) _ = @import("applets/which/main.zig");
    if (build_options.enable_whoami) _ = @import("applets/whoami/main.zig");
    if (build_options.enable_xargs) _ = @import("applets/xargs/main.zig");
    if (build_options.enable_xxd) _ = @import("applets/xxd/main.zig");
    if (build_options.enable_xz or build_options.enable_unxz or build_options.enable_xzcat) _ = @import("applets/xz/main.zig");
    if (build_options.enable_yes) _ = @import("applets/yes/main.zig");
    if (build_options.enable_zstd or build_options.enable_unzstd or build_options.enable_zstdcat) _ = @import("applets/zstd/main.zig");
}
