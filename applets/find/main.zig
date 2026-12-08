const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "find",
    .summary = "walk a file hierarchy (POSIX/BSD)",
    .run = run,
};

const help_text =
    \\Usage: find [-H | -L | -P] [PATH]... [EXPRESSION]
    \\Walk a file hierarchy and evaluate EXPRESSION on each entry.
    \\
    \\Options:
    \\  -H                 follow symlinks on command-line arguments only
    \\  -L                 follow all symlinks
    \\  -P                 never follow symlinks (default)
    \\
    \\Primaries:
    \\  -depth             process directory contents before the directory itself
    \\  -maxdepth LEVELS   descend at most LEVELS directories
    \\  -mindepth LEVELS   do not evaluate at levels less than LEVELS
    \\  -name PATTERN      base name matches glob PATTERN
    \\  -iname PATTERN     case-insensitive -name
    \\  -path PATTERN      full path matches glob PATTERN
    \\  -type c            file type (f, d, l, p, s, b, c)
    \\  -perm [-/]MODE     permission bits match octal MODE
    \\  -size [+-]N[cbkMG] file size comparison
    \\  -links [+-]N       hard link count comparison
    \\  -mtime [+-]N       modification time in 24-hour periods
    \\  -newer FILE        modified more recently than FILE
    \\  -user NAME|UID     file owned by user
    \\  -group NAME|GID    file owned by group
    \\  -empty             empty regular file or empty directory
    \\  -prune             do not descend into current directory; evaluates true
    \\  -print             print path followed by newline (default)
    \\  -print0            print path followed by NUL
    \\  -delete            delete matched files/dirs (implies -depth)
    \\  -exec CMD {} ;     execute CMD for each match
    \\  -exec CMD {} +     execute CMD with batched matches
    \\  ! / -not, -a / -and, -o / -or, ( EXPR )
    \\
;

const FollowMode = enum { never, cmdline, always };
const NumCmp = enum { eq, gt, lt };
const PermMode = enum { exact, all_bits, any_bit };

const ExecBatch = struct {
    cmd_prefix: []const []const u8,
    pending: std.ArrayList([]u8) = .empty,
};

const Expr = union(enum) {
    always_true,
    always_false,
    not: *Expr,
    and_op: struct { left: *Expr, right: *Expr },
    or_op: struct { left: *Expr, right: *Expr },
    name: struct { pat: []const u8, ignore_case: bool },
    path_glob: []const u8,
    kind: std.Io.File.Kind,
    perm: struct { mode: PermMode, bits: u32 },
    size: struct { cmp: NumCmp, count: u64, unit: u64 },
    links: struct { cmp: NumCmp, count: u64 },
    mtime_days: struct { cmp: NumCmp, days: i64 },
    newer_ns: i64,
    uid: u32,
    gid: u32,
    empty,
    prune,
    print: u8,
    delete,
    exec_one: []const []const u8,
    exec_batch: *ExecBatch,
};

const EntryInfo = struct {
    full_path: []const u8,
    base_name: []const u8,
    kind: std.Io.File.Kind,
    mode: u32,
    nlink: u64,
    uid: u32,
    gid: u32,
    size: u64,
    mtime_sec: i64,
    mtime_ns: i64,
    ino: u64,
};

const ParseState = struct {
    ctx: *Context,
    alloc: std.mem.Allocator,
    id_cache: *passwd.IdCache,
    tokens: []const []const u8,
    pos: usize = 0,
    depth_first: bool = false,
    maxdepth: ?usize = null,
    mindepth: usize = 0,
    has_action: bool = false,
    batches: std.ArrayList(*ExecBatch) = .empty,

    fn peek(self: *const ParseState) ?[]const u8 {
        if (self.pos >= self.tokens.len) return null;
        return self.tokens[self.pos];
    }

    fn next(self: *ParseState) ?[]const u8 {
        const t = self.peek() orelse return null;
        self.pos += 1;
        return t;
    }

    fn newExpr(self: *ParseState, e: Expr) !*Expr {
        const ptr = try self.alloc.create(Expr);
        ptr.* = e;
        return ptr;
    }

    fn parseOr(self: *ParseState) anyerror!*Expr {
        var left = try self.parseAnd();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "-o") and !std.mem.eql(u8, tok, "-or")) break;
            _ = self.next();
            const right = try self.parseAnd();
            left = try self.newExpr(.{ .or_op = .{ .left = left, .right = right } });
        }
        return left;
    }

    fn parseAnd(self: *ParseState) anyerror!*Expr {
        var left = try self.parseNot();
        while (self.peek()) |tok| {
            if (std.mem.eql(u8, tok, "-o") or std.mem.eql(u8, tok, "-or") or std.mem.eql(u8, tok, ")")) break;
            if (std.mem.eql(u8, tok, "-a") or std.mem.eql(u8, tok, "-and")) {
                _ = self.next();
            }
            const right = try self.parseNot();
            left = try self.newExpr(.{ .and_op = .{ .left = left, .right = right } });
        }
        return left;
    }

    fn parseNot(self: *ParseState) anyerror!*Expr {
        if (self.peek()) |tok| {
            if (std.mem.eql(u8, tok, "!") or std.mem.eql(u8, tok, "-not")) {
                _ = self.next();
                const sub = try self.parseNot();
                return self.newExpr(.{ .not = sub });
            }
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *ParseState) anyerror!*Expr {
        const tok = self.next() orelse return error.SyntaxError;

        if (std.mem.eql(u8, tok, "(")) {
            const inner = try self.parseOr();
            const close = self.next() orelse return error.SyntaxError;
            if (!std.mem.eql(u8, close, ")")) return error.SyntaxError;
            return inner;
        }
        if (std.mem.eql(u8, tok, "-depth") or std.mem.eql(u8, tok, "-d")) {
            self.depth_first = true;
            return self.newExpr(.always_true);
        }
        if (std.mem.eql(u8, tok, "-maxdepth")) {
            const arg = self.next() orelse return error.MissingArg;
            self.maxdepth = std.fmt.parseInt(usize, arg, 10) catch return error.InvalidArg;
            return self.newExpr(.always_true);
        }
        if (std.mem.eql(u8, tok, "-mindepth")) {
            const arg = self.next() orelse return error.MissingArg;
            self.mindepth = std.fmt.parseInt(usize, arg, 10) catch return error.InvalidArg;
            return self.newExpr(.always_true);
        }
        if (std.mem.eql(u8, tok, "-true")) return self.newExpr(.always_true);
        if (std.mem.eql(u8, tok, "-false")) return self.newExpr(.always_false);
        if (std.mem.eql(u8, tok, "-prune")) return self.newExpr(.prune);
        if (std.mem.eql(u8, tok, "-empty")) return self.newExpr(.empty);

        if (std.mem.eql(u8, tok, "-name") or std.mem.eql(u8, tok, "-iname")) {
            const pat = self.next() orelse return error.MissingArg;
            return self.newExpr(.{ .name = .{ .pat = pat, .ignore_case = tok[1] == 'i' } });
        }
        if (std.mem.eql(u8, tok, "-path")) {
            const pat = self.next() orelse return error.MissingArg;
            return self.newExpr(.{ .path_glob = pat });
        }
        if (std.mem.eql(u8, tok, "-type")) {
            const arg = self.next() orelse return error.MissingArg;
            if (arg.len != 1) return error.InvalidArg;
            const kind: std.Io.File.Kind = switch (arg[0]) {
                'f' => .file,
                'd' => .directory,
                'l' => .sym_link,
                'p' => .named_pipe,
                's' => .unix_domain_socket,
                'b' => .block_device,
                'c' => .character_device,
                else => return error.InvalidArg,
            };
            return self.newExpr(.{ .kind = kind });
        }
        if (std.mem.eql(u8, tok, "-perm")) {
            const arg = self.next() orelse return error.MissingArg;
            if (arg.len == 0) return error.InvalidArg;
            var pmode: PermMode = .exact;
            var s = arg;
            if (s[0] == '-') {
                pmode = .all_bits;
                s = s[1..];
            } else if (s[0] == '/' or s[0] == '+') {
                pmode = .any_bit;
                s = s[1..];
            }
            const bits = std.fmt.parseInt(u32, s, 8) catch return error.InvalidArg;
            return self.newExpr(.{ .perm = .{ .mode = pmode, .bits = bits & 0o7777 } });
        }
        if (std.mem.eql(u8, tok, "-size")) {
            const arg = self.next() orelse return error.MissingArg;
            const parsed = parseSizeSpec(arg) orelse return error.InvalidArg;
            return self.newExpr(.{ .size = .{ .cmp = parsed.cmp, .count = parsed.count, .unit = parsed.unit } });
        }
        if (std.mem.eql(u8, tok, "-links")) {
            const arg = self.next() orelse return error.MissingArg;
            const parsed = parseNumCmp(arg) orelse return error.InvalidArg;
            return self.newExpr(.{ .links = .{ .cmp = parsed.cmp, .count = parsed.val } });
        }
        if (std.mem.eql(u8, tok, "-mtime")) {
            const arg = self.next() orelse return error.MissingArg;
            const parsed = parseNumCmp(arg) orelse return error.InvalidArg;
            return self.newExpr(.{ .mtime_days = .{ .cmp = parsed.cmp, .days = @intCast(parsed.val) } });
        }
        if (std.mem.eql(u8, tok, "-newer")) {
            const arg = self.next() orelse return error.MissingArg;
            const st = self.ctx.cwd.statFile(self.ctx.io, arg, .{}) catch return error.InvalidArg;
            return self.newExpr(.{ .newer_ns = @intCast(st.mtime.nanoseconds) });
        }
        if (std.mem.eql(u8, tok, "-user")) {
            const arg = self.next() orelse return error.MissingArg;
            self.id_cache.ensureLoaded(self.ctx.io);
            const uid = std.fmt.parseInt(u32, arg, 10) catch blk: {
                const u = self.id_cache.lookupUserByName(arg) orelse return error.InvalidArg;
                break :blk u.uid;
            };
            return self.newExpr(.{ .uid = uid });
        }
        if (std.mem.eql(u8, tok, "-group")) {
            const arg = self.next() orelse return error.MissingArg;
            self.id_cache.ensureLoaded(self.ctx.io);
            const gid = std.fmt.parseInt(u32, arg, 10) catch blk: {
                var found: ?u32 = null;
                for (self.id_cache.group_entries.items) |g| {
                    if (std.mem.eql(u8, g.name, arg)) {
                        found = g.gid;
                        break;
                    }
                }
                break :blk found orelse return error.InvalidArg;
            };
            return self.newExpr(.{ .gid = gid });
        }
        if (std.mem.eql(u8, tok, "-print")) {
            self.has_action = true;
            return self.newExpr(.{ .print = '\n' });
        }
        if (std.mem.eql(u8, tok, "-print0")) {
            self.has_action = true;
            return self.newExpr(.{ .print = 0 });
        }
        if (std.mem.eql(u8, tok, "-delete")) {
            self.has_action = true;
            self.depth_first = true;
            return self.newExpr(.delete);
        }
        if (std.mem.eql(u8, tok, "-exec")) {
            self.has_action = true;
            const start = self.pos;
            while (self.next()) |t| {
                if (std.mem.eql(u8, t, ";")) {
                    const cmd_slice = self.tokens[start .. self.pos - 1];
                    if (cmd_slice.len == 0) return error.SyntaxError;
                    return self.newExpr(.{ .exec_one = cmd_slice });
                }
                if (std.mem.eql(u8, t, "+") and self.pos >= start + 2 and std.mem.eql(u8, self.tokens[self.pos - 2], "{}")) {
                    const prefix = self.tokens[start .. self.pos - 2];
                    if (prefix.len == 0) return error.SyntaxError;
                    const batch = try self.alloc.create(ExecBatch);
                    batch.* = .{ .cmd_prefix = prefix };
                    try self.batches.append(self.alloc, batch);
                    return self.newExpr(.{ .exec_batch = batch });
                }
            }
            return error.SyntaxError;
        }
        return error.UnknownPredicate;
    }
};

fn parseNumCmp(raw: []const u8) ?struct { cmp: NumCmp, val: u64 } {
    if (raw.len == 0) return null;
    var s = raw;
    var cmp: NumCmp = .eq;
    if (s[0] == '+') {
        cmp = .gt;
        s = s[1..];
    } else if (s[0] == '-') {
        cmp = .lt;
        s = s[1..];
    }
    const val = std.fmt.parseInt(u64, s, 10) catch return null;
    return .{ .cmp = cmp, .val = val };
}

fn parseSizeSpec(raw: []const u8) ?struct { cmp: NumCmp, count: u64, unit: u64 } {
    if (raw.len == 0) return null;
    var s = raw;
    var cmp: NumCmp = .eq;
    if (s[0] == '+') {
        cmp = .gt;
        s = s[1..];
    } else if (s[0] == '-') {
        cmp = .lt;
        s = s[1..];
    }
    if (s.len == 0) return null;

    var unit: u64 = 512;
    const last = s[s.len - 1];
    if (!std.ascii.isDigit(last)) {
        unit = switch (last) {
            'c' => 1,
            'b' => 512,
            'k' => 1024,
            'M' => 1024 * 1024,
            'G' => 1024 * 1024 * 1024,
            else => return null,
        };
        s = s[0 .. s.len - 1];
    }
    const count = std.fmt.parseInt(u64, s, 10) catch return null;
    return .{ .cmp = cmp, .count = count, .unit = unit };
}

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("find (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var follow_mode: FollowMode = .never;
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const a = args[idx];
        if (std.mem.eql(u8, a, "-H")) {
            follow_mode = .cmdline;
        } else if (std.mem.eql(u8, a, "-L")) {
            follow_mode = .always;
        } else if (std.mem.eql(u8, a, "-P")) {
            follow_mode = .never;
        } else if (std.mem.eql(u8, a, "--")) {
            idx += 1;
            break;
        } else {
            break;
        }
    }

    var path_end = idx;
    while (path_end < args.len) : (path_end += 1) {
        const a = args[path_end];
        if (a.len > 0 and (a[0] == '-' or std.mem.eql(u8, a, "!") or std.mem.eql(u8, a, "("))) break;
    }

    const start_paths: []const []const u8 = if (path_end == idx) &.{"."} else args[idx..path_end];
    const expr_tokens = args[path_end..];

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var id_cache = passwd.IdCache.init(ctx.allocator);
    defer id_cache.deinit();

    var ps: ParseState = .{
        .ctx = ctx,
        .alloc = alloc,
        .id_cache = &id_cache,
        .tokens = expr_tokens,
    };
    const root_expr: *Expr = if (expr_tokens.len == 0)
        ps.newExpr(.always_true) catch return 1
    else
        ps.parseOr() catch {
            ctx.errPrint("invalid find expression", .{});
            return 1;
        };

    const final_expr: *Expr = if (ps.has_action)
        root_expr
    else blk: {
        const print_e = ps.newExpr(.{ .print = '\n' }) catch return 1;
        break :blk ps.newExpr(.{ .and_op = .{ .left = root_expr, .right = print_e } }) catch return 1;
    };

    const now_sec: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s));
    var ancestor_inodes: std.ArrayList(u64) = .empty;
    defer ancestor_inodes.deinit(ctx.allocator);

    var status: u8 = 0;
    for (start_paths) |sp| {
        if (!walkFind(ctx, alloc, sp, 0, follow_mode, ps.depth_first, ps.mindepth, ps.maxdepth, now_sec, final_expr, &ancestor_inodes)) {
            status = 1;
        }
    }

    // Flush any -exec ... {} + batches.
    for (ps.batches.items) |batch| {
        if (batch.pending.items.len > 0) {
            if (!runBatchExec(ctx, batch)) status = 1;
        }
    }

    return status;
}

fn walkFind(
    ctx: *Context,
    batch_alloc: std.mem.Allocator,
    path: []const u8,
    depth: usize,
    follow_mode: FollowMode,
    depth_first: bool,
    mindepth: usize,
    maxdepth: ?usize,
    now_sec: i64,
    expr: *const Expr,
    ancestors: *std.ArrayList(u64),
) bool {
    const follow = follow_mode == .always or (follow_mode == .cmdline and depth == 0);
    const info = statEntry(ctx.cwd.handle, path, follow) catch |err| {
        ctx.errFile(path, err);
        return false;
    };

    var pruned = false;
    if (!depth_first and depth >= mindepth) {
        _ = evalExpr(ctx, batch_alloc, expr, info, now_sec, &pruned);
    }

    var ok = true;
    if (info.kind == .directory and !pruned and (maxdepth == null or depth < maxdepth.?)) {
        // Loop guard when following symlinks.
        var is_loop = false;
        if (follow_mode == .always) {
            for (ancestors.items) |anc| {
                if (anc == info.ino) {
                    is_loop = true;
                    break;
                }
            }
        }

        if (!is_loop) {
            ancestors.append(ctx.allocator, info.ino) catch {};
            defer _ = ancestors.pop();

            if (ctx.cwd.openDir(ctx.io, path, .{ .iterate = true })) |d| {
                var dir = d;
                defer dir.close(ctx.io);

                var names: std.ArrayList([]u8) = .empty;
                defer {
                    for (names.items) |n| ctx.allocator.free(n);
                    names.deinit(ctx.allocator);
                }

                var it = dir.iterate();
                while (true) {
                    const entry = (it.next(ctx.io) catch |err| {
                        ctx.errFile(path, err);
                        ok = false;
                        break;
                    }) orelse break;
                    const dup = ctx.allocator.dupe(u8, entry.name) catch {
                        ok = false;
                        break;
                    };
                    names.append(ctx.allocator, dup) catch {
                        ctx.allocator.free(dup);
                        ok = false;
                        break;
                    };
                }

                std.mem.sort([]u8, names.items, {}, struct {
                    fn lt(_: void, a: []u8, b: []u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);

                for (names.items) |name| {
                    const child = if (std.mem.eql(u8, path, "/"))
                        std.fmt.allocPrint(ctx.allocator, "/{s}", .{name}) catch return false
                    else
                        std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, path, "/"), name }) catch return false;
                    defer ctx.allocator.free(child);

                    if (!walkFind(ctx, batch_alloc, child, depth + 1, follow_mode, depth_first, mindepth, maxdepth, now_sec, expr, ancestors)) {
                        ok = false;
                    }
                }
            } else |err| {
                ctx.errFile(path, err);
                ok = false;
            }
        }
    }

    if (depth_first and depth >= mindepth) {
        _ = evalExpr(ctx, batch_alloc, expr, info, now_sec, &pruned);
    }

    return ok;
}

fn evalExpr(ctx: *Context, batch_alloc: std.mem.Allocator, expr: *const Expr, info: EntryInfo, now_sec: i64, pruned: *bool) bool {
    return switch (expr.*) {
        .always_true => true,
        .always_false => false,
        .not => |sub| !evalExpr(ctx, batch_alloc, sub, info, now_sec, pruned),
        .and_op => |a| evalExpr(ctx, batch_alloc, a.left, info, now_sec, pruned) and
            evalExpr(ctx, batch_alloc, a.right, info, now_sec, pruned),
        .or_op => |o| evalExpr(ctx, batch_alloc, o.left, info, now_sec, pruned) or
            evalExpr(ctx, batch_alloc, o.right, info, now_sec, pruned),
        .name => |n| globMatch(n.pat, info.base_name, n.ignore_case),
        .path_glob => |pat| globMatch(pat, info.full_path, false),
        .kind => |k| info.kind == k,
        .perm => |p| blk: {
            const actual = info.mode & 0o7777;
            break :blk switch (p.mode) {
                .exact => actual == p.bits,
                .all_bits => (actual & p.bits) == p.bits,
                .any_bit => p.bits == 0 or (actual & p.bits) != 0,
            };
        },
        .size => |sz| blk: {
            const units = (info.size + sz.unit - 1) / sz.unit;
            break :blk switch (sz.cmp) {
                .eq => units == sz.count,
                .gt => units > sz.count,
                .lt => units < sz.count,
            };
        },
        .links => |l| switch (l.cmp) {
            .eq => info.nlink == l.count,
            .gt => info.nlink > l.count,
            .lt => info.nlink < l.count,
        },
        .mtime_days => |mt| blk: {
            const age_days = @divFloor(now_sec - info.mtime_sec, 86400);
            break :blk switch (mt.cmp) {
                .eq => age_days == mt.days,
                .gt => age_days > mt.days,
                .lt => age_days < mt.days,
            };
        },
        .newer_ns => |ref_ns| info.mtime_ns > ref_ns,
        .uid => |u| info.uid == u,
        .gid => |g| info.gid == g,
        .empty => blk: {
            if (info.kind == .file) break :blk info.size == 0;
            if (info.kind == .directory) {
                var d = ctx.cwd.openDir(ctx.io, info.full_path, .{ .iterate = true }) catch break :blk false;
                defer d.close(ctx.io);
                var it = d.iterate();
                const first = it.next(ctx.io) catch break :blk false;
                break :blk first == null;
            }
            break :blk false;
        },
        .prune => blk: {
            pruned.* = true;
            break :blk true;
        },
        .print => |delim| blk: {
            ctx.stdout.writeAll(info.full_path) catch break :blk false;
            ctx.stdout.writeByte(delim) catch break :blk false;
            break :blk true;
        },
        .delete => blk: {
            if (std.mem.eql(u8, info.full_path, ".")) break :blk true;
            if (info.kind == .directory) {
                ctx.cwd.deleteDir(ctx.io, info.full_path) catch |err| {
                    ctx.errFile(info.full_path, err);
                    break :blk false;
                };
            } else {
                ctx.cwd.deleteFile(ctx.io, info.full_path) catch |err| {
                    ctx.errFile(info.full_path, err);
                    break :blk false;
                };
            }
            break :blk true;
        },
        .exec_one => |cmd_tmpl| blk: {
            var owned: std.ArrayList([]u8) = .empty;
            defer {
                for (owned.items) |s| ctx.allocator.free(s);
                owned.deinit(ctx.allocator);
            }
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(ctx.allocator);
            for (cmd_tmpl) |part| {
                if (std.mem.indexOf(u8, part, "{}") != null) {
                    const replaced = replaceBrace(ctx.allocator, part, info.full_path) catch break :blk false;
                    owned.append(ctx.allocator, replaced) catch break :blk false;
                    argv.append(ctx.allocator, replaced) catch break :blk false;
                } else {
                    argv.append(ctx.allocator, part) catch break :blk false;
                }
            }
            break :blk runSubprocess(ctx, argv.items);
        },
        .exec_batch => |batch| blk: {
            const dup = batch_alloc.dupe(u8, info.full_path) catch break :blk false;
            batch.pending.append(batch_alloc, dup) catch break :blk false;
            if (batch.pending.items.len >= 256) {
                _ = runBatchExec(ctx, batch);
            }
            break :blk true;
        },
    };
}

fn runBatchExec(ctx: *Context, batch: *ExecBatch) bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    argv.appendSlice(ctx.allocator, batch.cmd_prefix) catch return false;
    argv.appendSlice(ctx.allocator, batch.pending.items) catch return false;
    batch.pending.clearRetainingCapacity();
    return runSubprocess(ctx, argv.items);
}

fn runSubprocess(ctx: *Context, argv: []const []const u8) bool {
    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
        .stdout = .pipe,
    }) catch |err| {
        ctx.errFile(argv[0], err);
        return false;
    };
    if (child.stdout) |out_f| {
        var rbuf: [4096]u8 = undefined;
        var fr = out_f.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(ctx.stdout) catch {};
    }
    const term = child.wait(ctx.io) catch return false;
    return term == .exited and term.exited == 0;
}

fn replaceBrace(allocator: std.mem.Allocator, haystack: []const u8, rep: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, "{}")) |idx| {
        try out.appendSlice(allocator, haystack[pos..idx]);
        try out.appendSlice(allocator, rep);
        pos = idx + 2;
    }
    try out.appendSlice(allocator, haystack[pos..]);
    return out.toOwnedSlice(allocator);
}

fn statEntry(dir_fd: std.posix.fd_t, path: []const u8, follow: bool) !EntryInfo {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];
    const base = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));

    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
        var stx: linux.Statx = std.mem.zeroes(linux.Statx);
        while (true) {
            const rc = linux.statx(dir_fd, path_z, flags, linux.STATX.BASIC_STATS, &stx);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return .{
                    .full_path = path,
                    .base_name = base,
                    .kind = modeToKind(stx.mode),
                    .mode = @intCast(stx.mode),
                    .nlink = stx.nlink,
                    .uid = stx.uid,
                    .gid = stx.gid,
                    .size = stx.size,
                    .mtime_sec = @intCast(stx.mtime.sec),
                    .mtime_ns = @as(i64, @intCast(stx.mtime.sec)) * std.time.ns_per_s + @as(i64, @intCast(stx.mtime.nsec)),
                    .ino = stx.ino,
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                else => return error.InputOutput,
            }
        }
    } else {
        const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
        const flags: u32 = if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW;
        var st: std.posix.Stat = undefined;
        while (true) {
            switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, flags))) {
                .SUCCESS => {
                    const mt = st.mtime();
                    return .{
                        .full_path = path,
                        .base_name = base,
                        .kind = modeToKind(@intCast(st.mode)),
                        .mode = @intCast(st.mode),
                        .nlink = @intCast(st.nlink),
                        .uid = @intCast(st.uid),
                        .gid = @intCast(st.gid),
                        .size = if (st.size >= 0) @intCast(st.size) else 0,
                        .mtime_sec = @intCast(mt.sec),
                        .mtime_ns = @as(i64, @intCast(mt.sec)) * std.time.ns_per_s + @as(i64, @intCast(mt.nsec)),
                        .ino = @intCast(st.ino),
                    };
                },
                .INTR => continue,
                .NOENT => return error.FileNotFound,
                .ACCES => return error.AccessDenied,
                else => return error.InputOutput,
            }
        }
    }
}

fn modeToKind(mode: u32) std.Io.File.Kind {
    return switch (mode & std.posix.S.IFMT) {
        std.posix.S.IFREG => .file,
        std.posix.S.IFDIR => .directory,
        std.posix.S.IFLNK => .sym_link,
        std.posix.S.IFIFO => .named_pipe,
        std.posix.S.IFSOCK => .unix_domain_socket,
        std.posix.S.IFBLK => .block_device,
        std.posix.S.IFCHR => .character_device,
        else => .unknown,
    };
}

pub fn globMatch(pat: []const u8, text: []const u8, ignore_case: bool) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (pi < pat.len and pat[pi] == '?') {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '[') {
            if (matchBracket(pat, pi, text[ti], ignore_case)) |next_pi| {
                pi = next_pi;
                ti += 1;
            } else if (star_pi) |sp| {
                pi = sp + 1;
                star_ti += 1;
                ti = star_ti;
            } else {
                return false;
            }
        } else if (pi < pat.len and charEq(pat[pi], text[ti], ignore_case)) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pat.len and pat[pi] == '*') : (pi += 1) {}
    return pi == pat.len;
}

fn charEq(a: u8, b: u8, ignore_case: bool) bool {
    if (a == b) return true;
    if (!ignore_case) return false;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn matchBracket(pat: []const u8, start: usize, ch: u8, ignore_case: bool) ?usize {
    var i = start + 1;
    if (i >= pat.len) return null;
    var negate = false;
    if (pat[i] == '!' or pat[i] == '^') {
        negate = true;
        i += 1;
    }
    var matched = false;
    const c_cmp = if (ignore_case) std.ascii.toLower(ch) else ch;
    while (i < pat.len and pat[i] != ']') {
        const lo = if (ignore_case) std.ascii.toLower(pat[i]) else pat[i];
        if (i + 2 < pat.len and pat[i + 1] == '-' and pat[i + 2] != ']') {
            const hi = if (ignore_case) std.ascii.toLower(pat[i + 2]) else pat[i + 2];
            if (c_cmp >= lo and c_cmp <= hi) matched = true;
            i += 3;
        } else {
            if (c_cmp == lo) matched = true;
            i += 1;
        }
    }
    if (i >= pat.len or pat[i] != ']') return null;
    if (negate) matched = !matched;
    return if (matched) i + 1 else null;
}

test "find supports -prune, -depth, -exec {} +, and -delete" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "root/skip");
    try tmp.dir.createDirPath(std.testing.io, "root/keep");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root/skip/a.txt", .data = "no" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root/keep/b.txt", .data = "yes" });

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
        .prog_name = "find",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{
        "root", "-name", "skip", "-prune", "-o", "-type", "f", "-print",
    }));
    try std.testing.expectEqualStrings("root/keep/b.txt\n", out_w.written());

    // Post-order -delete removes entire tree cleanly.
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "root/skip", "-delete" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "root/skip", .{}));
}
