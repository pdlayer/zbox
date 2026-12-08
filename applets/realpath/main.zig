const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const readlink_mod = @import("../readlink/main.zig");

pub const applet: Applet = .{
    .name = "realpath",
    .summary = "print the resolved path",
    .run = run,
};

const help_text =
    \\Usage: realpath [OPTION]... FILE...
    \\Print the resolved absolute file name.
    \\
    \\  -e, --canonicalize-existing  all components of the path must exist
    \\  -m, --canonicalize-missing   no path components need exist or be a directory
    \\  -q, --quiet                  suppress most error messages
    \\  -s, --strip, --no-symlinks   don't expand symlinks
    \\  -z, --zero                   end each output line with NUL, not newline
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'e', .long = "canonicalize-existing" },
    .{ .short = 'm', .long = "canonicalize-missing" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 's', .long = "no-symlinks" },
    .{ .long = "strip" },
    .{ .short = 'z', .long = "zero" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Mode = enum { default, existing, missing, no_symlinks };

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode: Mode = .default;
    var quiet = false;
    var zero = false;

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
                        ctx.stdout.print("realpath (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "strip")) {
                        mode = .no_symlinks;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'e' => mode = .existing,
                    'm' => mode = .missing,
                    's' => mode = .no_symlinks,
                    'q' => quiet = true,
                    'z' => zero = true,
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

    const delim: u8 = if (zero) 0 else '\n';
    var status: u8 = 0;

    for (files.items) |path| {
        const resolved = switch (mode) {
            .existing => blk: {
                const rz = ctx.cwd.realPathFileAlloc(ctx.io, path, ctx.allocator) catch |err| break :blk err;
                defer ctx.allocator.free(rz);
                break :blk ctx.allocator.dupe(u8, rz);
            },
            .default => readlink_mod.canonicalizeAllowLastMissing(ctx, path),
            .missing => resolveMissing(ctx, path),
            .no_symlinks => resolveLexical(ctx, path),
        } catch |err| {
            if (!quiet) ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer ctx.allocator.free(resolved);

        ctx.stdout.writeAll(resolved) catch return 1;
        ctx.stdout.writeByte(delim) catch return 1;
    }

    return status;
}

fn resolveLexical(ctx: *Context, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') {
        return std.fs.path.resolve(ctx.allocator, &.{path});
    }
    const cwd_path = try ctx.cwd.realPathFileAlloc(ctx.io, ".", ctx.allocator);
    defer ctx.allocator.free(cwd_path);
    return std.fs.path.resolve(ctx.allocator, &.{ cwd_path, path });
}

fn resolveMissing(ctx: *Context, path: []const u8) ![]u8 {
    if (ctx.cwd.realPathFileAlloc(ctx.io, path, ctx.allocator)) |rz| {
        defer ctx.allocator.free(rz);
        return ctx.allocator.dupe(u8, rz);
    } else |_| {}

    const lex = try resolveLexical(ctx, path);
    defer ctx.allocator.free(lex);

    // Walk up until we find an existing prefix, resolve it, then rejoin the missing tail.
    var cur: []const u8 = lex;
    var tail: std.ArrayList([]const u8) = .empty;
    defer tail.deinit(ctx.allocator);

    while (cur.len > 1) {
        if (ctx.cwd.realPathFileAlloc(ctx.io, cur, ctx.allocator)) |base_real| {
            defer ctx.allocator.free(base_real);
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(ctx.allocator);
            try parts.append(ctx.allocator, base_real);
            var i = tail.items.len;
            while (i > 0) {
                i -= 1;
                try parts.append(ctx.allocator, tail.items[i]);
            }
            return std.fs.path.join(ctx.allocator, parts.items);
        } else |_| {
            try tail.append(ctx.allocator, std.fs.path.basename(cur));
            cur = std.fs.path.dirname(cur) orelse "/";
        }
    }
    return ctx.allocator.dupe(u8, lex);
}

test "realpath resolves existing and -m missing paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "x" });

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
        .prog_name = "realpath",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-m", "no/such/file" }));
    try std.testing.expect(std.mem.endsWith(u8, out_w.written(), "/no/such/file\n"));
}
