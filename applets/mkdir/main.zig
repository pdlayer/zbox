const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "mkdir",
    .summary = "make directories",
    .run = run,
};

const help_text =
    \\Usage: mkdir [OPTION]... DIRECTORY...
    \\Create the DIRECTORY(ies), if they do not already exist.
    \\
    \\  -m, --mode=MODE   set file mode (as in octal, e.g. 0755)
    \\  -p, --parents     no error if existing, make parent directories as needed
    \\  -v, --verbose     print a message for each created directory
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'm', .long = "mode", .has_arg = .required },
    .{ .short = 'p', .long = "parents" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var parents = false;
    var verbose = false;
    var mode_opt: ?std.Io.File.Permissions = null;

    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(ctx.allocator);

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
                        ctx.stdout.print("mkdir (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'p' => parents = true,
                    'v' => verbose = true,
                    'm' => {
                        const raw = m.value.?;
                        const parsed = std.fmt.parseInt(u32, raw, 8) catch {
                            ctx.errPrint("invalid mode '{s}'", .{raw});
                            return 1;
                        };
                        mode_opt = @fromBackingInt(@intCast(parsed));
                    },
                    else => {},
                };
            },
            .positional => |p| dirs.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (dirs.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    const perms = mode_opt orelse .default_dir;

    for (dirs.items) |path| {
        if (parents) {
            if (!makeDirParents(ctx, path, perms, verbose)) {
                status = 1;
            }
        } else {
            ctx.cwd.createDir(ctx.io, path, perms) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            if (verbose) {
                ctx.stdout.print("mkdir: created directory '{s}'\n", .{path}) catch return 1;
            }
        }
    }

    return status;
}

fn makeDirParents(ctx: *Context, path: []const u8, final_perms: std.Io.File.Permissions, verbose: bool) bool {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return true;

    var pos: usize = if (trimmed[0] == '/') 1 else 0;
    while (pos < trimmed.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, trimmed, pos, '/');
        const end = next_slash orelse trimmed.len;
        const sub = trimmed[0..end];
        const is_final = (next_slash == null);
        const perms = if (is_final) final_perms else .default_dir;

        ctx.cwd.createDir(ctx.io, sub, perms) catch |err| switch (err) {
            error.PathAlreadyExists => {
                // Verify existing path is a directory.
                const st = ctx.cwd.statFile(ctx.io, sub, .{}) catch |serr| {
                    ctx.errFile(sub, serr);
                    return false;
                };
                if (st.kind != .directory) {
                    ctx.errFile(sub, error.NotDir);
                    return false;
                }
            },
            else => {
                ctx.errFile(sub, err);
                return false;
            },
        };
        if (verbose and is_final) {
            ctx.stdout.print("mkdir: created directory '{s}'\n", .{sub}) catch return false;
        }
        pos = end + 1;
    }
    return true;
}

test "mkdir creates single and nested directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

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
        .prog_name = "mkdir",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-p", "a/b/c" }));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-p", "a/b/c" }));
    const st = try tmp.dir.statFile(std.testing.io, "a/b/c", .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, st.kind);
}
