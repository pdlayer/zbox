const std = @import("std");

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.IsDir => "Is a directory",
        error.NotDir => "Not a directory",
        error.PathAlreadyExists => "File exists",
        error.DirNotEmpty => "Directory not empty",
        error.NameTooLong => "File name too long",
        error.SymLinkLoop => "Too many levels of symbolic links",
        error.InputOutput => "Input/output error",
        error.NoSpaceLeft => "No space left on device",
        error.ReadOnlyFileSystem => "Read-only file system",
        error.BrokenPipe => "Broken pipe",
        error.FileTooBig => "File too large",
        error.ProcessFdQuotaExceeded => "Too many open files",
        error.SystemFdQuotaExceeded => "Too many open files in system",
        error.OutOfMemory => "Cannot allocate memory",
        error.BadPathName => "Invalid path",
        else => @errorName(err),
    };
}

/// Format a byte count in compact human-readable binary units (e.g. "0", "512", "1.5K", "12M").
pub fn formatHumanSize(bytes: u64, buf: []u8) []const u8 {
    if (bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d}", .{bytes}) catch "?";
    }
    const units = "KMGTPE";
    var val: f64 = @floatFromInt(bytes);
    var unit_idx: usize = 0;
    while (val >= 1024.0 and unit_idx < units.len) {
        val /= 1024.0;
        if (val < 1024.0 or unit_idx + 1 == units.len) break;
        unit_idx += 1;
    }
    const unit = units[unit_idx];
    if (val < 10.0) {
        return std.fmt.bufPrint(buf, "{d:.1}{c}", .{ val, unit }) catch "?";
    }
    const rounded: u64 = @intFromFloat(@round(val));
    return std.fmt.bufPrint(buf, "{d}{c}", .{ rounded, unit }) catch "?";
}

pub const SizeParseError = error{
    InvalidSize,
    Overflow,
};

/// Parse a non-negative integer with optional POSIX/GNU size suffix:
/// b (512), kB (1000), K/KiB (1024), MB (1000^2), M/MiB (1024^2),
/// GB (1000^3), G/GiB (1024^3), TB (1000^4), T/TiB (1024^4).
pub fn parseByteSize(raw: []const u8) SizeParseError!u64 {
    if (raw.len == 0) return error.InvalidSize;

    var digit_end: usize = 0;
    while (digit_end < raw.len and std.ascii.isDigit(raw[digit_end])) : (digit_end += 1) {}
    if (digit_end == 0) return error.InvalidSize;

    const base = std.fmt.parseInt(u64, raw[0..digit_end], 10) catch |err| switch (err) {
        error.Overflow => return error.Overflow,
        else => return error.InvalidSize,
    };

    const suffix = raw[digit_end..];
    const mult: u64 = if (suffix.len == 0)
        1
    else if (std.mem.eql(u8, suffix, "b"))
        512
    else if (std.mem.eql(u8, suffix, "kB"))
        1000
    else if (std.mem.eql(u8, suffix, "K") or std.mem.eql(u8, suffix, "KiB") or std.mem.eql(u8, suffix, "k"))
        1024
    else if (std.mem.eql(u8, suffix, "MB"))
        1000 * 1000
    else if (std.mem.eql(u8, suffix, "M") or std.mem.eql(u8, suffix, "MiB"))
        1024 * 1024
    else if (std.mem.eql(u8, suffix, "GB"))
        1000 * 1000 * 1000
    else if (std.mem.eql(u8, suffix, "G") or std.mem.eql(u8, suffix, "GiB"))
        1024 * 1024 * 1024
    else if (std.mem.eql(u8, suffix, "TB"))
        1000 * 1000 * 1000 * 1000
    else if (std.mem.eql(u8, suffix, "T") or std.mem.eql(u8, suffix, "TiB"))
        1024 * 1024 * 1024 * 1024
    else
        return error.InvalidSize;

    return std.math.mul(u64, base, mult) catch return error.Overflow;
}

test "formatHumanSize formats bytes and units" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatHumanSize(0, &buf));
    try std.testing.expectEqualStrings("512", formatHumanSize(512, &buf));
    try std.testing.expectEqualStrings("1.0K", formatHumanSize(1024, &buf));
    try std.testing.expectEqualStrings("1.5K", formatHumanSize(1536, &buf));
    try std.testing.expectEqualStrings("12K", formatHumanSize(12 * 1024, &buf));
    try std.testing.expectEqualStrings("2.0M", formatHumanSize(2 * 1024 * 1024, &buf));
}

test "parseByteSize parses plain numbers and suffixes" {
    try std.testing.expectEqual(@as(u64, 42), try parseByteSize("42"));
    try std.testing.expectEqual(@as(u64, 1024), try parseByteSize("1K"));
    try std.testing.expectEqual(@as(u64, 1000), try parseByteSize("1kB"));
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), try parseByteSize("2MiB"));
    try std.testing.expectEqual(@as(u64, 512 * 3), try parseByteSize("3b"));
    try std.testing.expectError(error.InvalidSize, parseByteSize(""));
    try std.testing.expectError(error.InvalidSize, parseByteSize("12X"));
}
