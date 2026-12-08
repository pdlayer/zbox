const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "getopt",
    .summary = "parse command options",
    .run = run,
};

const LongSpec = struct {
    name: []const u8,
    arg_kind: enum { none, required, optional },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing optstring argument", .{});
        return 2;
    }
    if (std.mem.eql(u8, args[0], "--help")) {
        ctx.stdout.writeAll("Usage: getopt [-o OPTSTRING] [-l LONGOPTS] [-n NAME] [-q] [-u] -- PARAMS...\n") catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, args[0], "--version")) {
        ctx.stdout.print("getopt (zbox) {s}\n", .{build_options.version}) catch return 1;
        return 0;
    }

    var optstring: ?[]const u8 = null;
    var long_specs: std.ArrayList(LongSpec) = .empty;
    defer long_specs.deinit(ctx.allocator);
    var prog_name: []const u8 = "getopt";
    var quiet = false;
    var unquoted = false;
    var enhanced = false;

    var idx: usize = 0;
    // Detect enhanced mode vs traditional `getopt OPTSTRING PARAMS...`.
    if (args[0].len > 0 and args[0][0] == '-') {
        enhanced = true;
        while (idx < args.len) {
            const a = args[idx];
            idx += 1;
            if (std.mem.eql(u8, a, "--")) break;
            if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--options")) {
                if (idx >= args.len) return 2;
                optstring = args[idx];
                idx += 1;
            } else if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--longoptions")) {
                if (idx >= args.len) return 2;
                parseLongSpecs(ctx.allocator, &long_specs, args[idx]) catch return 2;
                idx += 1;
            } else if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--name")) {
                if (idx >= args.len) return 2;
                prog_name = args[idx];
                idx += 1;
            } else if (std.mem.eql(u8, a, "-q") or std.mem.eql(u8, a, "--quiet")) {
                quiet = true;
            } else if (std.mem.eql(u8, a, "-u") or std.mem.eql(u8, a, "--unquoted")) {
                unquoted = true;
            } else if (std.mem.eql(u8, a, "-T") or std.mem.eql(u8, a, "--test")) {
                return 4;
            } else if (a.len > 0 and a[0] != '-') {
                optstring = a;
                break;
            }
        }
    } else {
        optstring = args[0];
        idx = 1;
        unquoted = true;
    }

    const opts = optstring orelse "";
    const params = args[idx..];

    var out_opts: std.ArrayList([]const u8) = .empty;
    defer out_opts.deinit(ctx.allocator);
    var out_pos: std.ArrayList([]const u8) = .empty;
    defer out_pos.deinit(ctx.allocator);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| ctx.allocator.free(s);
        owned.deinit(ctx.allocator);
    }

    var status: u8 = 0;
    var pi: usize = 0;
    var end_opts = false;

    while (pi < params.len) {
        const p = params[pi];
        pi += 1;
        if (end_opts or p.len < 2 or p[0] != '-') {
            out_pos.append(ctx.allocator, p) catch return 2;
            continue;
        }
        if (std.mem.eql(u8, p, "--")) {
            end_opts = true;
            continue;
        }
        if (enhanced and std.mem.startsWith(u8, p, "--")) {
            const body = p[2..];
            const eq = std.mem.indexOfScalar(u8, body, '=');
            const name = if (eq) |e| body[0..e] else body;
            const val_opt: ?[]const u8 = if (eq) |e| body[e + 1 ..] else null;

            var found: ?LongSpec = null;
            for (long_specs.items) |ls| {
                if (std.mem.eql(u8, ls.name, name)) {
                    found = ls;
                    break;
                }
            }
            if (found) |ls| {
                const flag = std.fmt.allocPrint(ctx.allocator, "--{s}", .{ls.name}) catch return 2;
                owned.append(ctx.allocator, flag) catch return 2;
                out_opts.append(ctx.allocator, flag) catch return 2;
                switch (ls.arg_kind) {
                    .none => {},
                    .required => {
                        if (val_opt) |v| {
                            out_opts.append(ctx.allocator, v) catch return 2;
                        } else if (pi < params.len) {
                            out_opts.append(ctx.allocator, params[pi]) catch return 2;
                            pi += 1;
                        } else {
                            if (!quiet) ctx.stderr.print("{s}: option '--{s}' requires an argument\n", .{ prog_name, ls.name }) catch {};
                            status = 1;
                        }
                    },
                    .optional => {
                        out_opts.append(ctx.allocator, val_opt orelse "") catch return 2;
                    },
                }
            } else {
                if (!quiet) ctx.stderr.print("{s}: unrecognized option '--{s}'\n", .{ prog_name, name }) catch {};
                status = 1;
            }
            continue;
        }

        // Short options
        var ci: usize = 1;
        while (ci < p.len) : (ci += 1) {
            const ch = p[ci];
            const kind = lookupShort(opts, ch) orelse {
                if (!quiet) ctx.stderr.print("{s}: invalid option -- '{c}'\n", .{ prog_name, ch }) catch {};
                status = 1;
                continue;
            };
            const flag = std.fmt.allocPrint(ctx.allocator, "-{c}", .{ch}) catch return 2;
            owned.append(ctx.allocator, flag) catch return 2;
            out_opts.append(ctx.allocator, flag) catch return 2;
            switch (kind) {
                .none => {},
                .required => {
                    if (ci + 1 < p.len) {
                        out_opts.append(ctx.allocator, p[ci + 1 ..]) catch return 2;
                        break;
                    } else if (pi < params.len) {
                        out_opts.append(ctx.allocator, params[pi]) catch return 2;
                        pi += 1;
                        break;
                    } else {
                        if (!quiet) ctx.stderr.print("{s}: option requires an argument -- '{c}'\n", .{ prog_name, ch }) catch {};
                        status = 1;
                        break;
                    }
                },
                .optional => {
                    if (ci + 1 < p.len) {
                        out_opts.append(ctx.allocator, p[ci + 1 ..]) catch return 2;
                        break;
                    } else {
                        out_opts.append(ctx.allocator, "") catch return 2;
                    }
                },
            }
        }
    }

    for (out_opts.items) |tok| {
        if (tok.len > 0 and tok[0] == '-' and (tok.len == 2 or std.mem.startsWith(u8, tok, "--"))) {
            ctx.stdout.print(" {s}", .{tok}) catch return 2;
        } else {
            writeToken(ctx.stdout, tok, unquoted) catch return 2;
        }
    }
    ctx.stdout.writeAll(" --") catch return 2;
    for (out_pos.items) |tok| {
        writeToken(ctx.stdout, tok, unquoted) catch return 2;
    }
    ctx.stdout.writeByte('\n') catch return 2;
    return status;
}

fn writeToken(w: *std.Io.Writer, tok: []const u8, unquoted: bool) !void {
    if (unquoted) {
        try w.print(" {s}", .{tok});
        return;
    }
    try w.writeAll(" '");
    for (tok) |ch| {
        if (ch == '\'') {
            try w.writeAll("'\\''");
        } else {
            try w.writeByte(ch);
        }
    }
    try w.writeByte('\'');
}

fn lookupShort(optstring: []const u8, ch: u8) ?enum { none, required, optional } {
    var i: usize = 0;
    while (i < optstring.len) : (i += 1) {
        if (optstring[i] == ':') continue;
        if (optstring[i] == ch) {
            if (i + 1 < optstring.len and optstring[i + 1] == ':') {
                if (i + 2 < optstring.len and optstring[i + 2] == ':') return .optional;
                return .required;
            }
            return .none;
        }
    }
    return null;
}

fn parseLongSpecs(allocator: std.mem.Allocator, list: *std.ArrayList(LongSpec), spec: []const u8) !void {
    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (std.mem.endsWith(u8, raw, "::")) {
            try list.append(allocator, .{ .name = raw[0 .. raw.len - 2], .arg_kind = .optional });
        } else if (std.mem.endsWith(u8, raw, ":")) {
            try list.append(allocator, .{ .name = raw[0 .. raw.len - 1], .arg_kind = .required });
        } else {
            try list.append(allocator, .{ .name = raw, .arg_kind = .none });
        }
    }
}
