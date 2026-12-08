const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "dd",
    .summary = "convert and copy a file",
    .run = run,
};

const help_text =
    \\Usage: dd [OPERAND]...
    \\Copy a file, converting and formatting according to the operands.
    \\
    \\  if=FILE         read from FILE instead of stdin
    \\  of=FILE         write to FILE instead of stdout
    \\  bs=BYTES        read and write up to BYTES bytes at a time
    \\  ibs=BYTES       read up to BYTES bytes at a time (default: 512)
    \\  obs=BYTES       write BYTES bytes at a time (default: 512)
    \\  count=N         copy only N input blocks
    \\  skip=N          skip N ibs-sized blocks at start of input
    \\  seek=N          skip N obs-sized blocks at start of output
    \\  conv=CONVS      comma-separated: notrunc, sync, ucase, lcase, noerror
    \\  status=LEVEL    none or noxfer
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("dd (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var if_path: ?[]const u8 = null;
    var of_path: ?[]const u8 = null;
    var ibs: usize = 512;
    var obs: usize = 512;
    var count: ?u64 = null;
    var skip: u64 = 0;
    var seek: u64 = 0;
    var conv_notrunc = false;
    var conv_sync = false;
    var conv_ucase = false;
    var conv_lcase = false;
    var status_none = false;
    var status_noxfer = false;

    for (args) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse {
            ctx.errPrint("unrecognized operand '{s}'", .{arg});
            return 1;
        };
        const key = arg[0..eq];
        const val = arg[eq + 1 ..];

        if (std.mem.eql(u8, key, "if")) {
            if_path = val;
        } else if (std.mem.eql(u8, key, "of")) {
            of_path = val;
        } else if (std.mem.eql(u8, key, "bs")) {
            const sz = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
            if (sz == 0) {
                ctx.errPrint("bs must be > 0", .{});
                return 1;
            }
            ibs = @intCast(sz);
            obs = @intCast(sz);
        } else if (std.mem.eql(u8, key, "ibs")) {
            const sz = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
            if (sz == 0) return 1;
            ibs = @intCast(sz);
        } else if (std.mem.eql(u8, key, "obs")) {
            const sz = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
            if (sz == 0) return 1;
            obs = @intCast(sz);
        } else if (std.mem.eql(u8, key, "count")) {
            count = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
        } else if (std.mem.eql(u8, key, "skip")) {
            skip = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
        } else if (std.mem.eql(u8, key, "seek")) {
            seek = fmt_mod.parseByteSize(val) catch {
                ctx.errPrint("invalid number: '{s}'", .{val});
                return 1;
            };
        } else if (std.mem.eql(u8, key, "conv")) {
            var it = std.mem.splitScalar(u8, val, ',');
            while (it.next()) |c| {
                if (std.mem.eql(u8, c, "notrunc")) {
                    conv_notrunc = true;
                } else if (std.mem.eql(u8, c, "sync")) {
                    conv_sync = true;
                } else if (std.mem.eql(u8, c, "ucase")) {
                    conv_ucase = true;
                } else if (std.mem.eql(u8, c, "lcase")) {
                    conv_lcase = true;
                } else if (std.mem.eql(u8, c, "noerror")) {} else {
                    ctx.errPrint("invalid conversion: '{s}'", .{c});
                    return 1;
                }
            }
        } else if (std.mem.eql(u8, key, "status")) {
            if (std.mem.eql(u8, val, "none")) {
                status_none = true;
            } else if (std.mem.eql(u8, val, "noxfer")) {
                status_noxfer = true;
            }
        } else {
            ctx.errPrint("unrecognized operand '{s}'", .{arg});
            return 1;
        }
    }

    var in_file: ?std.Io.File = null;
    defer if (in_file) |f| f.close(ctx.io);
    var in_rbuf: [16 * 1024]u8 = undefined;
    var in_reader_storage: std.Io.File.Reader = undefined;

    const reader: *std.Io.Reader = if (if_path) |p| blk: {
        in_file = ctx.cwd.openFile(ctx.io, p, .{}) catch |err| {
            ctx.errFile(p, err);
            return 1;
        };
        in_reader_storage = in_file.?.reader(ctx.io, &in_rbuf);
        break :blk &in_reader_storage.interface;
    } else ctx.stdin;

    var out_file: ?std.Io.File = null;
    defer if (out_file) |f| f.close(ctx.io);
    if (of_path) |p| {
        out_file = if (conv_notrunc or seek > 0)
            ctx.cwd.openFile(ctx.io, p, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => ctx.cwd.createFile(ctx.io, p, .{ .truncate = false }) catch |cerr| {
                    ctx.errFile(p, cerr);
                    return 1;
                },
                else => {
                    ctx.errFile(p, err);
                    return 1;
                },
            }
        else
            ctx.cwd.createFile(ctx.io, p, .{ .truncate = true }) catch |err| {
                ctx.errFile(p, err);
                return 1;
            };
    }

    const buf = ctx.allocator.alloc(u8, ibs) catch return 1;
    defer ctx.allocator.free(buf);

    // Skip input blocks
    var skipped: u64 = 0;
    while (skipped < skip) : (skipped += 1) {
        const n = reader.readSliceShort(buf) catch |err| {
            ctx.errFile(if_path orelse "stdin", err);
            return 1;
        };
        if (n == 0) break;
    }

    var out_offset: u64 = seek * obs;
    var in_full: u64 = 0;
    var in_part: u64 = 0;
    var out_full: u64 = 0;
    var out_part: u64 = 0;
    var total_bytes: u64 = 0;

    var blocks_done: u64 = 0;
    while (count == null or blocks_done < count.?) : (blocks_done += 1) {
        const n = reader.readSliceShort(buf) catch |err| {
            ctx.errFile(if_path orelse "stdin", err);
            return 1;
        };
        if (n == 0) break;

        if (n == ibs) in_full += 1 else in_part += 1;
        var chunk_len = n;
        if (conv_sync and chunk_len < ibs) {
            @memset(buf[chunk_len..ibs], 0);
            chunk_len = ibs;
        }
        if (conv_ucase) {
            for (buf[0..chunk_len]) |*b| b.* = std.ascii.toUpper(b.*);
        } else if (conv_lcase) {
            for (buf[0..chunk_len]) |*b| b.* = std.ascii.toLower(b.*);
        }

        const chunk = buf[0..chunk_len];
        if (out_file) |of| {
            of.writePositionalAll(ctx.io, chunk, out_offset) catch |err| {
                ctx.errFile(of_path.?, err);
                return 1;
            };
            out_offset += chunk.len;
        } else {
            ctx.stdout.writeAll(chunk) catch return 1;
        }

        total_bytes += chunk.len;
        if (chunk.len == obs) out_full += 1 else out_part += 1;
    }

    if (!status_none) {
        ctx.stderr.print("{d}+{d} records in\n{d}+{d} records out\n", .{ in_full, in_part, out_full, out_part }) catch {};
        if (!status_noxfer) {
            ctx.stderr.print("{d} bytes copied\n", .{total_bytes}) catch {};
        }
        ctx.stderr.flush() catch {};
    }

    return 0;
}

test "dd copies blocks with bs, skip, count, and conv=ucase" {
    var in_r: std.Io.Reader = .fixed("abcdefghij");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "dd",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "bs=2", "skip=1", "count=2", "conv=ucase", "status=none" }));
    try std.testing.expectEqualStrings("CDEF", out_w.written());
}
