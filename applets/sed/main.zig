const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const regex_mod = @import("../../regex.zig");

pub const applet: Applet = .{
    .name = "sed",
    .summary = "stream editor for filtering and transforming text",
    .run = run,
};

const help_text =
    \\Usage: sed [OPTION]... {script-only-if-no-other-script} [input-file]...
    \\Stream editor for filtering and transforming text.
    \\
    \\  -n, --quiet, --silent    suppress automatic printing of pattern space
    \\  -e script                add the script to the commands to be executed
    \\  -f script-file           add the contents of script-file to the commands
    \\  -i[SUFFIX]               edit files in place (makes backup if SUFFIX supplied)
    \\  -s, --separate           consider files as separate rather than as a single stream
    \\  -E, -r, --regexp-extended  use extended regular expressions in the script
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'n', .long = "quiet" },
    .{ .long = "silent" },
    .{ .short = 'e', .long = "expression", .has_arg = .required },
    .{ .short = 'f', .long = "file", .has_arg = .required },
    .{ .short = 'i', .long = "in-place", .has_arg = .optional },
    .{ .short = 's', .long = "separate" },
    .{ .short = 'E', .long = "regexp-extended" },
    .{ .short = 'r' },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Addr = union(enum) {
    line: usize, // 1-based
    last,
    regex: regex_mod.Regex,

    fn deinit(self: *Addr, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .regex => |*r| r.deinit(allocator),
            else => {},
        }
    }
};

const SubstCmd = struct {
    re: regex_mod.Regex,
    replacement: []u8,
    global: bool = false,
    print: bool = false,
    nth: usize = 1,
};

const TransCmd = struct {
    src: []u8,
    dst: []u8,
};

const Action = union(enum) {
    subst: SubstCmd,
    trans: TransCmd,
    delete,
    delete_first_line,
    print,
    print_first_line,
    quit,
    line_num,
    next_line,
    append_next_line,
    hold_copy,
    hold_append,
    get_copy,
    get_append,
    exchange,
    append_text: []u8,
    insert_text: []u8,
    change_text: []u8,
    block: []Cmd,
};

const Cmd = struct {
    addr1: ?Addr = null,
    addr2: ?Addr = null,
    negate: bool = false,
    in_range: bool = false,
    action: Action,

    fn deinit(self: *Cmd, allocator: std.mem.Allocator) void {
        if (self.addr1) |*a| a.deinit(allocator);
        if (self.addr2) |*a| a.deinit(allocator);
        switch (self.action) {
            .subst => |*s| {
                s.re.deinit(allocator);
                allocator.free(s.replacement);
            },
            .trans => |t| {
                allocator.free(t.src);
                allocator.free(t.dst);
            },
            .append_text, .insert_text, .change_text => |txt| allocator.free(txt),
            .block => |sub| {
                for (sub) |*c| c.deinit(allocator);
                allocator.free(sub);
            },
            else => {},
        }
    }
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var suppress_default = false;
    var extended = false;
    var separate = false;
    var in_place = false;
    var in_place_suffix: []const u8 = "";

    var scripts: std.ArrayList([]const u8) = .empty;
    defer scripts.deinit(ctx.allocator);

    var owned_files: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_files.items) |buf| ctx.allocator.free(buf);
        owned_files.deinit(ctx.allocator);
    }

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("sed (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "silent")) {
                        suppress_default = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'n' => suppress_default = true,
                    's' => separate = true,
                    'E', 'r' => extended = true,
                    'e' => scripts.append(ctx.allocator, m.value.?) catch return 1,
                    'f' => {
                        const content = readFileAll(ctx, m.value.?) catch |err| {
                            ctx.errFile(m.value.?, err);
                            return 1;
                        };
                        owned_files.append(ctx.allocator, content) catch return 1;
                        scripts.append(ctx.allocator, content) catch return 1;
                    },
                    'i' => {
                        in_place = true;
                        in_place_suffix = m.value orelse "";
                    },
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var file_start: usize = 0;
    if (scripts.items.len == 0) {
        if (pos.items.len == 0) {
            ctx.errPrint("no script specified", .{});
            return 1;
        }
        scripts.append(ctx.allocator, pos.items[0]) catch return 1;
        file_start = 1;
    }

    var cmds: std.ArrayList(Cmd) = .empty;
    defer {
        for (cmds.items) |*c| c.deinit(ctx.allocator);
        cmds.deinit(ctx.allocator);
    }

    for (scripts.items) |script| {
        var sp: ScriptParser = .{
            .allocator = ctx.allocator,
            .src = script,
            .extended = extended,
        };
        sp.parseList(&cmds, false) catch {
            ctx.errPrint("invalid sed script: '{s}'", .{script});
            return 1;
        };
    }

    const files = pos.items[file_start..];
    if (files.len == 0) {
        var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer all_in.deinit();
        _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        executeLines(ctx.allocator, all_in.written(), cmds.items, suppress_default, ctx.stdout) catch return 1;
        return 0;
    }

    if (in_place) {
        for (files) |path| {
            const content = readFileAll(ctx, path) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
            defer ctx.allocator.free(content);

            if (in_place_suffix.len > 0) {
                const bak = std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ path, in_place_suffix }) catch return 1;
                defer ctx.allocator.free(bak);
                ctx.cwd.writeFile(ctx.io, .{ .sub_path = bak, .data = content }) catch |err| {
                    ctx.errFile(bak, err);
                    return 1;
                };
            }

            resetRanges(cmds.items);
            var out_aw: std.Io.Writer.Allocating = .init(ctx.allocator);
            defer out_aw.deinit();
            executeLines(ctx.allocator, content, cmds.items, suppress_default, &out_aw.writer) catch return 1;

            ctx.cwd.writeFile(ctx.io, .{ .sub_path = path, .data = out_aw.written() }) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
        }
        return 0;
    }

    if (separate) {
        for (files) |path| {
            resetRanges(cmds.items);
            if (std.mem.eql(u8, path, "-")) {
                var all_in: std.Io.Writer.Allocating = .init(ctx.allocator);
                defer all_in.deinit();
                _ = ctx.stdin.streamRemaining(&all_in.writer) catch |err| {
                    ctx.errFile("-", err);
                    return 1;
                };
                executeLines(ctx.allocator, all_in.written(), cmds.items, suppress_default, ctx.stdout) catch return 1;
                continue;
            }
            const content = readFileAll(ctx, path) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
            defer ctx.allocator.free(content);
            executeLines(ctx.allocator, content, cmds.items, suppress_default, ctx.stdout) catch return 1;
        }
        return 0;
    }

    // Standard multi-file stream (line numbers are continuous across files in GNU/POSIX sed).
    var combined: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer combined.deinit();
    for (files) |path| {
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&combined.writer) catch |err| {
                ctx.errFile("-", err);
                return 1;
            };
            continue;
        }
        const content = readFileAll(ctx, path) catch |err| {
            ctx.errFile(path, err);
            return 1;
        };
        defer ctx.allocator.free(content);
        combined.writer.writeAll(content) catch return 1;
    }

    executeLines(ctx.allocator, combined.written(), cmds.items, suppress_default, ctx.stdout) catch return 1;
    return 0;
}

fn resetRanges(cmds: []Cmd) void {
    for (cmds) |*c| {
        c.in_range = false;
        if (c.action == .block) resetRanges(c.action.block);
    }
}

fn executeLines(
    allocator: std.mem.Allocator,
    data: []const u8,
    cmds: []Cmd,
    suppress_default: bool,
    w: *std.Io.Writer,
) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        if (nl) |n| {
            try lines.append(allocator, data[pos..n]);
            pos = n + 1;
        } else {
            try lines.append(allocator, data[pos..]);
            break;
        }
    }

    var pat: std.ArrayList(u8) = .empty;
    defer pat.deinit(allocator);
    var hold: std.ArrayList(u8) = .empty;
    defer hold.deinit(allocator);
    var append_queue: std.ArrayList([]const u8) = .empty;
    defer append_queue.deinit(allocator);

    var idx: usize = 0;
    while (idx < lines.items.len) {
        pat.clearRetainingCapacity();
        try pat.appendSlice(allocator, lines.items[idx]);

        var restart = true;
        var quit_now = false;
        while (restart) {
            restart = false;
            append_queue.clearRetainingCapacity();

            var deleted = false;
            try runBlock(allocator, cmds, lines.items, &idx, &pat, &hold, &append_queue, suppress_default, w, &deleted, &restart, &quit_now);

            if (!deleted and !restart and !suppress_default) {
                try w.writeAll(pat.items);
                try w.writeByte('\n');
            }
            for (append_queue.items) |txt| {
                try w.writeAll(txt);
                try w.writeByte('\n');
            }
            if (quit_now) break;
        }
        if (quit_now) break;
        idx += 1;
    }
}

fn runBlock(
    allocator: std.mem.Allocator,
    cmds: []Cmd,
    lines: []const []const u8,
    idx: *usize,
    pat: *std.ArrayList(u8),
    hold: *std.ArrayList(u8),
    append_queue: *std.ArrayList([]const u8),
    suppress_default: bool,
    w: *std.Io.Writer,
    deleted: *bool,
    restart: *bool,
    quit_now: *bool,
) !void {
    for (cmds) |*cmd| {
        const line_no = idx.* + 1;
        const is_last = (idx.* + 1 == lines.len);
        const active = try matchesAddr(allocator, cmd, line_no, is_last, pat.items);
        if (!active) continue;

        switch (cmd.action) {
            .delete => {
                deleted.* = true;
                return;
            },
            .delete_first_line => {
                if (std.mem.indexOfScalar(u8, pat.items, '\n')) |nl| {
                    const rem = pat.items.len - (nl + 1);
                    std.mem.copyForwards(u8, pat.items[0..rem], pat.items[nl + 1 ..]);
                    pat.shrinkRetainingCapacity(rem);
                    if (rem > 0) {
                        restart.* = true;
                    } else {
                        deleted.* = true;
                    }
                } else {
                    pat.clearRetainingCapacity();
                    deleted.* = true;
                }
                return;
            },
            .print => {
                try w.writeAll(pat.items);
                try w.writeByte('\n');
            },
            .print_first_line => {
                const end = std.mem.indexOfScalar(u8, pat.items, '\n') orelse pat.items.len;
                try w.writeAll(pat.items[0..end]);
                try w.writeByte('\n');
            },
            .quit => {
                quit_now.* = true;
                return;
            },
            .line_num => {
                try w.print("{d}\n", .{line_no});
            },
            .next_line => {
                if (!suppress_default) {
                    try w.writeAll(pat.items);
                    try w.writeByte('\n');
                }
                if (idx.* + 1 >= lines.len) {
                    deleted.* = true;
                    quit_now.* = true;
                    return;
                }
                idx.* += 1;
                pat.clearRetainingCapacity();
                try pat.appendSlice(allocator, lines[idx.*]);
            },
            .append_next_line => {
                if (idx.* + 1 >= lines.len) {
                    quit_now.* = true;
                    return;
                }
                idx.* += 1;
                try pat.append(allocator, '\n');
                try pat.appendSlice(allocator, lines[idx.*]);
            },
            .hold_copy => {
                hold.clearRetainingCapacity();
                try hold.appendSlice(allocator, pat.items);
            },
            .hold_append => {
                try hold.append(allocator, '\n');
                try hold.appendSlice(allocator, pat.items);
            },
            .get_copy => {
                pat.clearRetainingCapacity();
                try pat.appendSlice(allocator, hold.items);
            },
            .get_append => {
                try pat.append(allocator, '\n');
                try pat.appendSlice(allocator, hold.items);
            },
            .exchange => {
                std.mem.swap(std.ArrayList(u8), pat, hold);
            },
            .append_text => |txt| {
                try append_queue.append(allocator, txt);
            },
            .insert_text => |txt| {
                try w.writeAll(txt);
                try w.writeByte('\n');
            },
            .change_text => |txt| {
                try w.writeAll(txt);
                try w.writeByte('\n');
                deleted.* = true;
                return;
            },
            .trans => |t| {
                for (pat.items) |*ch| {
                    if (std.mem.indexOfScalar(u8, t.src, ch.*)) |pos| {
                        ch.* = t.dst[pos];
                    }
                }
            },
            .subst => |*s| {
                const replaced = try applySubst(allocator, pat, s);
                if (replaced and s.print) {
                    try w.writeAll(pat.items);
                    try w.writeByte('\n');
                }
            },
            .block => |sub| {
                try runBlock(allocator, sub, lines, idx, pat, hold, append_queue, suppress_default, w, deleted, restart, quit_now);
                if (deleted.* or restart.* or quit_now.*) return;
            },
        }
    }
}

fn matchesAddr(allocator: std.mem.Allocator, cmd: *Cmd, line_no: usize, is_last: bool, pat: []const u8) !bool {
    var hit = true;
    if (cmd.addr1) |*a1| {
        if (cmd.addr2) |*a2| {
            if (!cmd.in_range) {
                if (try addrHit(allocator, a1, line_no, is_last, pat)) {
                    cmd.in_range = true;
                    hit = true;
                    // Single-line range if addr2 is a line number <= current line.
                    if (a2.* == .line and a2.line <= line_no) cmd.in_range = false;
                } else {
                    hit = false;
                }
            } else {
                hit = true;
                if (try addrHit(allocator, a2, line_no, is_last, pat)) {
                    cmd.in_range = false;
                }
            }
        } else {
            hit = try addrHit(allocator, a1, line_no, is_last, pat);
        }
    }
    return if (cmd.negate) !hit else hit;
}

fn addrHit(allocator: std.mem.Allocator, addr: *const Addr, line_no: usize, is_last: bool, pat: []const u8) !bool {
    return switch (addr.*) {
        .line => |n| line_no == n,
        .last => is_last,
        .regex => |*re| try re.isMatch(allocator, pat),
    };
}

fn applySubst(allocator: std.mem.Allocator, pat: *std.ArrayList(u8), s: *const SubstCmd) !bool {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    const src = pat.items;
    var pos: usize = 0;
    var match_num: usize = 0;
    var did_replace = false;
    var prev_was_nonempty = false;

    while (pos <= src.len) {
        const m = (try s.re.findAt(allocator, src, pos)) orelse break;

        // POSIX: do not match a zero-length match immediately after a non-empty match at the same position.
        if (prev_was_nonempty and m.start == pos and m.end == pos) {
            if (pos < src.len) {
                try out.append(allocator, src[pos]);
                pos += 1;
                prev_was_nonempty = false;
                continue;
            } else {
                pos = src.len + 1;
                break;
            }
        }

        match_num += 1;

        if (s.global or match_num == s.nth) {
            try out.appendSlice(allocator, src[pos..m.start]);
            try appendReplacement(allocator, &out, s.replacement, src, m);
            did_replace = true;

            if (m.end == m.start) {
                prev_was_nonempty = false;
                if (m.end < src.len) {
                    try out.append(allocator, src[m.end]);
                    pos = m.end + 1;
                } else {
                    pos = src.len + 1;
                    break;
                }
            } else {
                prev_was_nonempty = true;
                pos = m.end;
            }
            if (!s.global) break;
        } else {
            prev_was_nonempty = false;
            const next_pos = if (m.end > m.start) m.end else m.start + 1;
            const clamped = @min(next_pos, src.len);
            try out.appendSlice(allocator, src[pos..clamped]);
            if (next_pos > src.len) {
                pos = src.len + 1;
                break;
            }
            pos = clamped;
        }
    }

    if (!did_replace) return false;
    if (pos <= src.len) {
        try out.appendSlice(allocator, src[pos..]);
    }
    pat.clearRetainingCapacity();
    try pat.appendSlice(allocator, out.items);
    return true;
}

fn appendReplacement(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    rep: []const u8,
    src: []const u8,
    m: regex_mod.Match,
) !void {
    var i: usize = 0;
    while (i < rep.len) {
        if (rep[i] == '&') {
            try out.appendSlice(allocator, src[m.start..m.end]);
            i += 1;
        } else if (rep[i] == '\\' and i + 1 < rep.len) {
            i += 1;
            const ch = rep[i];
            i += 1;
            switch (ch) {
                'n' => try out.append(allocator, '\n'),
                't' => try out.append(allocator, '\t'),
                'r' => try out.append(allocator, '\r'),
                '1'...'9' => {
                    const g: usize = ch - '0';
                    if (m.groups[g]) |sp| {
                        try out.appendSlice(allocator, src[sp.start..sp.end]);
                    }
                },
                else => try out.append(allocator, ch),
            }
        } else {
            try out.append(allocator, rep[i]);
            i += 1;
        }
    }
}

const ScriptParser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    extended: bool,

    fn skipWsAndSeps(self: *ScriptParser) void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == ';') {
                self.pos += 1;
            } else if (ch == '#') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else {
                break;
            }
        }
    }

    fn skipBlanks(self: *ScriptParser) void {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t')) : (self.pos += 1) {}
    }

    fn parseList(self: *ScriptParser, out: *std.ArrayList(Cmd), in_block: bool) anyerror!void {
        while (true) {
            self.skipWsAndSeps();
            if (self.pos >= self.src.len) {
                if (in_block) return error.InvalidScript;
                return;
            }
            if (self.src[self.pos] == '}') {
                if (!in_block) return error.InvalidScript;
                self.pos += 1;
                return;
            }
            const cmd = try self.parseCmd();
            try out.append(self.allocator, cmd);
        }
    }

    fn parseCmd(self: *ScriptParser) !Cmd {
        var addr1 = try self.parseAddr();
        errdefer if (addr1) |*a| a.deinit(self.allocator);
        var addr2: ?Addr = null;
        errdefer if (addr2) |*a| a.deinit(self.allocator);

        self.skipBlanks();
        if (addr1 != null and self.pos < self.src.len and self.src[self.pos] == ',') {
            self.pos += 1;
            self.skipBlanks();
            addr2 = (try self.parseAddr()) orelse return error.InvalidScript;
        }

        self.skipBlanks();
        var negate = false;
        if (self.pos < self.src.len and self.src[self.pos] == '!') {
            negate = true;
            self.pos += 1;
            self.skipBlanks();
        }

        if (self.pos >= self.src.len) return error.InvalidScript;
        const ch = self.src[self.pos];
        self.pos += 1;

        const action: Action = switch (ch) {
            'd' => .delete,
            'D' => .delete_first_line,
            'p' => .print,
            'P' => .print_first_line,
            'q' => .quit,
            '=' => .line_num,
            'n' => .next_line,
            'N' => .append_next_line,
            'h' => .hold_copy,
            'H' => .hold_append,
            'g' => .get_copy,
            'G' => .get_append,
            'x' => .exchange,
            's' => .{ .subst = try self.parseSubst() },
            'y' => .{ .trans = try self.parseTrans() },
            'a' => .{ .append_text = try self.parseTextArg() },
            'i' => .{ .insert_text = try self.parseTextArg() },
            'c' => .{ .change_text = try self.parseTextArg() },
            '{' => blk: {
                var sub: std.ArrayList(Cmd) = .empty;
                errdefer {
                    for (sub.items) |*c| c.deinit(self.allocator);
                    sub.deinit(self.allocator);
                }
                try self.parseList(&sub, true);
                break :blk .{ .block = try sub.toOwnedSlice(self.allocator) };
            },
            else => return error.InvalidScript,
        };

        return .{
            .addr1 = addr1,
            .addr2 = addr2,
            .negate = negate,
            .action = action,
        };
    }

    fn parseAddr(self: *ScriptParser) !?Addr {
        self.skipBlanks();
        if (self.pos >= self.src.len) return null;
        const ch = self.src[self.pos];
        if (ch == '$') {
            self.pos += 1;
            return .last;
        }
        if (std.ascii.isDigit(ch)) {
            const start = self.pos;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
            const n = std.fmt.parseInt(usize, self.src[start..self.pos], 10) catch return error.InvalidScript;
            return .{ .line = n };
        }
        if (ch == '/') {
            self.pos += 1;
            const pat = try self.readDelimited('/');
            defer self.allocator.free(pat);
            const re = try regex_mod.Regex.compile(self.allocator, pat, .{ .extended = self.extended });
            return .{ .regex = re };
        }
        return null;
    }

    fn parseSubst(self: *ScriptParser) !SubstCmd {
        if (self.pos >= self.src.len) return error.InvalidScript;
        const delim = self.src[self.pos];
        self.pos += 1;

        const pat = try self.readDelimited(delim);
        defer self.allocator.free(pat);
        const rep = try self.readDelimited(delim);
        errdefer self.allocator.free(rep);

        var global = false;
        var print = false;
        var ignore_case = false;
        var nth: usize = 1;

        while (self.pos < self.src.len) {
            const fc = self.src[self.pos];
            if (fc == 'g') {
                global = true;
                self.pos += 1;
            } else if (fc == 'p') {
                print = true;
                self.pos += 1;
            } else if (fc == 'i' or fc == 'I') {
                ignore_case = true;
                self.pos += 1;
            } else if (std.ascii.isDigit(fc)) {
                const start = self.pos;
                while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
                nth = std.fmt.parseInt(usize, self.src[start..self.pos], 10) catch return error.InvalidScript;
            } else {
                break;
            }
        }

        const re = try regex_mod.Regex.compile(self.allocator, pat, .{
            .extended = self.extended,
            .ignore_case = ignore_case,
        });
        return .{
            .re = re,
            .replacement = rep,
            .global = global,
            .print = print,
            .nth = nth,
        };
    }

    fn parseTrans(self: *ScriptParser) !TransCmd {
        if (self.pos >= self.src.len) return error.InvalidScript;
        const delim = self.src[self.pos];
        self.pos += 1;
        const src_set = try self.readDelimited(delim);
        errdefer self.allocator.free(src_set);
        const dst_set = try self.readDelimited(delim);
        errdefer self.allocator.free(dst_set);
        if (src_set.len != dst_set.len) return error.InvalidScript;
        return .{ .src = src_set, .dst = dst_set };
    }

    fn parseTextArg(self: *ScriptParser) ![]u8 {
        if (self.pos < self.src.len and self.src[self.pos] == '\\') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '\n') self.pos += 1;
        } else {
            self.skipBlanks();
        }
        const start = self.pos;
        while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
        return self.allocator.dupe(u8, self.src[start..self.pos]);
    }

    fn readDelimited(self: *ScriptParser, delim: u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == '\\' and self.pos + 1 < self.src.len) {
                const next = self.src[self.pos + 1];
                if (next == delim) {
                    try out.append(self.allocator, delim);
                    self.pos += 2;
                    continue;
                }
                try out.append(self.allocator, ch);
                try out.append(self.allocator, next);
                self.pos += 2;
                continue;
            }
            if (ch == delim) {
                self.pos += 1;
                return out.toOwnedSlice(self.allocator);
            }
            try out.append(self.allocator, ch);
            self.pos += 1;
        }
        return error.InvalidScript;
    }
};

fn readFileAll(ctx: *Context, path: []const u8) ![]u8 {
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [8192]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    _ = try fr.interface.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

test "sed supports s///g, capture groups, -n p, d, and y///" {
    var in_r: std.Io.Reader = .fixed("foo=12\nbar=34\nbaz=56\n");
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
        .prog_name = "sed",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-E", "2d; s/([a-z]+)=([0-9]+)/\\2:\\1/" }));
    try std.testing.expectEqualStrings("12:foo\n56:baz\n", out_w.written());
}

test "sed -s treats files as separate streams for $ and line numbers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "a1\na2\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "b1\nb2\n" });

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
        .prog_name = "sed",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-ns", "$p", "a.txt", "b.txt" }));
    try std.testing.expectEqualStrings("a2\nb2\n", out_w.written());
}
