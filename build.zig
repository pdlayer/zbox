const std = @import("std");

const AppletDef = struct {
    cli_name: []const u8,
    opt_name: []const u8,
};

const all_applets = [_]AppletDef{
    .{ .cli_name = "[", .opt_name = "lbracket" },
    .{ .cli_name = "arch", .opt_name = "arch" },
    .{ .cli_name = "awk", .opt_name = "awk" },
    .{ .cli_name = "b2sum", .opt_name = "b2sum" },
    .{ .cli_name = "base32", .opt_name = "base32" },
    .{ .cli_name = "base64", .opt_name = "base64" },
    .{ .cli_name = "basename", .opt_name = "basename" },
    .{ .cli_name = "cal", .opt_name = "cal" },
    .{ .cli_name = "cat", .opt_name = "cat" },
    .{ .cli_name = "chgrp", .opt_name = "chgrp" },
    .{ .cli_name = "chmod", .opt_name = "chmod" },
    .{ .cli_name = "chown", .opt_name = "chown" },
    .{ .cli_name = "chroot", .opt_name = "chroot" },
    .{ .cli_name = "cksum", .opt_name = "cksum" },
    .{ .cli_name = "clear", .opt_name = "clear" },
    .{ .cli_name = "cmp", .opt_name = "cmp" },
    .{ .cli_name = "column", .opt_name = "column" },
    .{ .cli_name = "comm", .opt_name = "comm" },
    .{ .cli_name = "cp", .opt_name = "cp" },
    .{ .cli_name = "cut", .opt_name = "cut" },
    .{ .cli_name = "date", .opt_name = "date" },
    .{ .cli_name = "dd", .opt_name = "dd" },
    .{ .cli_name = "df", .opt_name = "df" },
    .{ .cli_name = "diff", .opt_name = "diff" },
    .{ .cli_name = "dir", .opt_name = "dir" },
    .{ .cli_name = "dirname", .opt_name = "dirname" },
    .{ .cli_name = "du", .opt_name = "du" },
    .{ .cli_name = "echo", .opt_name = "echo" },
    .{ .cli_name = "egrep", .opt_name = "egrep" },
    .{ .cli_name = "env", .opt_name = "env" },
    .{ .cli_name = "expand", .opt_name = "expand" },
    .{ .cli_name = "expr", .opt_name = "expr" },
    .{ .cli_name = "factor", .opt_name = "factor" },
    .{ .cli_name = "fallocate", .opt_name = "fallocate" },
    .{ .cli_name = "false", .opt_name = "false" },
    .{ .cli_name = "fgrep", .opt_name = "fgrep" },
    .{ .cli_name = "find", .opt_name = "find" },
    .{ .cli_name = "flock", .opt_name = "flock" },
    .{ .cli_name = "fmt", .opt_name = "fmt" },
    .{ .cli_name = "fold", .opt_name = "fold" },
    .{ .cli_name = "free", .opt_name = "free" },
    .{ .cli_name = "getopt", .opt_name = "getopt" },
    .{ .cli_name = "grep", .opt_name = "grep" },
    .{ .cli_name = "groups", .opt_name = "groups" },
    .{ .cli_name = "gunzip", .opt_name = "gunzip" },
    .{ .cli_name = "gzcat", .opt_name = "gzcat" },
    .{ .cli_name = "gzip", .opt_name = "gzip" },
    .{ .cli_name = "hd", .opt_name = "hd" },
    .{ .cli_name = "head", .opt_name = "head" },
    .{ .cli_name = "hexdump", .opt_name = "hexdump" },
    .{ .cli_name = "hostid", .opt_name = "hostid" },
    .{ .cli_name = "hostname", .opt_name = "hostname" },
    .{ .cli_name = "id", .opt_name = "id" },
    .{ .cli_name = "install", .opt_name = "install" },
    .{ .cli_name = "join", .opt_name = "join" },
    .{ .cli_name = "kill", .opt_name = "kill" },
    .{ .cli_name = "killall", .opt_name = "killall" },
    .{ .cli_name = "link", .opt_name = "link" },
    .{ .cli_name = "ln", .opt_name = "ln" },
    .{ .cli_name = "logname", .opt_name = "logname" },
    .{ .cli_name = "ls", .opt_name = "ls" },
    .{ .cli_name = "mcookie", .opt_name = "mcookie" },
    .{ .cli_name = "md5", .opt_name = "md5" },
    .{ .cli_name = "md5sum", .opt_name = "md5sum" },
    .{ .cli_name = "mkdir", .opt_name = "mkdir" },
    .{ .cli_name = "mkfifo", .opt_name = "mkfifo" },
    .{ .cli_name = "mknod", .opt_name = "mknod" },
    .{ .cli_name = "mktemp", .opt_name = "mktemp" },
    .{ .cli_name = "mv", .opt_name = "mv" },
    .{ .cli_name = "nice", .opt_name = "nice" },
    .{ .cli_name = "nl", .opt_name = "nl" },
    .{ .cli_name = "nohup", .opt_name = "nohup" },
    .{ .cli_name = "nproc", .opt_name = "nproc" },
    .{ .cli_name = "od", .opt_name = "od" },
    .{ .cli_name = "paste", .opt_name = "paste" },
    .{ .cli_name = "patch", .opt_name = "patch" },
    .{ .cli_name = "pathchk", .opt_name = "pathchk" },
    .{ .cli_name = "pgrep", .opt_name = "pgrep" },
    .{ .cli_name = "pidof", .opt_name = "pidof" },
    .{ .cli_name = "pkill", .opt_name = "pkill" },
    .{ .cli_name = "printenv", .opt_name = "printenv" },
    .{ .cli_name = "printf", .opt_name = "printf" },
    .{ .cli_name = "ps", .opt_name = "ps" },
    .{ .cli_name = "pwd", .opt_name = "pwd" },
    .{ .cli_name = "readlink", .opt_name = "readlink" },
    .{ .cli_name = "realpath", .opt_name = "realpath" },
    .{ .cli_name = "renice", .opt_name = "renice" },
    .{ .cli_name = "rev", .opt_name = "rev" },
    .{ .cli_name = "rgrep", .opt_name = "rgrep" },
    .{ .cli_name = "rm", .opt_name = "rm" },
    .{ .cli_name = "rmdir", .opt_name = "rmdir" },
    .{ .cli_name = "sed", .opt_name = "sed" },
    .{ .cli_name = "seq", .opt_name = "seq" },
    .{ .cli_name = "setsid", .opt_name = "setsid" },
    .{ .cli_name = "sha1", .opt_name = "sha1" },
    .{ .cli_name = "sha1sum", .opt_name = "sha1sum" },
    .{ .cli_name = "sha224", .opt_name = "sha224" },
    .{ .cli_name = "sha224sum", .opt_name = "sha224sum" },
    .{ .cli_name = "sha256", .opt_name = "sha256" },
    .{ .cli_name = "sha256sum", .opt_name = "sha256sum" },
    .{ .cli_name = "sha384", .opt_name = "sha384" },
    .{ .cli_name = "sha384sum", .opt_name = "sha384sum" },
    .{ .cli_name = "sha512", .opt_name = "sha512" },
    .{ .cli_name = "sha512sum", .opt_name = "sha512sum" },
    .{ .cli_name = "shred", .opt_name = "shred" },
    .{ .cli_name = "shuf", .opt_name = "shuf" },
    .{ .cli_name = "sleep", .opt_name = "sleep" },
    .{ .cli_name = "sort", .opt_name = "sort" },
    .{ .cli_name = "split", .opt_name = "split" },
    .{ .cli_name = "stat", .opt_name = "stat" },
    .{ .cli_name = "strings", .opt_name = "strings" },
    .{ .cli_name = "stty", .opt_name = "stty" },
    .{ .cli_name = "sum", .opt_name = "sum" },
    .{ .cli_name = "sync", .opt_name = "sync" },
    .{ .cli_name = "tac", .opt_name = "tac" },
    .{ .cli_name = "tail", .opt_name = "tail" },
    .{ .cli_name = "tar", .opt_name = "tar" },
    .{ .cli_name = "tee", .opt_name = "tee" },
    .{ .cli_name = "test", .opt_name = "test" },
    .{ .cli_name = "time", .opt_name = "time" },
    .{ .cli_name = "timeout", .opt_name = "timeout" },
    .{ .cli_name = "touch", .opt_name = "touch" },
    .{ .cli_name = "tr", .opt_name = "tr" },
    .{ .cli_name = "true", .opt_name = "true" },
    .{ .cli_name = "truncate", .opt_name = "truncate" },
    .{ .cli_name = "tsort", .opt_name = "tsort" },
    .{ .cli_name = "tty", .opt_name = "tty" },
    .{ .cli_name = "uname", .opt_name = "uname" },
    .{ .cli_name = "unexpand", .opt_name = "unexpand" },
    .{ .cli_name = "uniq", .opt_name = "uniq" },
    .{ .cli_name = "unlink", .opt_name = "unlink" },
    .{ .cli_name = "unxz", .opt_name = "unxz" },
    .{ .cli_name = "unzstd", .opt_name = "unzstd" },
    .{ .cli_name = "uptime", .opt_name = "uptime" },
    .{ .cli_name = "vdir", .opt_name = "vdir" },
    .{ .cli_name = "watch", .opt_name = "watch" },
    .{ .cli_name = "wc", .opt_name = "wc" },
    .{ .cli_name = "which", .opt_name = "which" },
    .{ .cli_name = "whoami", .opt_name = "whoami" },
    .{ .cli_name = "xargs", .opt_name = "xargs" },
    .{ .cli_name = "xxd", .opt_name = "xxd" },
    .{ .cli_name = "xz", .opt_name = "xz" },
    .{ .cli_name = "xzcat", .opt_name = "xzcat" },
    .{ .cli_name = "yes", .opt_name = "yes" },
    .{ .cli_name = "zcat", .opt_name = "zcat" },
    .{ .cli_name = "zstd", .opt_name = "zstd" },
    .{ .cli_name = "zstdcat", .opt_name = "zstdcat" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const applets_opt = b.option(
        []const u8,
        "applets",
        "Comma-separated list of applets to build, or 'all' (default: all)",
    ) orelse "all";

    const ref_opt = b.option(
        []const u8,
        "ref",
        "Reference backend for diff-test: auto, system, busybox, toybox, dir, or exe path (default: auto)",
    ) orelse "auto";

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", "0.9.0");

    var enabled: [all_applets.len]bool = @splat(false);
    if (std.mem.eql(u8, applets_opt, "all")) {
        @memset(&enabled, true);
    } else {
        var it = std.mem.splitScalar(u8, applets_opt, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;
            var matched = false;
            for (all_applets, 0..) |def, idx| {
                if (std.mem.eql(u8, name, def.cli_name) or std.mem.eql(u8, name, def.opt_name)) {
                    enabled[idx] = true;
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                std.debug.panic("unknown applet in -Dapplets: '{s}'", .{name});
            }
        }
    }

    inline for (all_applets, 0..) |def, idx| {
        build_options.addOption(bool, "enable_" ++ def.opt_name, enabled[idx]);
    }

    const root_module = createModule(b, target, optimize, build_options);
    const exe = b.addExecutable(.{
        .name = "zbox",
        .root_module = root_module,
    });
    if (target.result.ofmt == .elf) {
        exe.pie = true;
        exe.link_z_relro = true;
        exe.link_z_lazy = false;
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Run zbox").dependOn(&run_cmd.step);

    const test_module = createModule(b, target, optimize, build_options);
    const tests = b.addTest(.{
        .name = "zbox-test",
        .root_module = test_module,
    });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

    const install_tests = b.addInstallArtifact(tests, .{});
    b.step("test-bin", "Build unit test binary without running").dependOn(&install_tests.step);

    const check_module = createModule(b, target, optimize, build_options);
    const check_exe = b.addExecutable(.{
        .name = "zbox",
        .root_module = check_module,
    });
    b.step("check", "Check if zbox compiles").dependOn(&check_exe.step);

    // Differential tests comparing zbox against system coreutils, busybox, toybox, or a custom bin dir.
    const diff_options = b.addOptions();
    diff_options.addOption([]const u8, "zbox_bin", "zig-out/bin/zbox");
    diff_options.addOption([]const u8, "ref_mode", ref_opt);

    const diff_module = b.createModule(.{
        .root_source_file = b.path("diff_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    diff_module.addOptions("diff_options", diff_options);
    const diff_tests = b.addTest(.{
        .name = "zbox-diff-test",
        .root_module = diff_module,
    });
    const run_diff_tests = b.addRunArtifact(diff_tests);
    run_diff_tests.step.dependOn(b.getInstallStep());
    b.step("diff-test", "Run differential tests against system/busybox/toybox").dependOn(&run_diff_tests.step);
}

fn createModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("build_options", build_options);
    return mod;
}
