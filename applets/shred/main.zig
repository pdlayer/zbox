const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "shred",
    .summary = "overwrite a file to hide its contents, and optionally delete it",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'n', .long = "iterations", .has_arg = .required },
    .{ .short = 's', .long = "size", .has_arg = .required },
    .{ .short = 'z', .long = "zero" },
    .{ .short = 'u', .long = "remove" },
    .{ .short = 'f', .long = "force" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var iterations: usize = 3;
    var explicit_size: ?u64 = null;
    var add_zero = false;
    var remove = false;
    var verbose = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: shred [-n N] [-s SIZE] [-z] [-u] [-v] FILE...\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("shred (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'n' => iterations = std.fmt.parseInt(usize, m.value.?, 10) catch {
                        ctx.errPrint("invalid number of passes: '{s}'", .{m.value.?});
                        return 1;
                    },
                    's' => explicit_size = fmt_mod.parseByteSize(m.value.?) catch {
                        ctx.errPrint("invalid file size: '{s}'", .{m.value.?});
                        return 1;
                    },
                    'z' => add_zero = true,
                    'u' => remove = true,
                    'f' => {},
                    'v' => verbose = true,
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
        ctx.errPrint("missing file operand", .{});
        return 1;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        shredFile(ctx, path, iterations, explicit_size, add_zero, remove, verbose) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }
    return status;
}

fn shredFile(
    ctx: *Context,
    path: []const u8,
    iterations: usize,
    explicit_size: ?u64,
    add_zero: bool,
    remove: bool,
    verbose: bool,
) !void {
    var f = try ctx.cwd.openFile(ctx.io, path, .{ .mode = .read_write });
    defer f.close(ctx.io);

    const st = try f.stat(ctx.io);
    const total_size: u64 = explicit_size orelse st.size;
    const total_passes = iterations + @as(usize, if (add_zero) 1 else 0);

    var buf: [16 * 1024]u8 = undefined;
    var pass: usize = 0;
    while (pass < total_passes) : (pass += 1) {
        const is_zero = add_zero and pass == iterations;
        if (verbose) {
            ctx.stderr.print("shred: {s}: pass {d}/{d} ({s})...\n", .{
                path,
                pass + 1,
                total_passes,
                if (is_zero) "000000" else "random",
            }) catch {};
        }

        var offset: u64 = 0;
        while (offset < total_size) {
            const chunk: usize = @intCast(@min(@as(u64, buf.len), total_size - offset));
            if (is_zero) {
                @memset(buf[0..chunk], 0);
            } else {
                ctx.io.random(buf[0..chunk]);
            }
            try f.writePositionalAll(ctx.io, buf[0..chunk], offset);
            offset += chunk;
        }
        f.sync(ctx.io) catch {};
    }

    if (remove) {
        try f.setLength(ctx.io, 0);
        try ctx.cwd.deleteFile(ctx.io, path);
    }
}
