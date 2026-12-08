const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "stty",
    .summary = "change and print terminal line settings",
    .run = run,
};

const help_text =
    \\Usage: stty [-F DEVICE] [-a|-g] [SETTING]...
    \\Print or change terminal characteristics.
    \\
    \\  -a, --all         print all current settings in human-readable form
    \\  -g, --save        print all current settings in a stty-readable form
    \\  -F, --file=DEVICE open and use the specified DEVICE instead of stdin
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Settings: size, speed, raw, -raw, cooked, sane, rows N, cols N,
    \\  [-]echo, [-]icanon, [-]isig, [-]iexten, [-]icrnl, [-]inlcr,
    \\  [-]ixon, [-]ixoff, [-]opost, [-]onlcr, [-]clocal, [-]cread, [-]hupcl,
    \\  intr CHAR, quit CHAR, erase CHAR, kill CHAR, eof CHAR, susp CHAR, min N, time N
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (builtin.os.tag != .linux) {
        ctx.errPrint("stty requires Linux", .{});
        return 1;
    }

    var print_all = false;
    var print_save = false;
    var dev_path: ?[]const u8 = null;
    var settings: std.ArrayList([]const u8) = .empty;
    defer settings.deinit(ctx.allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, a, "--version")) {
            ctx.stdout.print("stty (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "--all")) {
            print_all = true;
        } else if (std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "--save")) {
            print_save = true;
        } else if (std.mem.eql(u8, a, "-F") or std.mem.eql(u8, a, "--file")) {
            if (i + 1 >= args.len) {
                ctx.errPrint("option '{s}' requires an argument", .{a});
                return 1;
            }
            i += 1;
            dev_path = args[i];
        } else if (std.mem.startsWith(u8, a, "--file=")) {
            dev_path = a["--file=".len..];
        } else if (std.mem.startsWith(u8, a, "-F") and a.len > 2) {
            dev_path = a[2..];
        } else {
            settings.append(ctx.allocator, a) catch return 1;
        }
    }

    var opened_file: ?std.Io.File = null;
    defer if (opened_file) |f| f.close(ctx.io);

    const fd: std.posix.fd_t = if (dev_path) |dp| blk: {
        const f = ctx.cwd.openFile(ctx.io, dp, .{ .mode = .read_write }) catch |err| {
            ctx.errFile(dp, err);
            return 1;
        };
        opened_file = f;
        break :blk f.handle;
    } else std.posix.STDIN_FILENO;

    var tio: std.os.linux.termios = std.mem.zeroes(std.os.linux.termios);
    if (@as(isize, @bitCast(std.os.linux.ioctl(fd, std.os.linux.T.CGETS, @intFromPtr(&tio)))) < 0) {
        ctx.errPrint("standard input: Inappropriate ioctl for device", .{});
        return 1;
    }

    var ws: std.posix.winsize = std.mem.zeroes(std.posix.winsize);
    const has_ws = @as(isize, @bitCast(std.os.linux.ioctl(fd, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws)))) >= 0;

    if (settings.items.len == 0) {
        if (print_save) {
            ctx.stdout.print("{x}:{x}:{x}:{x}", .{
                @as(u32, @bitCast(tio.iflag)),
                @as(u32, @bitCast(tio.oflag)),
                @as(u32, @bitCast(tio.cflag)),
                @as(u32, @bitCast(tio.lflag)),
            }) catch return 1;
            for (tio.cc) |c| ctx.stdout.print(":{x}", .{c}) catch return 1;
            ctx.stdout.writeByte('\n') catch return 1;
            return 0;
        }
        if (print_all) {
            printAll(ctx.stdout, &tio, if (has_ws) ws else null) catch return 1;
            return 0;
        }
        ctx.stdout.print("speed {d} baud; line = {d};\n", .{ baudRate(tio.cflag), tio.line }) catch return 1;
        return 0;
    }

    var modified_tio = false;
    var modified_ws = false;

    var si: usize = 0;
    while (si < settings.items.len) : (si += 1) {
        const s = settings.items[si];
        if (std.mem.eql(u8, s, "size")) {
            if (!has_ws) {
                ctx.errPrint("unable to get window size", .{});
                return 1;
            }
            ctx.stdout.print("{d} {d}\n", .{ ws.row, ws.col }) catch return 1;
        } else if (std.mem.eql(u8, s, "speed")) {
            ctx.stdout.print("{d}\n", .{baudRate(tio.cflag)}) catch return 1;
        } else if (std.mem.eql(u8, s, "rows")) {
            if (si + 1 >= settings.items.len) return 1;
            si += 1;
            ws.row = std.fmt.parseInt(u16, settings.items[si], 10) catch return 1;
            modified_ws = true;
        } else if (std.mem.eql(u8, s, "cols") or std.mem.eql(u8, s, "columns")) {
            if (si + 1 >= settings.items.len) return 1;
            si += 1;
            ws.col = std.fmt.parseInt(u16, settings.items[si], 10) catch return 1;
            modified_ws = true;
        } else if (std.mem.eql(u8, s, "raw")) {
            tio.iflag.IGNBRK = false;
            tio.iflag.BRKINT = false;
            tio.iflag.PARMRK = false;
            tio.iflag.ISTRIP = false;
            tio.iflag.INLCR = false;
            tio.iflag.IGNCR = false;
            tio.iflag.ICRNL = false;
            tio.iflag.IXON = false;
            tio.oflag.OPOST = false;
            tio.lflag.ECHO = false;
            tio.lflag.ECHONL = false;
            tio.lflag.ICANON = false;
            tio.lflag.ISIG = false;
            tio.lflag.IEXTEN = false;
            tio.cc[@backingInt(std.os.linux.V.MIN)] = 1;
            tio.cc[@backingInt(std.os.linux.V.TIME)] = 0;
            modified_tio = true;
        } else if (std.mem.eql(u8, s, "-raw") or std.mem.eql(u8, s, "cooked") or std.mem.eql(u8, s, "sane")) {
            tio.iflag.ICRNL = true;
            tio.iflag.IXON = true;
            tio.oflag.OPOST = true;
            tio.oflag.ONLCR = true;
            tio.lflag.ECHO = true;
            tio.lflag.ECHOE = true;
            tio.lflag.ECHOK = true;
            tio.lflag.ICANON = true;
            tio.lflag.ISIG = true;
            tio.lflag.IEXTEN = true;
            modified_tio = true;
        } else if (applyBoolFlag(&tio, s)) {
            modified_tio = true;
        } else if (parseCCIndex(s)) |cc_idx| {
            if (si + 1 >= settings.items.len) {
                ctx.errPrint("missing argument to '{s}'", .{s});
                return 1;
            }
            si += 1;
            tio.cc[cc_idx] = parseCCVal(settings.items[si]) orelse {
                ctx.errPrint("invalid control char '{s}'", .{settings.items[si]});
                return 1;
            };
            modified_tio = true;
        } else {
            ctx.errPrint("invalid argument '{s}'", .{s});
            return 1;
        }
    }

    if (modified_tio) {
        if (@as(isize, @bitCast(std.os.linux.ioctl(fd, std.os.linux.T.CSETS, @intFromPtr(&tio)))) < 0) {
            ctx.errPrint("unable to apply terminal settings", .{});
            return 1;
        }
    }
    if (modified_ws) {
        if (@as(isize, @bitCast(std.os.linux.ioctl(fd, std.os.linux.T.IOCSWINSZ, @intFromPtr(&ws)))) < 0) {
            ctx.errPrint("unable to set window size", .{});
            return 1;
        }
    }
    return 0;
}

fn applyBoolFlag(tio: *std.os.linux.termios, raw: []const u8) bool {
    const neg = raw.len > 0 and raw[0] == '-';
    const name = if (neg) raw[1..] else raw;
    const val = !neg;

    if (std.mem.eql(u8, name, "echo")) tio.lflag.ECHO = val else if (std.mem.eql(u8, name, "echoe")) tio.lflag.ECHOE = val else if (std.mem.eql(u8, name, "echok")) tio.lflag.ECHOK = val else if (std.mem.eql(u8, name, "echonl")) tio.lflag.ECHONL = val else if (std.mem.eql(u8, name, "icanon")) tio.lflag.ICANON = val else if (std.mem.eql(u8, name, "isig")) tio.lflag.ISIG = val else if (std.mem.eql(u8, name, "iexten")) tio.lflag.IEXTEN = val else if (std.mem.eql(u8, name, "icrnl")) tio.iflag.ICRNL = val else if (std.mem.eql(u8, name, "inlcr")) tio.iflag.INLCR = val else if (std.mem.eql(u8, name, "igncr")) tio.iflag.IGNCR = val else if (std.mem.eql(u8, name, "ixon")) tio.iflag.IXON = val else if (std.mem.eql(u8, name, "ixoff")) tio.iflag.IXOFF = val else if (std.mem.eql(u8, name, "opost")) tio.oflag.OPOST = val else if (std.mem.eql(u8, name, "onlcr")) tio.oflag.ONLCR = val else if (std.mem.eql(u8, name, "clocal")) tio.cflag.CLOCAL = val else if (std.mem.eql(u8, name, "cread")) tio.cflag.CREAD = val else if (std.mem.eql(u8, name, "hupcl")) tio.cflag.HUPCL = val else return false;
    return true;
}

fn parseCCIndex(name: []const u8) ?usize {
    const V = std.os.linux.V;
    if (std.mem.eql(u8, name, "intr")) return @backingInt(V.INTR);
    if (std.mem.eql(u8, name, "quit")) return @backingInt(V.QUIT);
    if (std.mem.eql(u8, name, "erase")) return @backingInt(V.ERASE);
    if (std.mem.eql(u8, name, "kill")) return @backingInt(V.KILL);
    if (std.mem.eql(u8, name, "eof")) return @backingInt(V.EOF);
    if (std.mem.eql(u8, name, "susp")) return @backingInt(V.SUSP);
    if (std.mem.eql(u8, name, "min")) return @backingInt(V.MIN);
    if (std.mem.eql(u8, name, "time")) return @backingInt(V.TIME);
    return null;
}

fn parseCCVal(s: []const u8) ?u8 {
    if (std.mem.eql(u8, s, "undef") or std.mem.eql(u8, s, "^-")) return 0;
    if (s.len == 2 and s[0] == '^') {
        if (s[1] == '?') return 127;
        return std.ascii.toUpper(s[1]) & 0x1f;
    }
    if (std.fmt.parseInt(u8, s, 10)) |n| return n else |_| {}
    if (s.len == 1) return s[0];
    return null;
}

fn baudRate(cflag: std.os.linux.tc_cflag_t) u32 {
    const raw: u32 = @bitCast(cflag);
    return switch (raw & 0o10017) {
        0o00000 => 0,
        0o00001 => 50,
        0o00002 => 75,
        0o00003 => 110,
        0o00004 => 134,
        0o00005 => 150,
        0o00006 => 200,
        0o00007 => 300,
        0o00010 => 600,
        0o00011 => 1200,
        0o00012 => 1800,
        0o00013 => 2400,
        0o00014 => 4800,
        0o00015 => 9600,
        0o00016 => 19200,
        0o00017 => 38400,
        0o10001 => 57600,
        0o10002 => 115200,
        0o10003 => 230400,
        else => 38400,
    };
}

fn fmtCC(c: u8, buf: *[8]u8) []const u8 {
    if (c == 0) return "<undef>";
    if (c == 127) return "^?";
    if (c < 32) {
        buf[0] = '^';
        buf[1] = c + '@';
        return buf[0..2];
    }
    buf[0] = c;
    return buf[0..1];
}

fn printAll(w: *std.Io.Writer, tio: *const std.os.linux.termios, ws_opt: ?std.posix.winsize) !void {
    if (ws_opt) |ws| {
        try w.print("speed {d} baud; rows {d}; columns {d}; line = {d};\n", .{
            baudRate(tio.cflag), ws.row, ws.col, tio.line,
        });
    } else {
        try w.print("speed {d} baud; line = {d};\n", .{ baudRate(tio.cflag), tio.line });
    }
    const V = std.os.linux.V;
    var b: [6][8]u8 = undefined;
    try w.print("intr = {s}; quit = {s}; erase = {s}; kill = {s}; eof = {s}; susp = {s};\n", .{
        fmtCC(tio.cc[@backingInt(V.INTR)], &b[0]),
        fmtCC(tio.cc[@backingInt(V.QUIT)], &b[1]),
        fmtCC(tio.cc[@backingInt(V.ERASE)], &b[2]),
        fmtCC(tio.cc[@backingInt(V.KILL)], &b[3]),
        fmtCC(tio.cc[@backingInt(V.EOF)], &b[4]),
        fmtCC(tio.cc[@backingInt(V.SUSP)], &b[5]),
    });
    try w.print("{s}icrnl {s}ixon {s}opost {s}onlcr {s}isig {s}icanon {s}iexten {s}echo {s}echoe {s}echok\n", .{
        if (tio.iflag.ICRNL) "" else "-",
        if (tio.iflag.IXON) "" else "-",
        if (tio.oflag.OPOST) "" else "-",
        if (tio.oflag.ONLCR) "" else "-",
        if (tio.lflag.ISIG) "" else "-",
        if (tio.lflag.ICANON) "" else "-",
        if (tio.lflag.IEXTEN) "" else "-",
        if (tio.lflag.ECHO) "" else "-",
        if (tio.lflag.ECHOE) "" else "-",
        if (tio.lflag.ECHOK) "" else "-",
    });
}
