const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "fallocate",
    .summary = "preallocate or deallocate space to a file",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'l', .long = "length", .has_arg = .required },
    .{ .short = 'o', .long = "offset", .has_arg = .required },
    .{ .short = 'n', .long = "keep-size" },
    .{ .short = 'p', .long = "punch-hole" },
    .{ .short = 'z', .long = "zero-range" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var length: ?u64 = null;
    var offset: u64 = 0;
    var mode: u32 = 0;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: fallocate [-n] [-p] [-z] [-o OFFSET] -l LENGTH FILE\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("fallocate (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'l' => length = fmt_mod.parseByteSize(m.value.?) catch {
                        ctx.errPrint("invalid length '{s}'", .{m.value.?});
                        return 1;
                    },
                    'o' => offset = fmt_mod.parseByteSize(m.value.?) catch {
                        ctx.errPrint("invalid offset '{s}'", .{m.value.?});
                        return 1;
                    },
                    'n' => mode |= 0x01, // FALLOC_FL_KEEP_SIZE
                    'p' => mode |= 0x02 | 0x01, // FALLOC_FL_PUNCH_HOLE | KEEP_SIZE
                    'z' => mode |= 0x10, // FALLOC_FL_ZERO_RANGE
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

    if (builtin.os.tag != .linux) {
        ctx.errPrint("fallocate requires Linux", .{});
        return 1;
    }

    const len = length orelse {
        ctx.errPrint("no length argument specified", .{});
        return 1;
    };
    if (files.items.len == 0) {
        ctx.errPrint("no filename specified", .{});
        return 1;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        var f = ctx.cwd.openFile(ctx.io, path, .{ .mode = .read_write }) catch
            ctx.cwd.createFile(ctx.io, path, .{ .truncate = false }) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer f.close(ctx.io);

        const rc = std.os.linux.fallocate(f.handle, @intCast(mode), @intCast(offset), @intCast(len));
        if (@as(isize, @bitCast(rc)) < 0) {
            ctx.errPrint("fallocate failed on '{s}'", .{path});
            status = 1;
        }
    }
    return status;
}
