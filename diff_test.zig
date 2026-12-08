const std = @import("std");
const diff_options = @import("diff_options");

const BackendKind = enum {
    system,
    multicall, // busybox, toybox, or custom multicall path
    bin_dir, // directory of standalone binaries (e.g. chimerautils / GNU bin dir)
};

const Backend = struct {
    name: []const u8,
    kind: BackendKind,
    exe: []const u8, // empty for .system (uses applet name directly via PATH)
};

const ExecResult = struct {
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: ExecResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

const FixtureFn = *const fn (io: std.Io, dir: std.Io.Dir) anyerror!void;

const Case = struct {
    name: []const u8,
    applet: []const u8,
    args: []const []const u8,
    stdin: []const u8 = "",
    setup: ?FixtureFn = null,
    compare_fs: bool = false,
    expect_error: bool = false,
    expect_nonzero_silent: bool = false,
    normalize_ws: bool = false,
    unordered_tokens: bool = false,
    optional_ref: bool = false, // true only for GNU-only applets absent on BSD hosts (e.g. base32, arch)
};

fn runCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    argv: []const []const u8,
    stdin_data: []const u8,
) !ExecResult {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();
    try env_map.put("LC_ALL", "C");

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    if (child.stdin) |in_file| {
        if (stdin_data.len > 0) {
            in_file.writeStreamingAll(io, stdin_data) catch {};
        }
        in_file.close(io);
        child.stdin = null;
    }

    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer out_aw.deinit();
    var err_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer err_aw.deinit();

    var read_buf: [8192]u8 = undefined;
    if (child.stdout) |out_file| {
        var r = out_file.readerStreaming(io, &read_buf);
        _ = try r.interface.streamRemaining(&out_aw.writer);
    }
    if (child.stderr) |err_file| {
        var r = err_file.readerStreaming(io, &read_buf);
        _ = try r.interface.streamRemaining(&err_aw.writer);
    }

    const term = try child.wait(io);
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 255,
    };

    return .{
        .exit_code = code,
        .stdout = try out_aw.toOwnedSlice(),
        .stderr = try err_aw.toOwnedSlice(),
    };
}

fn findInPath(allocator: std.mem.Allocator, io: std.Io, exe_name: []const u8) !?[]u8 {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();
    const path_env = env_map.get("PATH") orelse return null;

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir_path| {
        if (dir_path.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir_path, exe_name });
        if (std.Io.Dir.cwd().statFile(io, candidate, .{})) |st| {
            if (st.kind == .file) return candidate;
        } else |_| {}
        allocator.free(candidate);
    }
    return null;
}

fn collectBackends(allocator: std.mem.Allocator, io: std.Io) !std.ArrayList(Backend) {
    var list: std.ArrayList(Backend) = .empty;
    errdefer list.deinit(allocator);

    const mode = diff_options.ref_mode;
    if (std.mem.eql(u8, mode, "system")) {
        try list.append(allocator, .{ .name = "system", .kind = .system, .exe = "" });
        return list;
    }
    if (std.mem.eql(u8, mode, "busybox")) {
        const p = (try findInPath(allocator, io, "busybox")) orelse return error.ReferenceNotFound;
        try list.append(allocator, .{ .name = "busybox", .kind = .multicall, .exe = p });
        return list;
    }
    if (std.mem.eql(u8, mode, "toybox")) {
        const p = (try findInPath(allocator, io, "toybox")) orelse return error.ReferenceNotFound;
        try list.append(allocator, .{ .name = "toybox", .kind = .multicall, .exe = p });
        return list;
    }
    if (!std.mem.eql(u8, mode, "auto")) {
        // Explicit path: either a directory of standalone binaries or a multicall executable.
        const copy = try allocator.dupe(u8, mode);
        const st = std.Io.Dir.cwd().statFile(io, copy, .{}) catch {
            try list.append(allocator, .{ .name = copy, .kind = .multicall, .exe = copy });
            return list;
        };
        const kind: BackendKind = if (st.kind == .directory) .bin_dir else .multicall;
        try list.append(allocator, .{ .name = copy, .kind = kind, .exe = copy });
        return list;
    }

    // auto: always include system, plus busybox and toybox if present in PATH.
    try list.append(allocator, .{ .name = "system", .kind = .system, .exe = "" });
    if (try findInPath(allocator, io, "busybox")) |p| {
        try list.append(allocator, .{ .name = "busybox", .kind = .multicall, .exe = p });
    }
    if (try findInPath(allocator, io, "toybox")) |p| {
        try list.append(allocator, .{ .name = "toybox", .kind = .multicall, .exe = p });
    }
    return list;
}

fn freeBackends(allocator: std.mem.Allocator, list: *std.ArrayList(Backend)) void {
    for (list.items) |b| {
        if (b.kind != .system) allocator.free(b.exe);
    }
    list.deinit(allocator);
}

fn compareDirs(allocator: std.mem.Allocator, io: std.Io, a: std.Io.Dir, b: std.Io.Dir) !void {
    const a_list = try collectTree(allocator, io, a, "");
    defer freeTree(allocator, a_list);
    const b_list = try collectTree(allocator, io, b, "");
    defer freeTree(allocator, b_list);

    try std.testing.expectEqual(a_list.len, b_list.len);
    for (a_list, b_list) |ea, eb| {
        try std.testing.expectEqualStrings(ea.rel_path, eb.rel_path);
        try std.testing.expectEqual(ea.kind, eb.kind);
        try std.testing.expectEqual(ea.mode, eb.mode);
        if (ea.kind != .directory) {
            try std.testing.expectEqual(ea.nlink, eb.nlink);
            try std.testing.expectEqual(ea.link_group, eb.link_group);
        }
        try std.testing.expectEqualStrings(ea.payload, eb.payload);
    }
}

const TreeNode = struct {
    rel_path: []u8,
    kind: std.Io.File.Kind,
    mode: u32,
    nlink: u64,
    link_group: usize, // canonical group ID for shared inodes (verifies hard links!)
    payload: []u8, // file contents or symlink target
};

fn freeTree(allocator: std.mem.Allocator, nodes: []TreeNode) void {
    for (nodes) |n| {
        allocator.free(n.rel_path);
        allocator.free(n.payload);
    }
    allocator.free(nodes);
}

fn collectTree(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, prefix: []const u8) ![]TreeNode {
    var list: std.ArrayList(TreeNode) = .empty;
    errdefer {
        for (list.items) |n| {
            allocator.free(n.rel_path);
            allocator.free(n.payload);
        }
        list.deinit(allocator);
    }

    var raw_inodes: std.ArrayList(u64) = .empty;
    defer raw_inodes.deinit(allocator);

    try walkTree(allocator, io, dir, prefix, &list, &raw_inodes);

    const idx_buf = try allocator.alloc(usize, list.items.len);
    defer allocator.free(idx_buf);
    for (idx_buf, 0..) |*slot, i| slot.* = i;

    const SortCtx = struct { items: []const TreeNode };
    std.mem.sort(usize, idx_buf, SortCtx{ .items = list.items }, struct {
        fn lessThan(sc: SortCtx, x: usize, y: usize) bool {
            return std.mem.order(u8, sc.items[x].rel_path, sc.items[y].rel_path) == .lt;
        }
    }.lessThan);

    var sorted = try allocator.alloc(TreeNode, list.items.len);
    var ino_to_group: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer ino_to_group.deinit(allocator);
    var next_group: usize = 1;

    for (idx_buf, 0..) |orig_i, out_i| {
        sorted[out_i] = list.items[orig_i];
        const ino = raw_inodes.items[orig_i];
        if (sorted[out_i].kind != .directory) {
            const gop = try ino_to_group.getOrPut(allocator, ino);
            if (!gop.found_existing) {
                gop.value_ptr.* = next_group;
                next_group += 1;
            }
            sorted[out_i].link_group = gop.value_ptr.*;
        }
    }
    list.deinit(allocator);
    return sorted;
}

fn walkTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    out: *std.ArrayList(TreeNode),
    inodes: *std.ArrayList(u64),
) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const rel = if (prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fs.path.join(allocator, &.{ prefix, entry.name });
        errdefer allocator.free(rel);

        const st = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        var payload: []u8 = try allocator.dupe(u8, "");
        errdefer allocator.free(payload);

        if (st.kind == .file) {
            allocator.free(payload);
            var f = try dir.openFile(io, entry.name, .{});
            defer f.close(io);
            var rbuf: [4096]u8 = undefined;
            var fr = f.reader(io, &rbuf);
            var aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer aw.deinit();
            _ = try fr.interface.streamRemaining(&aw.writer);
            payload = try aw.toOwnedSlice();
        } else if (st.kind == .sym_link) {
            allocator.free(payload);
            var lbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const n = try dir.readLink(io, entry.name, &lbuf);
            payload = try allocator.dupe(u8, lbuf[0..n]);
        }

        try out.append(allocator, .{
            .rel_path = rel,
            .kind = st.kind,
            .mode = if (st.kind == .sym_link) 0 else (@backingInt(st.permissions) & 0o7777),
            .nlink = st.nlink,
            .link_group = 0,
            .payload = payload,
        });
        try inodes.append(allocator, st.inode);

        if (st.kind == .directory) {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try walkTree(allocator, io, sub, rel, out, inodes);
        }
    }
}

const CaseOutcome = enum { passed, skipped };

fn runCase(allocator: std.mem.Allocator, io: std.Io, zbox_bin: []const u8, backend: Backend, c: Case) !CaseOutcome {
    var zbox_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer zbox_tmp.cleanup();
    var ref_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ref_tmp.cleanup();

    if (c.setup) |setup_fn| {
        try setup_fn(io, zbox_tmp.dir);
        try setup_fn(io, ref_tmp.dir);
    }

    var zbox_argv: std.ArrayList([]const u8) = .empty;
    defer zbox_argv.deinit(allocator);
    try zbox_argv.append(allocator, zbox_bin);
    try zbox_argv.append(allocator, c.applet);
    try zbox_argv.appendSlice(allocator, c.args);

    var ref_argv: std.ArrayList([]const u8) = .empty;
    defer ref_argv.deinit(allocator);
    var bin_dir_exe: ?[]u8 = null;
    defer if (bin_dir_exe) |p| allocator.free(p);
    switch (backend.kind) {
        .system => try ref_argv.append(allocator, c.applet),
        .multicall => {
            try ref_argv.append(allocator, backend.exe);
            try ref_argv.append(allocator, c.applet);
        },
        .bin_dir => {
            bin_dir_exe = try std.fs.path.join(allocator, &.{ backend.exe, c.applet });
            try ref_argv.append(allocator, bin_dir_exe.?);
        },
    }
    try ref_argv.appendSlice(allocator, c.args);

    const zres = try runCommand(allocator, io, zbox_tmp.dir, zbox_argv.items, c.stdin);
    defer zres.deinit(allocator);

    const ref_dir = if (c.compare_fs) ref_tmp.dir else zbox_tmp.dir;
    const rres = runCommand(allocator, io, ref_dir, ref_argv.items, c.stdin) catch |err| switch (err) {
        error.FileNotFound => {
            if (!c.optional_ref) {
                std.debug.print("[diff:{s}] FAIL {s}: required reference applet '{s}' not found\n", .{
                    backend.name, c.name, c.applet,
                });
                return error.ReferenceAppletMissing;
            }
            return .skipped;
        },
        else => return err,
    };
    defer rres.deinit(allocator);

    if (c.expect_nonzero_silent) {
        if (zres.exit_code == 0 or rres.exit_code == 0) {
            std.debug.print("[diff:{s}] {s}: expected non-zero exit (zbox={d}, ref={d})\n", .{
                backend.name, c.name, zres.exit_code, rres.exit_code,
            });
            return error.DiffMismatch;
        }
        return .passed;
    }

    if (c.expect_error) {
        if (zres.exit_code == 0 or rres.exit_code == 0) {
            std.debug.print("[diff:{s}] {s}: expected non-zero exit (zbox={d}, ref={d})\n", .{
                backend.name, c.name, zres.exit_code, rres.exit_code,
            });
            return error.DiffMismatch;
        }
        try std.testing.expect(zres.stderr.len > 0);
        return .passed;
    }

    if (zres.exit_code != rres.exit_code) {
        std.debug.print("[diff:{s}] {s}: exit code mismatch (zbox={d}, ref={d})\nzbox stderr: {s}\nref stderr: {s}\n", .{
            backend.name, c.name, zres.exit_code, rres.exit_code, zres.stderr, rres.stderr,
        });
        return error.DiffMismatch;
    }

    const stdout_matches = if (c.unordered_tokens)
        try equalUnorderedTokens(allocator, zres.stdout, rres.stdout)
    else if (c.normalize_ws)
        equalNormalizedWs(zres.stdout, rres.stdout)
    else
        std.mem.eql(u8, zres.stdout, rres.stdout);

    if (!stdout_matches) {
        std.debug.print("[diff:{s}] {s}: stdout mismatch\n--- zbox ---\n{s}\n--- {s} ---\n{s}\n", .{
            backend.name, c.name, zres.stdout, backend.name, rres.stdout,
        });
        return error.DiffMismatch;
    }

    if (c.compare_fs) {
        try compareDirs(allocator, io, zbox_tmp.dir, ref_tmp.dir);
    }
    return .passed;
}

fn equalUnorderedTokens(allocator: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    var ta: std.ArrayList([]const u8) = .empty;
    defer ta.deinit(allocator);
    var tb: std.ArrayList([]const u8) = .empty;
    defer tb.deinit(allocator);

    var ita = std.mem.tokenizeAny(u8, a, " \t\r\n");
    while (ita.next()) |t| try ta.append(allocator, t);
    var itb = std.mem.tokenizeAny(u8, b, " \t\r\n");
    while (itb.next()) |t| try tb.append(allocator, t);

    if (ta.items.len != tb.items.len) return false;
    const less = struct {
        fn cmp(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.cmp;
    std.mem.sort([]const u8, ta.items, {}, less);
    std.mem.sort([]const u8, tb.items, {}, less);
    for (ta.items, tb.items) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn equalNormalizedWs(a: []const u8, b: []const u8) bool {
    var la = std.mem.splitScalar(u8, a, '\n');
    var lb = std.mem.splitScalar(u8, b, '\n');
    while (true) {
        const sa = la.next();
        const sb = lb.next();
        if (sa == null and sb == null) return true;
        if (sa == null or sb == null) return false;
        var ta = std.mem.tokenizeAny(u8, sa.?, " \t");
        var tb = std.mem.tokenizeAny(u8, sb.?, " \t");
        while (true) {
            const wa = ta.next();
            const wb = tb.next();
            if (wa == null and wb == null) break;
            if (wa == null or wb == null) return false;
            if (!std.mem.eql(u8, wa.?, wb.?)) return false;
        }
    }
}

fn setupSampleFiles(io: std.Io, dir: std.Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "alpha\nbeta\ngamma\n" });
    try dir.writeFile(io, .{ .sub_path = "b.txt", .data = "delta\nepsilon\n" });
    try dir.writeFile(io, .{ .sub_path = ".hidden", .data = "secret\n" });
    try dir.createDirPath(io, "sub/nested");
    try dir.writeFile(io, .{ .sub_path = "sub/nested/f.txt", .data = "inside\n" });
    try dir.symLink(io, "a.txt", "link.txt", .{});
}

fn setupEmptyDirs(io: std.Io, dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "p/q/r");
}

const cases = [_]Case{
    // true / false
    .{ .name = "true", .applet = "true", .args = &.{} },
    .{ .name = "false", .applet = "false", .args = &.{} },

    // echo
    .{ .name = "echo plain", .applet = "echo", .args = &.{ "hello", "world" } },
    .{ .name = "echo -n", .applet = "echo", .args = &.{ "-n", "hello" } },

    // cat
    .{ .name = "cat stdin", .applet = "cat", .args = &.{}, .stdin = "line1\nline2\n" },
    .{ .name = "cat -n", .applet = "cat", .args = &.{"-n"}, .stdin = "a\n\nb\n" },
    .{ .name = "cat -b", .applet = "cat", .args = &.{"-b"}, .stdin = "a\n\nb\n" },
    .{ .name = "cat -s", .applet = "cat", .args = &.{"-s"}, .stdin = "a\n\n\n\nb\n" },
    .{ .name = "cat files", .applet = "cat", .args = &.{ "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "cat missing", .applet = "cat", .args = &.{"nope.txt"}, .expect_error = true },

    // wc
    .{ .name = "wc -l file", .applet = "wc", .args = &.{ "-l", "a.txt" }, .setup = setupSampleFiles, .normalize_ws = true },
    .{ .name = "wc -w file", .applet = "wc", .args = &.{ "-w", "a.txt" }, .setup = setupSampleFiles, .normalize_ws = true },
    .{ .name = "wc -c file", .applet = "wc", .args = &.{ "-c", "a.txt" }, .setup = setupSampleFiles, .normalize_ws = true },

    // head / tail
    .{ .name = "head -n 2", .applet = "head", .args = &.{ "-n", "2" }, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "head -c 5", .applet = "head", .args = &.{ "-c", "5" }, .stdin = "abcdefghi\n" },
    .{ .name = "head multi", .applet = "head", .args = &.{ "-n", "1", "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "tail -n 2", .applet = "tail", .args = &.{ "-n", "2" }, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "tail -n +3", .applet = "tail", .args = &.{ "-n", "+3" }, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "tail -c 4", .applet = "tail", .args = &.{ "-c", "4" }, .stdin = "abcdef\n" },

    // ls (comprehensive: -1, -a1, -A1, -r1, -F1, -d1, -S1, -R1, error)
    .{ .name = "ls -1", .applet = "ls", .args = &.{"-1"}, .setup = setupSampleFiles },
    .{ .name = "ls -a1", .applet = "ls", .args = &.{"-a1"}, .setup = setupSampleFiles },
    .{ .name = "ls -A1", .applet = "ls", .args = &.{"-A1"}, .setup = setupSampleFiles },
    .{ .name = "ls -r1", .applet = "ls", .args = &.{"-r1"}, .setup = setupSampleFiles },
    .{ .name = "ls -F1", .applet = "ls", .args = &.{"-F1"}, .setup = setupSampleFiles },
    .{ .name = "ls -d1", .applet = "ls", .args = &.{ "-d1", "sub" }, .setup = setupSampleFiles },
    .{ .name = "ls -S1", .applet = "ls", .args = &.{ "-S1", "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "ls -R1", .applet = "ls", .args = &.{ "-R1", "sub", "sub/nested" }, .setup = setupSampleFiles },
    .{ .name = "ls missing", .applet = "ls", .args = &.{"no-such-file"}, .expect_error = true },

    // tee
    .{ .name = "tee file", .applet = "tee", .args = &.{"out.txt"}, .stdin = "tee data\n", .compare_fs = true },
    .{ .name = "tee -a", .applet = "tee", .args = &.{ "-a", "a.txt" }, .stdin = "more\n", .setup = setupSampleFiles, .compare_fs = true },

    // uniq
    .{ .name = "uniq default", .applet = "uniq", .args = &.{}, .stdin = "a\na\nb\nc\nc\nc\n" },
    .{ .name = "uniq -d", .applet = "uniq", .args = &.{"-d"}, .stdin = "a\na\nb\nc\nc\n" },
    .{ .name = "uniq -u", .applet = "uniq", .args = &.{"-u"}, .stdin = "a\na\nb\nc\nc\n" },
    .{ .name = "uniq -i", .applet = "uniq", .args = &.{"-i"}, .stdin = "Foo\nfoo\nbar\n" },

    // sort
    .{ .name = "sort basic", .applet = "sort", .args = &.{}, .stdin = "c\na\nb\n" },
    .{ .name = "sort -r", .applet = "sort", .args = &.{"-r"}, .stdin = "c\na\nb\n" },
    .{ .name = "sort -n", .applet = "sort", .args = &.{"-n"}, .stdin = "10\n2\n1\n20\n" },
    .{ .name = "sort -u", .applet = "sort", .args = &.{"-u"}, .stdin = "b\na\nb\na\n" },
    .{ .name = "sort -t: -k2,2n", .applet = "sort", .args = &.{ "-t", ":", "-k", "2,2n" }, .stdin = "x:10\ny:2\nz:1\n" },

    // cut
    .{ .name = "cut -b", .applet = "cut", .args = &.{ "-b", "1-3,5" }, .stdin = "abcdef\n123456\n" },
    .{ .name = "cut -d: -f1,3", .applet = "cut", .args = &.{ "-d", ":", "-f", "1,3" }, .stdin = "a:b:c\nplain\n1:2:3\n" },
    .{ .name = "cut -d: -f2 -s", .applet = "cut", .args = &.{ "-d", ":", "-f", "2", "-s" }, .stdin = "a:b:c\nplain\n1:2:3\n" },

    // tr
    .{ .name = "tr a-z A-Z", .applet = "tr", .args = &.{ "a-z", "A-Z" }, .stdin = "hello 123\n" },
    .{ .name = "tr -d digits", .applet = "tr", .args = &.{ "-d", "0-9" }, .stdin = "a1b2c3\n" },
    .{ .name = "tr -s space", .applet = "tr", .args = &.{ "-s", " " }, .stdin = "a   b    c\n" },
    .{ .name = "tr classes", .applet = "tr", .args = &.{ "[:lower:]", "[:upper:]" }, .stdin = "zig 0.17\n" },

    // file ops (with full FS tree comparison)
    .{ .name = "mkdir -p", .applet = "mkdir", .args = &.{ "-p", "d1/d2/d3" }, .compare_fs = true },
    .{ .name = "rmdir -p", .applet = "rmdir", .args = &.{ "-p", "p/q/r" }, .setup = setupEmptyDirs, .compare_fs = true },
    .{ .name = "touch create", .applet = "touch", .args = &.{"new.txt"}, .compare_fs = true },
    .{ .name = "touch -c", .applet = "touch", .args = &.{ "-c", "nope.txt" }, .compare_fs = true },
    .{ .name = "rm -rf", .applet = "rm", .args = &.{ "-rf", "sub", "missing" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "cp file", .applet = "cp", .args = &.{ "a.txt", "copy.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "cp -r", .applet = "cp", .args = &.{ "-r", "sub", "sub_copy" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "mv file", .applet = "mv", .args = &.{ "a.txt", "moved.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "ln -s", .applet = "ln", .args = &.{ "-s", "a.txt", "sym2.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "ln hard", .applet = "ln", .args = &.{ "a.txt", "hard.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "readlink", .applet = "readlink", .args = &.{"link.txt"}, .setup = setupSampleFiles },

    // paths & generators
    .{ .name = "basename path", .applet = "basename", .args = &.{"/usr/local/bin/zbox"} },
    .{ .name = "basename suffix", .applet = "basename", .args = &.{ "/a/b/foo.txt", ".txt" } },
    .{ .name = "basename root", .applet = "basename", .args = &.{"///"} },
    .{ .name = "dirname path", .applet = "dirname", .args = &.{"/usr/local/bin/zbox"} },
    .{ .name = "dirname root", .applet = "dirname", .args = &.{"/"} },
    .{ .name = "dirname rel", .applet = "dirname", .args = &.{"file.txt"} },
    .{ .name = "seq simple", .applet = "seq", .args = &.{"5"} },
    .{ .name = "seq step", .applet = "seq", .args = &.{ "1", "2", "9" } },
    .{ .name = "seq reverse", .applet = "seq", .args = &.{ "5", "-1", "1" } },
    .{ .name = "seq -w -s", .applet = "seq", .args = &.{ "-w", "-s", ",", "8", "10" } },
    .{ .name = "sleep 0", .applet = "sleep", .args = &.{"0"} },

    // env & system
    .{ .name = "printenv LC_ALL", .applet = "printenv", .args = &.{"LC_ALL"} },
    .{ .name = "printenv missing", .applet = "printenv", .args = &.{"ZBOX_DEFINITELY_UNSET_VAR"} },
    .{ .name = "env -i", .applet = "env", .args = &.{ "-i", "ZBOX_TEST=42" } },
    .{ .name = "uname -s", .applet = "uname", .args = &.{"-s"} },
    .{ .name = "uname -m", .applet = "uname", .args = &.{"-m"} },
    .{ .name = "uname -r", .applet = "uname", .args = &.{"-r"} },
    .{ .name = "uname -n", .applet = "uname", .args = &.{"-n"} },
    .{ .name = "hostname", .applet = "hostname", .args = &.{} },
    .{ .name = "whoami", .applet = "whoami", .args = &.{} },
    .{ .name = "id -u", .applet = "id", .args = &.{"-u"} },
    .{ .name = "id -g", .applet = "id", .args = &.{"-g"} },
    .{ .name = "id -un", .applet = "id", .args = &.{"-un"} },
    .{ .name = "id -gn", .applet = "id", .args = &.{"-gn"} },
    .{ .name = "nproc", .applet = "nproc", .args = &.{} },
    .{ .name = "chmod octal", .applet = "chmod", .args = &.{ "755", "a.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "chmod symbolic", .applet = "chmod", .args = &.{ "u+x,go-w", "a.txt" }, .setup = setupSampleFiles, .compare_fs = true },

    // hashes & encoding
    .{ .name = "md5sum file", .applet = "md5sum", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha1sum file", .applet = "sha1sum", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha256sum file", .applet = "sha256sum", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha512sum file", .applet = "sha512sum", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "md5 bsd file", .applet = "md5", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha1 bsd file", .applet = "sha1", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha256 bsd file", .applet = "sha256", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "sha512 bsd file", .applet = "sha512", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "cksum file", .applet = "cksum", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "base64 encode", .applet = "base64", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "base64 decode", .applet = "base64", .args = &.{"-d"}, .stdin = "YWxwaGEKYmV0YQpnYW1tYQo=\n" },
    .{ .name = "base32 encode", .applet = "base32", .args = &.{"a.txt"}, .setup = setupSampleFiles, .optional_ref = true },
    .{ .name = "base32 decode", .applet = "base32", .args = &.{"-d"}, .stdin = "MZXW6YTBOI======\n", .optional_ref = true },

    // fs & metadata
    .{ .name = "pwd -P", .applet = "pwd", .args = &.{"-P"} },
    .{ .name = "realpath existing", .applet = "realpath", .args = &.{"a.txt"}, .setup = setupSampleFiles },
    .{ .name = "mkfifo", .applet = "mkfifo", .args = &.{"myfifo"}, .compare_fs = true },
    .{ .name = "truncate -s", .applet = "truncate", .args = &.{ "-s", "32", "a.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "unlink file", .applet = "unlink", .args = &.{"a.txt"}, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "kill -l 9", .applet = "kill", .args = &.{ "-l", "9" } },
    .{ .name = "tty -s pipe", .applet = "tty", .args = &.{"-s"} },

    // shell-critical (thorough test/[ and printf coverage)
    .{ .name = "test empty", .applet = "test", .args = &.{} },
    .{ .name = "test non-empty str", .applet = "test", .args = &.{"hello"} },
    .{ .name = "test -z empty", .applet = "test", .args = &.{ "-z", "" } },
    .{ .name = "test -z non-empty", .applet = "test", .args = &.{ "-z", "x" } },
    .{ .name = "test -n non-empty", .applet = "test", .args = &.{ "-n", "x" } },
    .{ .name = "test -e file", .applet = "test", .args = &.{ "-e", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -f true", .applet = "test", .args = &.{ "-f", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -d true", .applet = "test", .args = &.{ "-d", "sub" }, .setup = setupSampleFiles },
    .{ .name = "test -d false", .applet = "test", .args = &.{ "-d", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -L symlink", .applet = "test", .args = &.{ "-L", "link.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -s non-empty", .applet = "test", .args = &.{ "-s", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -r readable", .applet = "test", .args = &.{ "-r", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test ! false", .applet = "test", .args = &.{ "!", "-d", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "test -a compound", .applet = "test", .args = &.{ "5", "-gt", "2", "-a", "2", "-lt", "5" } },
    .{ .name = "test -o compound", .applet = "test", .args = &.{ "1", "-eq", "2", "-o", "3", "-ge", "3" } },
    .{ .name = "test parens", .applet = "test", .args = &.{ "(", "a", "!=", "b", ")" } },
    .{ .name = "test int -ne", .applet = "test", .args = &.{ "3", "-ne", "4" } },
    .{ .name = "test int -le", .applet = "test", .args = &.{ "4", "-le", "4" } },
    .{ .name = "[ eq true", .applet = "[", .args = &.{ "abc", "=", "abc", "]" } },
    .{ .name = "[ missing ]", .applet = "[", .args = &.{ "abc", "=", "abc" }, .expect_error = true },
    .{ .name = "printf fmt", .applet = "printf", .args = &.{ "%s:%04d:%x\\n", "id", "7", "255" } },
    .{ .name = "printf recycle", .applet = "printf", .args = &.{ "[%s]\\n", "a", "b", "c" } },
    .{ .name = "printf flags", .applet = "printf", .args = &.{ "%-5s|%+d|%#x|%o|%%\\n", "hi", "42", "26", "64" } },
    .{ .name = "printf %b", .applet = "printf", .args = &.{ "%b", "a\\tb\\nc\\cignored" } },
    .{ .name = "printf float", .applet = "printf", .args = &.{ "%.2f\\n", "3.14159" } },
    .{ .name = "printf missing args", .applet = "printf", .args = &.{"%s:%d\\n"} },
    .{ .name = "printf star width", .applet = "printf", .args = &.{ "%*d\\n", "5", "9" } },
    .{ .name = "date -u +%Y-%m-%d", .applet = "date", .args = &.{ "-u", "+%Y-%m-%d" } },
    .{ .name = "timeout ok", .applet = "timeout", .args = &.{ "5", "true" } },
    .{ .name = "groups", .applet = "groups", .args = &.{}, .unordered_tokens = true },
    .{ .name = "arch", .applet = "arch", .args = &.{}, .optional_ref = true },

    // Phase 5+6: grep / regex edge cases
    .{ .name = "grep basic", .applet = "grep", .args = &.{"beta"}, .stdin = "alpha\nbeta\ngamma\n" },
    .{ .name = "grep -in", .applet = "grep", .args = &.{ "-in", "BETA" }, .stdin = "alpha\nbeta\ngamma\n" },
    .{ .name = "grep -v", .applet = "grep", .args = &.{ "-v", "beta" }, .stdin = "alpha\nbeta\ngamma\n" },
    .{ .name = "grep -c", .applet = "grep", .args = &.{ "-c", "a" }, .stdin = "alpha\nbeta\nxyz\n" },
    .{ .name = "grep -E alt", .applet = "grep", .args = &.{ "-E", "alpha|gamma" }, .stdin = "alpha\nbeta\ngamma\n" },
    .{ .name = "grep -F literal", .applet = "grep", .args = &.{ "-F", "a.b" }, .stdin = "axb\na.b\n" },
    .{ .name = "grep -w", .applet = "grep", .args = &.{ "-w", "foo" }, .stdin = "foobar\nfoo bar\n" },
    .{ .name = "grep -o", .applet = "grep", .args = &.{ "-o", "[0-9][0-9]" }, .stdin = "a12b34c\n" },
    .{ .name = "grep backref", .applet = "grep", .args = &.{"\\([a-z]\\)\\1"}, .stdin = "abc\nabbc\nxyz\n" },
    .{ .name = "grep bracket ] first", .applet = "grep", .args = &.{"[]a]"}, .stdin = "x\n]\na\nb\n" },
    .{ .name = "grep bracket ^] first", .applet = "grep", .args = &.{"[^]a]"}, .stdin = "]\na\nb\n" },
    .{ .name = "grep bracket class-dash", .applet = "grep", .args = &.{ "-E", "^[[:alpha:]-]+$" }, .stdin = "foo-bar\nfoo1\n" },
    .{ .name = "grep BRE literal ^", .applet = "grep", .args = &.{"a^b"}, .stdin = "a^b\nab\n" },
    .{ .name = "grep leftmost-longest", .applet = "grep", .args = &.{ "-Eo", "a|ab" }, .stdin = "ab\n" },
    .{ .name = "grep no match", .applet = "grep", .args = &.{"zzz"}, .stdin = "alpha\n" },
    .{ .name = "egrep alt", .applet = "egrep", .args = &.{"^(alpha|gamma)$"}, .stdin = "alpha\nbeta\ngamma\n" },
    .{ .name = "fgrep dot", .applet = "fgrep", .args = &.{"a.b"}, .stdin = "axb\na.b\n" },

    // Phase 5+6: sed (hold space, N/D/P, &, $, -n p, empty s///g)
    .{ .name = "sed s///g", .applet = "sed", .args = &.{"s/a/X/g"}, .stdin = "banana\n" },
    .{ .name = "sed empty s/x*/-/g", .applet = "sed", .args = &.{"s/x*/-/g"}, .stdin = "abc\n" },
    .{ .name = "sed empty s/a*/-/g", .applet = "sed", .args = &.{"s/a*/-/g"}, .stdin = "ab\n" },
    .{ .name = "sed & replacement", .applet = "sed", .args = &.{"s/[a-z][a-z]*/[&]/g"}, .stdin = "foo bar\n" },
    .{ .name = "sed -n 2p", .applet = "sed", .args = &.{ "-n", "2p" }, .stdin = "one\ntwo\nthree\n" },
    .{ .name = "sed -n $p", .applet = "sed", .args = &.{ "-n", "$p" }, .stdin = "one\ntwo\nthree\n" },
    .{ .name = "sed -n s///p", .applet = "sed", .args = &.{ "-n", "s/two/TWO/p" }, .stdin = "one\ntwo\nthree\n" },
    .{ .name = "sed 2d", .applet = "sed", .args = &.{"2d"}, .stdin = "one\ntwo\nthree\n" },
    .{ .name = "sed -E capture", .applet = "sed", .args = &.{ "-E", "s/([a-z]+)=([0-9]+)/\\2:\\1/" }, .stdin = "foo=42\n" },
    .{ .name = "sed y///", .applet = "sed", .args = &.{"y/abc/XYZ/"}, .stdin = "abracadabra\n" },
    .{ .name = "sed range d", .applet = "sed", .args = &.{"2,3d"}, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "sed hold reverse", .applet = "sed", .args = &.{"1!G;h;$!d"}, .stdin = "1\n2\n3\n" },
    .{ .name = "sed N join pairs", .applet = "sed", .args = &.{"N;s/\\n/ /"}, .stdin = "a\nb\nc\nd\n" },
    .{ .name = "sed -n N;P", .applet = "sed", .args = &.{ "-n", "N;P" }, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "sed $!{N;D;} last line", .applet = "sed", .args = &.{"$!{N;D;}"}, .stdin = "1\n2\n3\n" },

    // Phase 5+6: awk (%.6g, leading ws, $0 rebuild, substr, uninit, getline)
    .{ .name = "awk print $2", .applet = "awk", .args = &.{"{ print $2, $1 }"}, .stdin = "one two\nthree four\n" },
    .{ .name = "awk leading spaces", .applet = "awk", .args = &.{"{ print NF, $1, $2 }"}, .stdin = "   foo\t bar  \n" },
    .{ .name = "awk $0 rebuild", .applet = "awk", .args = &.{"BEGIN { OFS=\":\" } { $2=\"X\"; print $0 }"}, .stdin = "a b c\n" },
    .{ .name = "awk OFMT %.6g", .applet = "awk", .args = &.{"BEGIN { print 1.23456789, 1000000, 0.0000123, 1.500 }"} },
    .{ .name = "awk substr 1-based", .applet = "awk", .args = &.{"BEGIN { print substr(\"abcd\", 2, 2), substr(\"abcd\", 0, 2), substr(\"abcd\", 3) }"} },
    .{ .name = "awk uninit vars", .applet = "awk", .args = &.{"BEGIN { print (x == 0), (x == \"\"), x + 5, \"[\" x \"]\" }"} },
    .{ .name = "awk getline var", .applet = "awk", .args = &.{"{ getline nx; print $0 \"|\" nx }"}, .stdin = "1\n2\n3\n4\n" },
    .{ .name = "awk getline < file", .applet = "awk", .args = &.{"BEGIN { while ((getline l < \"a.txt\") > 0) print l }"}, .setup = setupSampleFiles },
    .{ .name = "awk -F:", .applet = "awk", .args = &.{ "-F:", "{ print $1, $3 }" }, .stdin = "root:x:0\nuser:x:1000\n" },
    .{ .name = "awk sum END", .applet = "awk", .args = &.{"{ s += $1 } END { print s }"}, .stdin = "10\n20\n12\n" },
    .{ .name = "awk regex filter", .applet = "awk", .args = &.{"/^b/ { print NR, $0 }"}, .stdin = "apple\nbanana\nberry\n" },
    .{ .name = "awk gsub", .applet = "awk", .args = &.{"{ gsub(/o/, \"0\"); print }"}, .stdin = "foo bar\n" },
    .{ .name = "awk printf", .applet = "awk", .args = &.{"{ printf \"%s=%03d\\n\", $1, $2 }"}, .stdin = "a 7\nb 42\n" },

    // Phase 5+6: find (POSIX/BSD: -prune, -depth, -L, -exec ; / +, -delete, -empty, -links)
    .{ .name = "find -type f -name", .applet = "find", .args = &.{ "sub", "-type", "f", "-name", "*.txt" }, .setup = setupSampleFiles },
    .{ .name = "find -maxdepth 1", .applet = "find", .args = &.{ "sub", "-maxdepth", "1" }, .setup = setupSampleFiles, .unordered_tokens = true },
    .{ .name = "find -prune", .applet = "find", .args = &.{ ".", "-name", "sub", "-prune", "-o", "-type", "f", "-print" }, .setup = setupSampleFiles, .unordered_tokens = true },
    .{ .name = "find -depth", .applet = "find", .args = &.{ "sub", "-depth" }, .setup = setupSampleFiles },
    .{ .name = "find -exec ;", .applet = "find", .args = &.{ "sub", "-type", "f", "-exec", "echo", "hit:{}", ";" }, .setup = setupSampleFiles },
    .{ .name = "find -exec +", .applet = "find", .args = &.{ "sub", "-type", "f", "-exec", "echo", "batch", "{}", "+" }, .setup = setupSampleFiles },
    .{ .name = "find -delete tree", .applet = "find", .args = &.{ "sub", "-delete" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "find -L symlink", .applet = "find", .args = &.{ "-L", "link.txt", "-type", "f" }, .setup = setupSampleFiles },

    // Phase 5+6: xargs (POSIX quotes, escapes, -0, -n, -L, -E, -I, -s, -r, exit 123)
    .{ .name = "xargs -n 2", .applet = "xargs", .args = &.{ "-n", "2", "echo" }, .stdin = "a b c d\n" },
    .{ .name = "xargs -I", .applet = "xargs", .args = &.{ "-I", "{}", "echo", "item:{}" }, .stdin = "one\ntwo\n" },
    .{ .name = "xargs POSIX quotes", .applet = "xargs", .args = &.{ "-n", "1", "printf", "[%s]\\n" }, .stdin = "'hello world' \"foo bar\" baz\\ qux\n" },
    .{ .name = "xargs -0", .applet = "xargs", .args = &.{ "-0", "-n", "1", "printf", "[%s]\\n" }, .stdin = "a b\x00c d\x00" },
    .{ .name = "xargs -L 1", .applet = "xargs", .args = &.{ "-L", "1", "echo" }, .stdin = "1 2\n3 4 5\n" },
    .{ .name = "xargs -E", .applet = "xargs", .args = &.{ "-E", "END", "echo" }, .stdin = "a b END c d\n" },
    .{ .name = "xargs -r empty", .applet = "xargs", .args = &.{ "-r", "echo", "should-not-run" }, .stdin = "" },
    .{ .name = "xargs child fail", .applet = "xargs", .args = &.{ "-n", "1", "false" }, .stdin = "a\n", .expect_nonzero_silent = true },

    // Phase 5: diff
    .{ .name = "diff equal", .applet = "diff", .args = &.{ "a.txt", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "diff normal", .applet = "diff", .args = &.{ "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "diff -q", .applet = "diff", .args = &.{ "-q", "a.txt", "b.txt" }, .setup = setupSampleFiles },

    // Phase 7: build/script essentials
    .{ .name = "install -m 755", .applet = "install", .args = &.{ "-m", "755", "a.txt", "out.bin" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "install -d", .applet = "install", .args = &.{ "-d", "-m", "750", "newdir/sub" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "install -D", .applet = "install", .args = &.{ "-D", "-m", "644", "a.txt", "deep/dir/out.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "dd bs skip count ucase", .applet = "dd", .args = &.{ "bs=2", "skip=1", "count=2", "conv=ucase", "status=none" }, .stdin = "abcdefgh" },
    .{ .name = "cmp equal", .applet = "cmp", .args = &.{ "-s", "a.txt", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "cmp differ -s", .applet = "cmp", .args = &.{ "-s", "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "expr arithmetic", .applet = "expr", .args = &.{ "2", "+", "3", "*", "4" } },
    .{ .name = "expr parens", .applet = "expr", .args = &.{ "(", "2", "+", "3", ")", "*", "4" } },
    .{ .name = "expr compare", .applet = "expr", .args = &.{ "10", ">", "2" } },
    .{ .name = "expr regex group", .applet = "expr", .args = &.{ "foo123bar", ":", "foo\\([0-9][0-9]*\\)" } },
    .{ .name = "which sh", .applet = "which", .args = &.{"sh"} },
    .{ .name = "split -l 2", .applet = "split", .args = &.{ "-l", "2", "a.txt", "part_" }, .setup = setupSampleFiles, .compare_fs = true },

    // Phase 7: text utilities
    .{ .name = "tac stdin", .applet = "tac", .args = &.{}, .stdin = "one\ntwo\nthree\n", .optional_ref = true },
    .{ .name = "rev stdin", .applet = "rev", .args = &.{}, .stdin = "hello\nworld\n" },
    .{ .name = "nl default", .applet = "nl", .args = &.{}, .stdin = "first\n\nsecond\n" },
    .{ .name = "nl -ba", .applet = "nl", .args = &.{ "-b", "a" }, .stdin = "first\n\nsecond\n" },
    .{ .name = "paste parallel", .applet = "paste", .args = &.{ "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "paste -s -d,", .applet = "paste", .args = &.{ "-s", "-d", ",", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "comm default", .applet = "comm", .args = &.{ "a.txt", "b.txt" }, .setup = setupSampleFiles },
    .{ .name = "comm -12", .applet = "comm", .args = &.{ "-12", "a.txt", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "fold -w 5", .applet = "fold", .args = &.{ "-w", "5" }, .stdin = "abcdefghijkl\n" },
    .{ .name = "fold -sw 8", .applet = "fold", .args = &.{ "-s", "-w", "8" }, .stdin = "hello world foo\n" },
    .{ .name = "expand -t 4", .applet = "expand", .args = &.{ "-t", "4" }, .stdin = "a\tb\n\tc\n" },
    .{ .name = "unexpand -a -t 4", .applet = "unexpand", .args = &.{ "-a", "-t", "4" }, .stdin = "    a   b\n" },
    .{ .name = "strings -n 4", .applet = "strings", .args = &.{ "-n", "4" }, .stdin = "\x00\x01hi\x00hello\x00world!\x02" },
    .{ .name = "od -A o -t x1", .applet = "od", .args = &.{ "-A", "o", "-t", "x1" }, .stdin = "ABCD", .normalize_ws = true },
    .{ .name = "od -A n -t x1", .applet = "od", .args = &.{ "-A", "n", "-t", "x1" }, .stdin = "ABCD", .normalize_ws = true },
    .{ .name = "shuf single", .applet = "shuf", .args = &.{ "-e", "only" }, .optional_ref = true },

    // Phase 7: system utilities
    .{ .name = "nice echo", .applet = "nice", .args = &.{ "echo", "hi" } },
    .{ .name = "nice -n 5 echo", .applet = "nice", .args = &.{ "-n", "5", "echo", "hi" } },

    // Phase 8: diff -u, patch, files, text, data, hashes, gzip, tar
    .{ .name = "link hardlink", .applet = "link", .args = &.{ "a.txt", "hard2.txt" }, .setup = setupSampleFiles, .compare_fs = true },
    .{ .name = "pathchk valid", .applet = "pathchk", .args = &.{ "-p", "foo/bar_1.txt" } },
    .{ .name = "pathchk invalid -P", .applet = "pathchk", .args = &.{ "-P", "-bad" }, .expect_error = true },
    .{ .name = "getopt basic", .applet = "getopt", .args = &.{ "ab:c", "-a", "-b", "val", "pos" } },
    .{ .name = "join default", .applet = "join", .args = &.{ "a.txt", "a.txt" }, .setup = setupSampleFiles },
    .{ .name = "column -t", .applet = "column", .args = &.{"-t"}, .stdin = "a bb ccc\ndddd e f\n" },
    .{ .name = "fmt -w 10", .applet = "fmt", .args = &.{ "-w", "10" }, .stdin = "one two three four five\n" },
    .{ .name = "tsort dag", .applet = "tsort", .args = &.{}, .stdin = "a b\nb c\n" },
    .{ .name = "factor numbers", .applet = "factor", .args = &.{ "12", "97", "360" } },
    .{ .name = "hexdump -C", .applet = "hexdump", .args = &.{"-C"}, .stdin = "Hello, World!\n" },
    .{ .name = "hd canonical", .applet = "hd", .args = &.{}, .stdin = "Hello, World!\n" },
    .{ .name = "sha224sum stdin", .applet = "sha224sum", .args = &.{}, .stdin = "hello\n" },
    .{ .name = "sha384sum stdin", .applet = "sha384sum", .args = &.{}, .stdin = "hello\n" },
    .{ .name = "b2sum stdin", .applet = "b2sum", .args = &.{}, .stdin = "hello\n", .optional_ref = true },
    .{ .name = "xxd plain", .applet = "xxd", .args = &.{"-p"}, .stdin = "ABCD", .optional_ref = true },
    .{ .name = "patch unified", .applet = "patch", .args = &.{ "-s", "-p0", "-o", "patched.txt" }, .setup = setupSampleFiles, .stdin = "--- a.txt\n+++ a.txt\n@@ -1,3 +1,3 @@\n alpha\n-beta\n+BETA\n gamma\n", .compare_fs = true },
    .{ .name = "zcat gzipped", .applet = "zcat", .args = &.{}, .stdin = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\xe7\x02\x00\x20\x30\x3a\x36\x06\x00\x00\x00" },
    .{ .name = "gunzip -c", .applet = "gunzip", .args = &.{"-c"}, .stdin = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xcb\x48\xcd\xc9\xc9\xe7\x02\x00\x20\x30\x3a\x36\x06\x00\x00\x00" },

    // Phase 10: rm safety refusals (only safe relative paths in diff-test; '/' and '///' are unit-tested in applets/rm/main.zig)
    .{ .name = "rm -rf dot", .applet = "rm", .args = &.{ "-rf", "." }, .expect_error = true },
    .{ .name = "rm -rf dotdot", .applet = "rm", .args = &.{ "-rf", ".." }, .expect_error = true },
};

test "differential parity against reference backends" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const zbox_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, diff_options.zbox_bin, allocator);
    defer allocator.free(zbox_bin);

    var backends = try collectBackends(allocator, io);
    defer freeBackends(allocator, &backends);

    try std.testing.expect(backends.items.len > 0);

    for (backends.items) |backend| {
        var passed: usize = 0;
        var skipped: usize = 0;
        for (cases) |c| {
            switch (try runCase(allocator, io, zbox_bin, backend, c)) {
                .passed => passed += 1,
                .skipped => skipped += 1,
            }
        }
        std.debug.print("[diff:{s}] {d} passed, {d} skipped (total {d})\n", .{
            backend.name, passed, skipped, cases.len,
        });
        try std.testing.expect(passed > 0);
    }
}
