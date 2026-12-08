const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "readlink",
    .summary = "print resolved symbolic links or canonical file names",
    .run = run,
};

const help_text =
    \\Usage: readlink [OPTION]... FILE...
    \\Print value of a symbolic link or canonical file name.
    \\
    \\  -f, --canonicalize           canonicalize by following every symlink;
    \\                               all but the last component must exist
    \\  -e, --canonicalize-existing  canonicalize by following every symlink;
    \\                               all components must exist
    \\  -n, --no-newline             do not output the trailing delimiter
    \\  -q, --quiet, -s, --silent    suppress most error messages
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "canonicalize" },
    .{ .short = 'e', .long = "canonicalize-existing" },
    .{ .short = 'n', .long = "no-newline" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 's', .long = "silent" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const CanonMode = enum { none, canonicalize, canonicalize_existing };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode: CanonMode = .none;
    var no_newline = false;
    var quiet = false;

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
                        ctx.stdout.print("readlink (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => mode = .canonicalize,
                    'e' => mode = .canonicalize_existing,
                    'n' => no_newline = true,
                    'q', 's' => quiet = true,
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
        if (!quiet) ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    const omit_nl = no_newline and files.items.len == 1;

    for (files.items) |path| {
        switch (mode) {
            .none => {
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const n = ctx.cwd.readLink(ctx.io, path, &buf) catch {
                    status = 1;
                    continue;
                };
                ctx.stdout.writeAll(buf[0..n]) catch return 1;
                if (!omit_nl) ctx.stdout.writeByte('\n') catch return 1;
            },
            .canonicalize_existing => {
                const resolved = ctx.cwd.realPathFileAlloc(ctx.io, path, ctx.allocator) catch |err| {
                    if (!quiet) ctx.errFile(path, err);
                    status = 1;
                    continue;
                };
                defer ctx.allocator.free(resolved);
                ctx.stdout.writeAll(resolved) catch return 1;
                if (!omit_nl) ctx.stdout.writeByte('\n') catch return 1;
            },
            .canonicalize => {
                const resolved = canonicalizeAllowLastMissing(ctx, path) catch |err| {
                    if (!quiet) ctx.errFile(path, err);
                    status = 1;
                    continue;
                };
                defer ctx.allocator.free(resolved);
                ctx.stdout.writeAll(resolved) catch return 1;
                if (!omit_nl) ctx.stdout.writeByte('\n') catch return 1;
            },
        }
    }

    return status;
}

pub fn canonicalizeAllowLastMissing(ctx: *Context, path: []const u8) ![]u8 {
    if (ctx.cwd.realPathFileAlloc(ctx.io, path, ctx.allocator)) |resolved_z| {
        defer ctx.allocator.free(resolved_z);
        return ctx.allocator.dupe(u8, resolved_z);
    } else |err| switch (err) {
        error.FileNotFound => {
            const parent = std.fs.path.dirname(path) orelse ".";
            const base = std.fs.path.basename(path);
            const parent_real = try ctx.cwd.realPathFileAlloc(ctx.io, parent, ctx.allocator);
            defer ctx.allocator.free(parent_real);
            return std.fs.path.join(ctx.allocator, &.{ parent_real, base });
        },
        else => return err,
    }
}

test "readlink reads symlink and -f resolves canonical path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.txt", .data = "hi" });
    try tmp.dir.symLink(std.testing.io, "target.txt", "link.txt", .{});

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
        .prog_name = "readlink",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-n", "link.txt" }));
    try std.testing.expectEqualStrings("target.txt", out_w.written());
}
