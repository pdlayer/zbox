const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "mktemp",
    .summary = "create a temporary file or directory",
    .run = run,
};

const help_text =
    \\Usage: mktemp [OPTION]... [TEMPLATE]
    \\Create a temporary file or directory, safely, and print its name.
    \\TEMPLATE must contain at least 3 consecutive 'X's in last component.
    \\
    \\  -d, --directory     create a directory, not a file
    \\  -u, --dry-run       do not create anything; merely print a name (unsafe)
    \\  -q, --quiet         suppress diagnostics about file/dir-creation failure
    \\  -p DIR, --tmpdir[=DIR]  interpret TEMPLATE relative to DIR
    \\      --suffix=SUFF   append SUFF to TEMPLATE
    \\      --help          display this help and exit
    \\      --version       output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "directory" },
    .{ .short = 'u', .long = "dry-run" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 'p', .has_arg = .required },
    .{ .long = "tmpdir", .has_arg = .optional },
    .{ .long = "suffix", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var make_dir = false;
    var dry_run = false;
    var quiet = false;
    var tmpdir_opt: ?[]const u8 = null;
    var use_tmpdir = false;
    var suffix: []const u8 = "";
    var template_arg: ?[]const u8 = null;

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
                        ctx.stdout.print("mktemp (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "tmpdir")) {
                        use_tmpdir = true;
                        tmpdir_opt = m.value;
                        continue;
                    }
                    if (std.mem.eql(u8, long, "suffix")) {
                        suffix = m.value.?;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => make_dir = true,
                    'u' => dry_run = true,
                    'q' => quiet = true,
                    'p' => {
                        use_tmpdir = true;
                        tmpdir_opt = m.value.?;
                    },
                    else => {},
                };
            },
            .positional => |p| {
                if (template_arg != null) {
                    if (!quiet) ctx.errPrint("too many templates", .{});
                    return 1;
                }
                template_arg = p;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const raw_tmpl = template_arg orelse blk: {
        use_tmpdir = true;
        break :blk "tmp.XXXXXXXXXX";
    };

    const full_tmpl = if (use_tmpdir and !(raw_tmpl.len > 0 and raw_tmpl[0] == '/')) blk: {
        const base_dir = tmpdir_opt orelse ctx.getEnv("TMPDIR") orelse "/tmp";
        break :blk std.fmt.allocPrint(ctx.allocator, "{s}/{s}{s}", .{
            std.mem.trimEnd(u8, base_dir, "/"),
            raw_tmpl,
            suffix,
        }) catch return 1;
    } else std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ raw_tmpl, suffix }) catch return 1;
    defer ctx.allocator.free(full_tmpl);

    // Find trailing run of 'X' before suffix.
    const check_end = full_tmpl.len - suffix.len;
    var x_start = check_end;
    while (x_start > 0 and full_tmpl[x_start - 1] == 'X') : (x_start -= 1) {}
    const x_len = check_end - x_start;
    if (x_len < 3) {
        if (!quiet) ctx.errPrint("too few X's in template '{s}'", .{raw_tmpl});
        return 1;
    }

    var candidate = ctx.allocator.dupe(u8, full_tmpl) catch return 1;
    defer ctx.allocator.free(candidate);

    var rand_bytes: [64]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        const fill_len = @min(x_len, rand_bytes.len);
        ctx.io.random(rand_bytes[0..fill_len]);
        for (0..x_len) |i| {
            candidate[x_start + i] = chars[rand_bytes[i % fill_len] % chars.len];
        }

        if (dry_run) {
            if (ctx.cwd.statFile(ctx.io, candidate, .{ .follow_symlinks = false })) |_| {
                continue;
            } else |_| {
                ctx.stdout.print("{s}\n", .{candidate}) catch return 1;
                return 0;
            }
        }

        if (make_dir) {
            ctx.cwd.createDir(ctx.io, candidate, @fromBackingInt(@intCast(0o700))) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => {
                    if (!quiet) ctx.errFile(candidate, err);
                    return 1;
                },
            };
        } else {
            var f = ctx.cwd.createFile(ctx.io, candidate, .{ .exclusive = true, .permissions = @fromBackingInt(@intCast(0o600)) }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => {
                    if (!quiet) ctx.errFile(candidate, err);
                    return 1;
                },
            };
            f.close(ctx.io);
        }

        ctx.stdout.print("{s}\n", .{candidate}) catch return 1;
        return 0;
    }

    if (!quiet) ctx.errPrint("failed to create temporary path", .{});
    return 1;
}

test "mktemp creates temp file and dir in tmpDir" {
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
        .prog_name = "mktemp",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-d", "dir.XXXXXX" }));
    const name = std.mem.trimEnd(u8, out_w.written(), "\n");
    const st = try tmp.dir.statFile(std.testing.io, name, .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, st.kind);
}
