const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "tee",
    .summary = "read from standard input and write to standard output and files",
    .run = run,
};

const help_text =
    \\Usage: tee [OPTION]... [FILE]...
    \\Copy standard input to each FILE, and also to standard output.
    \\
    \\  -a, --append              append to the given FILEs, do not overwrite
    \\  -i, --ignore-interrupts   ignore interrupt signals
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "append" },
    .{ .short = 'i', .long = "ignore-interrupts" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var append = false;
    var ignore_int = false;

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
                        ctx.stdout.print("tee (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => append = true,
                    'i' => ignore_int = true,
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

    if (ignore_int) {
        const sa: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &sa, null);
    }

    const OutFile = struct {
        path: []const u8,
        file: std.Io.File,
    };

    var out_files: std.ArrayList(OutFile) = .empty;
    defer {
        for (out_files.items) |*of| of.file.close(ctx.io);
        out_files.deinit(ctx.allocator);
    }

    var status: u8 = 0;
    for (paths.items) |path| {
        if (std.mem.eql(u8, path, "-")) continue;
        const file = if (append)
            ctx.cwd.openFile(ctx.io, path, .{ .mode = .write_only }) catch |err| switch (err) {
                error.FileNotFound => ctx.cwd.createFile(ctx.io, path, .{ .truncate = false }) catch |cerr| {
                    ctx.errFile(path, cerr);
                    status = 1;
                    continue;
                },
                else => {
                    ctx.errFile(path, err);
                    status = 1;
                    continue;
                },
            }
        else
            ctx.cwd.createFile(ctx.io, path, .{ .truncate = true }) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };

        out_files.append(ctx.allocator, .{ .path = path, .file = file }) catch {
            file.close(ctx.io);
            return 1;
        };
    }

    // Track per-file write offsets for append mode.
    var offsets = ctx.allocator.alloc(u64, out_files.items.len) catch return 1;
    defer ctx.allocator.free(offsets);
    for (out_files.items, 0..) |of, idx| {
        offsets[idx] = if (append) (of.file.length(ctx.io) catch 0) else 0;
    }

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = ctx.stdin.readSliceShort(&buf) catch |err| {
            ctx.errFile("standard input", err);
            return 1;
        };
        if (n == 0) break;

        const chunk = buf[0..n];
        ctx.stdout.writeAll(chunk) catch {
            status = 1;
        };
        for (out_files.items, 0..) |of, idx| {
            of.file.writePositionalAll(ctx.io, chunk, offsets[idx]) catch |err| {
                ctx.errFile(of.path, err);
                status = 1;
                continue;
            };
            offsets[idx] += chunk.len;
        }
    }

    return status;
}

test "tee writes to stdout and files, supports -a" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var in_r: std.Io.Reader = .fixed("first\n");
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
            .prog_name = "tee",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"out.txt"}));
        try std.testing.expectEqualStrings("first\n", out_w.written());
    }

    {
        var in_r: std.Io.Reader = .fixed("second\n");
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
            .prog_name = "tee",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-a", "out.txt" }));
    }

    var buf: [64]u8 = undefined;
    const got = try tmp.dir.readFile(std.testing.io, "out.txt", &buf);
    try std.testing.expectEqualStrings("first\nsecond\n", got);
}
