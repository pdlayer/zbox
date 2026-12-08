const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "chmod",
    .summary = "change file mode bits",
    .run = run,
};

const help_text =
    \\Usage: chmod [OPTION]... MODE[,MODE]... FILE...
    \\  or:  chmod [OPTION]... OCTAL-MODE FILE...
    \\Change the mode of each FILE to MODE.
    \\
    \\  -f, --silent, --quiet  suppress most error messages
    \\  -R, --recursive        change files and directories recursively
    \\  -v, --verbose          output a diagnostic for every file processed
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const ModeSpec = union(enum) {
    octal: u32,
    symbolic: []const u8,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var recursive = false;
    var verbose = false;
    var quiet = false;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var opts_done = false;
    for (args) |arg| {
        if (!opts_done and std.mem.eql(u8, arg, "--")) {
            opts_done = true;
            continue;
        }
        // Note: symbolic modes like "-x", "-r", "-w" start with '-'!
        if (!opts_done and arg.len >= 2 and arg[0] == '-' and !looksLikeSymbolicMode(arg)) {
            if (std.mem.eql(u8, arg, "--help")) {
                ctx.stdout.writeAll(help_text) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "--version")) {
                ctx.stdout.print("chmod (zbox) {s}\n", .{build_options.version}) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "--recursive")) {
                recursive = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--verbose")) {
                verbose = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--silent") or std.mem.eql(u8, arg, "--quiet")) {
                quiet = true;
                continue;
            }
            if (arg[1] != '-') {
                var all_valid = true;
                for (arg[1..]) |ch| {
                    if (ch != 'R' and ch != 'v' and ch != 'f') {
                        all_valid = false;
                        break;
                    }
                }
                if (all_valid) {
                    for (arg[1..]) |ch| switch (ch) {
                        'R' => recursive = true,
                        'v' => verbose = true,
                        'f' => quiet = true,
                        else => unreachable,
                    };
                    continue;
                }
            }
            ctx.errPrint("invalid option: '{s}'", .{arg});
            return 1;
        }
        pos.append(ctx.allocator, arg) catch return 1;
        opts_done = true;
    }

    if (pos.items.len < 2) {
        if (!quiet) ctx.errPrint("missing operand", .{});
        return 1;
    }

    const mode_str = pos.items[0];
    const mode_spec = parseModeSpec(mode_str) orelse {
        ctx.errPrint("invalid mode: '{s}'", .{mode_str});
        return 1;
    };

    var status: u8 = 0;
    for (pos.items[1..]) |path| {
        if (!applyChmod(ctx, path, mode_spec, recursive, verbose, quiet)) {
            status = 1;
        }
    }
    return status;
}

fn looksLikeSymbolicMode(arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    for (arg[1..]) |ch| {
        switch (ch) {
            'r', 'w', 'x', 'X', 's', 't' => {},
            else => return false,
        }
    }
    return true;
}

fn parseModeSpec(s: []const u8) ?ModeSpec {
    if (s.len == 0) return null;
    var all_octal = true;
    for (s) |ch| {
        if (ch < '0' or ch > '7') {
            all_octal = false;
            break;
        }
    }
    if (all_octal) {
        const val = std.fmt.parseInt(u32, s, 8) catch return null;
        if (val > 0o7777) return null;
        return .{ .octal = val };
    }
    // Validate symbolic mode syntax by dry-running on a dummy mode.
    _ = evalSymbolic(s, 0o644, false) orelse return null;
    return .{ .symbolic = s };
}

pub fn evalSymbolic(spec: []const u8, current: u32, is_dir: bool) ?u32 {
    var mode = current & 0o7777;
    var clauses = std.mem.splitScalar(u8, spec, ',');
    while (clauses.next()) |clause| {
        if (clause.len == 0) return null;
        var i: usize = 0;

        var who_u = false;
        var who_g = false;
        var who_o = false;
        while (i < clause.len) : (i += 1) {
            switch (clause[i]) {
                'u' => who_u = true,
                'g' => who_g = true,
                'o' => who_o = true,
                'a' => {
                    who_u = true;
                    who_g = true;
                    who_o = true;
                },
                else => break,
            }
        }
        if (!who_u and !who_g and !who_o) {
            who_u = true;
            who_g = true;
            who_o = true;
        }

        if (i >= clause.len) return null;
        while (i < clause.len) {
            const op = clause[i];
            if (op != '+' and op != '-' and op != '=') return null;
            i += 1;

            var rwx: u32 = 0;
            var setuid = false;
            var setgid = false;
            var sticky = false;
            while (i < clause.len) : (i += 1) {
                switch (clause[i]) {
                    'r' => rwx |= 0o4,
                    'w' => rwx |= 0o2,
                    'x' => rwx |= 0o1,
                    'X' => {
                        if (is_dir or (mode & 0o111) != 0) rwx |= 0o1;
                    },
                    's' => {
                        if (who_u) setuid = true;
                        if (who_g) setgid = true;
                    },
                    't' => sticky = true,
                    '+', '-', '=' => break,
                    else => return null,
                }
            }

            var bits: u32 = 0;
            var mask: u32 = 0;
            if (who_u) {
                bits |= rwx << 6;
                mask |= 0o700;
            }
            if (who_g) {
                bits |= rwx << 3;
                mask |= 0o070;
            }
            if (who_o) {
                bits |= rwx;
                mask |= 0o007;
            }
            if (setuid) {
                bits |= 0o4000;
                mask |= 0o4000;
            }
            if (setgid) {
                bits |= 0o2000;
                mask |= 0o2000;
            }
            if (sticky) {
                bits |= 0o1000;
                mask |= 0o1000;
            }

            switch (op) {
                '+' => mode |= bits,
                '-' => mode &= ~bits,
                '=' => mode = (mode & ~mask) | bits,
                else => unreachable,
            }
        }
    }
    return mode;
}

fn applyChmod(ctx: *Context, path: []const u8, spec: ModeSpec, recursive: bool, verbose: bool, quiet: bool) bool {
    const st = ctx.cwd.statFile(ctx.io, path, .{ .follow_symlinks = false }) catch |err| {
        if (!quiet) ctx.errFile(path, err);
        return false;
    };

    if (st.kind == .sym_link) return true;

    const cur_mode: u32 = @backingInt(st.permissions);
    const new_mode: u32 = switch (spec) {
        .octal => |m| m,
        .symbolic => |s| evalSymbolic(s, cur_mode, st.kind == .directory) orelse return false,
    };

    chmodAt(ctx.cwd.handle, path, new_mode) catch |err| {
        if (!quiet) ctx.errFile(path, err);
        return false;
    };

    if (verbose) {
        ctx.stdout.print("mode of '{s}' changed to {o:0>4}\n", .{ path, new_mode }) catch return false;
    }

    var ok = true;
    if (recursive and st.kind == .directory) {
        var dir = ctx.cwd.openDir(ctx.io, path, .{ .iterate = true }) catch |err| {
            if (!quiet) ctx.errFile(path, err);
            return false;
        };
        defer dir.close(ctx.io);

        var it = dir.iterate();
        while (it.next(ctx.io) catch |err| {
            if (!quiet) ctx.errFile(path, err);
            return false;
        }) |entry| {
            const child = std.fs.path.join(ctx.allocator, &.{ path, entry.name }) catch return false;
            defer ctx.allocator.free(child);
            if (!applyChmod(ctx, child, spec, true, verbose, quiet)) ok = false;
        }
    }

    return ok;
}

fn chmodAt(dir_fd: std.posix.fd_t, path: []const u8, mode: u32) !void {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    while (true) {
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.fchmodat(dir_fd, path_z, mode)
        else
            std.posix.system.fchmodat(dir_fd, path_z, @intCast(mode), 0);

        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NOTDIR => return error.NotDir,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.InputOutput,
        }
    }
}

test "evalSymbolic computes expected mode bits" {
    try std.testing.expectEqual(@as(?u32, 0o744), evalSymbolic("u+x", 0o644, false));
    try std.testing.expectEqual(@as(?u32, 0o750), evalSymbolic("u+x,g=rx,o=", 0o644, false));
    try std.testing.expectEqual(@as(?u32, 0o600), evalSymbolic("go-rwx", 0o644, false));
    try std.testing.expectEqual(@as(?u32, 0o555), evalSymbolic("a=rX", 0o644, true));
}
