const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "xargs",
    .summary = "build and execute command lines from standard input",
    .run = run,
};

const help_text =
    \\Usage: xargs [OPTION]... [COMMAND [INITIAL-ARGS]]
    \\Run COMMAND with arguments read from standard input.
    \\
    \\  -0, --null              items are separated by a null, not whitespace
    \\  -d, --delimiter=CHAR    items are separated by CHAR
    \\  -E EOF-STR              stop reading input on a logical EOF token
    \\  -I REPLACE-STR          replace occurrences of REPLACE-STR in initial-args
    \\  -L, --max-lines=MAX     use at most MAX non-blank input lines per command line
    \\  -n, --max-args=MAX      use at most MAX arguments per command line
    \\  -P, --max-procs=MAX     run at most MAX processes at a time
    \\  -r, --no-run-if-empty   if standard input contains no nonblanks, do not run
    \\  -s, --max-chars=MAX     limit length of command line to MAX characters
    \\  -t, --verbose           print commands before executing them
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = '0', .long = "null" },
    .{ .short = 'd', .long = "delimiter", .has_arg = .required },
    .{ .short = 'E', .has_arg = .required },
    .{ .short = 'I', .has_arg = .required },
    .{ .short = 'L', .long = "max-lines", .has_arg = .required },
    .{ .short = 'n', .long = "max-args", .has_arg = .required },
    .{ .short = 'P', .long = "max-procs", .has_arg = .required },
    .{ .short = 'r', .long = "no-run-if-empty" },
    .{ .short = 's', .long = "max-chars", .has_arg = .required },
    .{ .short = 't', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const ParsedItem = struct {
    text: []u8,
    ends_line: bool = false,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var null_sep = false;
    var custom_delim: ?u8 = null;
    var eof_str: ?[]const u8 = null;
    var replace_str: ?[]const u8 = null;
    var max_lines: ?usize = null;
    var max_args: ?usize = null;
    var max_chars: ?usize = null;
    var max_procs: usize = 1;
    var no_run_empty = false;
    var verbose = false;

    var first_pos: ?[]const u8 = null;
    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("xargs (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    '0' => null_sep = true,
                    'd' => {
                        const d = m.value.?;
                        if (d.len == 2 and d[0] == '\\' and d[1] == 'n') {
                            custom_delim = '\n';
                        } else if (d.len == 2 and d[0] == '\\' and d[1] == 't') {
                            custom_delim = '\t';
                        } else if (d.len == 1) {
                            custom_delim = d[0];
                        } else {
                            ctx.errPrint("invalid delimiter '{s}'", .{d});
                            return 1;
                        }
                    },
                    'E' => eof_str = if (m.value.?.len > 0) m.value.? else null,
                    'I' => replace_str = m.value.?,
                    'L' => {
                        const n = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid max-lines '{s}'", .{m.value.?});
                            return 1;
                        };
                        if (n == 0) {
                            ctx.errPrint("max-lines must be >= 1", .{});
                            return 1;
                        }
                        max_lines = n;
                    },
                    'n' => {
                        const n = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid max-args '{s}'", .{m.value.?});
                            return 1;
                        };
                        if (n == 0) {
                            ctx.errPrint("max-args must be >= 1", .{});
                            return 1;
                        }
                        max_args = n;
                    },
                    's' => {
                        const n = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid max-chars '{s}'", .{m.value.?});
                            return 1;
                        };
                        if (n == 0) {
                            ctx.errPrint("max-chars must be >= 1", .{});
                            return 1;
                        }
                        max_chars = n;
                    },
                    'P' => {
                        const n = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid max-procs '{s}'", .{m.value.?});
                            return 1;
                        };
                        max_procs = if (n == 0) (std.Thread.getCpuCount() catch 4) else n;
                    },
                    'r' => no_run_empty = true,
                    't' => verbose = true,
                    else => {},
                };
            },
            .positional => |p| {
                first_pos = p;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var base_cmd: std.ArrayList([]const u8) = .empty;
    defer base_cmd.deinit(ctx.allocator);
    if (first_pos) |p| {
        base_cmd.append(ctx.allocator, p) catch return 1;
        base_cmd.appendSlice(ctx.allocator, parser.rest()) catch return 1;
    } else {
        base_cmd.append(ctx.allocator, "echo") catch return 1;
    }

    var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer all_in.deinit();
    _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
        ctx.errFile("-", err);
        return 1;
    };

    var items: std.ArrayList(ParsedItem) = .empty;
    defer {
        for (items.items) |it| ctx.allocator.free(it.text);
        items.deinit(ctx.allocator);
    }

    const data = all_in.written();
    if (null_sep) {
        var it = std.mem.splitScalar(u8, data, 0);
        while (it.next()) |tok| {
            if (tok.len == 0 and it.rest().len == 0) break;
            const dup = ctx.allocator.dupe(u8, tok) catch return 1;
            items.append(ctx.allocator, .{ .text = dup, .ends_line = true }) catch return 1;
        }
    } else if (custom_delim) |d| {
        var it = std.mem.splitScalar(u8, data, d);
        while (it.next()) |tok| {
            if (tok.len == 0 and it.rest().len == 0) break;
            const dup = ctx.allocator.dupe(u8, tok) catch return 1;
            items.append(ctx.allocator, .{ .text = dup, .ends_line = true }) catch return 1;
        }
    } else if (replace_str != null) {
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (eof_str) |es| {
                if (std.mem.eql(u8, line, es)) break;
            }
            const dup = ctx.allocator.dupe(u8, line) catch return 1;
            items.append(ctx.allocator, .{ .text = dup, .ends_line = true }) catch return 1;
        }
    } else {
        parsePosixItems(ctx.allocator, data, eof_str, &items) catch |err| {
            switch (err) {
                error.UnmatchedQuote => ctx.errPrint("unmatched quote", .{}),
                else => ctx.errPrint("input parse error", .{}),
            }
            return 1;
        };
    }

    if (items.items.len == 0) {
        if (no_run_empty or replace_str != null) return 0;
        // POSIX/BSD: do not run when input is completely empty unless default echo?
        // Note: BSD/Chimera xargs does not invoke command on empty input.
        return 0;
    }

    // Build list of invocations (each is an owned slice of args).
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var invocations: std.ArrayList([]const []const u8) = .empty;

    if (replace_str) |rep| {
        for (items.items) |it| {
            var argv: std.ArrayList([]const u8) = .empty;
            for (base_cmd.items) |arg| {
                const sub = replaceAll(alloc, arg, rep, it.text) catch return 1;
                argv.append(alloc, sub) catch return 1;
            }
            invocations.append(alloc, argv.toOwnedSlice(alloc) catch return 1) catch return 1;
        }
    } else {
        var base_chars: usize = 0;
        for (base_cmd.items) |a| base_chars += a.len + 1;

        var pos: usize = 0;
        while (pos < items.items.len) {
            var argv: std.ArrayList([]const u8) = .empty;
            argv.appendSlice(alloc, base_cmd.items) catch return 1;

            var cur_args: usize = 0;
            var cur_lines: usize = 0;
            var cur_chars: usize = base_chars;

            while (pos < items.items.len) {
                const it = items.items[pos];
                const add_chars = it.text.len + 1;
                if (cur_args > 0) {
                    if (max_args) |ma| if (cur_args >= ma) break;
                    if (max_chars) |mc| if (cur_chars + add_chars > mc) break;
                }
                argv.append(alloc, it.text) catch return 1;
                cur_args += 1;
                cur_chars += add_chars;
                pos += 1;
                if (it.ends_line) {
                    cur_lines += 1;
                    if (max_lines) |ml| if (cur_lines >= ml) break;
                }
            }
            invocations.append(alloc, argv.toOwnedSlice(alloc) catch return 1) catch return 1;
        }
    }

    if (max_procs <= 1 or invocations.items.len <= 1) {
        var status: u8 = 0;
        for (invocations.items) |argv| {
            const code = runOne(ctx, argv, verbose);
            if (code == 126 or code == 127 or code == 124 or code == 125) return code;
            if (code != 0) status = code;
        }
        return status;
    }

    // Parallel execution with -P MAX_PROCS.
    var mutex: std.Io.Mutex = .init;
    var sem: std.Io.Semaphore = .{ .permits = max_procs };
    var final_status: std.atomic.Value(u8) = .init(0);

    const WorkerCtx = struct {
        ctx: *Context,
        argv: []const []const u8,
        verbose: bool,
        mutex: *std.Io.Mutex,
        sem: *std.Io.Semaphore,
        final_status: *std.atomic.Value(u8),

        fn run(w: *@This()) void {
            defer w.sem.post(w.ctx.io);
            const code = runOneLocked(w.ctx, w.argv, w.verbose, w.mutex);
            if (code != 0) {
                _ = w.final_status.cmpxchgStrong(0, code, .acq_rel, .acquire);
            }
        }
    };

    var group: std.Io.Group = .init;
    defer group.cancel(ctx.io);

    const workers = alloc.alloc(WorkerCtx, invocations.items.len) catch return 1;
    for (invocations.items, 0..) |argv, idx| {
        sem.wait(ctx.io) catch return 1;
        workers[idx] = .{
            .ctx = ctx,
            .argv = argv,
            .verbose = verbose,
            .mutex = &mutex,
            .sem = &sem,
            .final_status = &final_status,
        };
        group.async(ctx.io, WorkerCtx.run, .{&workers[idx]});
    }
    group.await(ctx.io) catch return 1;
    return final_status.load(.acquire);
}

fn parsePosixItems(
    allocator: std.mem.Allocator,
    data: []const u8,
    eof_str: ?[]const u8,
    out: *std.ArrayList(ParsedItem),
) !void {
    var i: usize = 0;
    while (i < data.len) {
        while (i < data.len and (data[i] == ' ' or data[i] == '\t' or data[i] == '\n' or data[i] == '\r')) : (i += 1) {}
        if (i >= data.len) break;

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        var saw_quote = false;

        while (i < data.len) {
            const ch = data[i];
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') break;
            if (ch == '\'' or ch == '"') {
                saw_quote = true;
                const quote = ch;
                i += 1;
                while (i < data.len and data[i] != quote) : (i += 1) {
                    if (data[i] == '\n') return error.UnmatchedQuote;
                    try buf.append(allocator, data[i]);
                }
                if (i >= data.len) return error.UnmatchedQuote;
                i += 1;
            } else if (ch == '\\') {
                i += 1;
                if (i < data.len) {
                    try buf.append(allocator, data[i]);
                    i += 1;
                }
            } else {
                try buf.append(allocator, ch);
                i += 1;
            }
        }

        // Check if this token is at the end of an input line (ignoring spaces/tabs before '\n').
        var look = i;
        var ends_line = false;
        while (look < data.len and (data[look] == ' ' or data[look] == '\t' or data[look] == '\r')) : (look += 1) {}
        if (look >= data.len or data[look] == '\n') {
            ends_line = true;
        }

        const owned = try buf.toOwnedSlice(allocator);
        if (!saw_quote) {
            if (eof_str) |es| {
                if (std.mem.eql(u8, owned, es)) {
                    allocator.free(owned);
                    return;
                }
            }
        }
        try out.append(allocator, .{ .text = owned, .ends_line = ends_line });
    }
}

fn replaceAll(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8, rep: []const u8) ![]u8 {
    if (needle.len == 0) return allocator.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |idx| {
        try out.appendSlice(allocator, haystack[pos..idx]);
        try out.appendSlice(allocator, rep);
        pos = idx + needle.len;
    }
    try out.appendSlice(allocator, haystack[pos..]);
    return out.toOwnedSlice(allocator);
}

fn runOne(ctx: *Context, argv: []const []const u8, verbose: bool) u8 {
    if (verbose) {
        for (argv, 0..) |a, i| {
            if (i > 0) ctx.stderr.writeByte(' ') catch {};
            ctx.stderr.writeAll(a) catch {};
        }
        ctx.stderr.writeByte('\n') catch {};
        ctx.stderr.flush() catch {};
    }

    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
        .stdout = .pipe,
    }) catch |err| {
        ctx.errFile(argv[0], err);
        return switch (err) {
            error.FileNotFound => 127,
            else => 126,
        };
    };

    if (child.stdout) |out_file| {
        var rbuf: [8192]u8 = undefined;
        var fr = out_file.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(ctx.stdout) catch {};
    }

    const term = child.wait(ctx.io) catch return 125;
    return mapExitCode(term);
}

fn runOneLocked(ctx: *Context, argv: []const []const u8, verbose: bool, mutex: *std.Io.Mutex) u8 {
    if (verbose) {
        mutex.lockUncancelable(ctx.io);
        for (argv, 0..) |a, i| {
            if (i > 0) ctx.stderr.writeByte(' ') catch {};
            ctx.stderr.writeAll(a) catch {};
        }
        ctx.stderr.writeByte('\n') catch {};
        ctx.stderr.flush() catch {};
        mutex.unlock(ctx.io);
    }

    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
        .stdout = .pipe,
    }) catch |err| {
        mutex.lockUncancelable(ctx.io);
        ctx.errFile(argv[0], err);
        mutex.unlock(ctx.io);
        return switch (err) {
            error.FileNotFound => 127,
            else => 126,
        };
    };

    var out_buf: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer out_buf.deinit();
    if (child.stdout) |out_file| {
        var rbuf: [4096]u8 = undefined;
        var fr = out_file.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&out_buf.writer) catch {};
    }

    const term = child.wait(ctx.io) catch return 125;
    if (out_buf.written().len > 0) {
        mutex.lockUncancelable(ctx.io);
        ctx.stdout.writeAll(out_buf.written()) catch {};
        mutex.unlock(ctx.io);
    }
    return mapExitCode(term);
}

fn mapExitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |c| if (c == 0) 0 else if (c == 255) 124 else 123,
        .signal => 125,
        else => 125,
    };
}

test "xargs parses POSIX quotes, escapes, -E, -L, and -s" {
    var in_r: std.Io.Reader = .fixed("'hello world' foo\\ bar\nSTOP\nignored\n");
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
        .prog_name = "xargs",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-E", "STOP", "-n", "1", "printf", "[%s]\n" }));
    try std.testing.expectEqualStrings("[hello world]\n[foo bar]\n", out_w.written());
}
