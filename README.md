# zbox

A minimal, static multicall POSIX + GNU-flavored coreutils binary written in pure Zig 0.17.1 (no libc, no external dependencies).

## Build

```sh
zig build -Doptimize=ReleaseSafe
```

Build only a subset of applets:

```sh
zig build -Doptimize=ReleaseSmall -Dapplets=cat,echo,ls,pwd
```

## Testing

Unit tests (in-process, leak-checked with `std.testing.allocator`):

```sh
zig build test
zig build check
```

Differential tests comparing `zbox` against system utilities, `busybox`, `toybox`, or any standalone bin directory (stdout, exit codes, permissions, and resulting filesystem trees):

```sh
# auto: tests against system coreutils + busybox/toybox if installed in PATH
zig build diff-test

# explicit reference backend:
zig build diff-test -Dref=system
zig build diff-test -Dref=busybox
zig build diff-test -Dref=toybox
zig build diff-test -Dref=/path/to/bin-dir
```

## Installation

### Local override (`/usr/local/bin`, safe alongside `chimerautils` / `coreutils`)

```sh
zig build -Doptimize=ReleaseSafe
sudo install -m 755 zig-out/bin/zbox /usr/local/bin/zbox
sudo /usr/local/bin/zbox --install --relative -f /usr/local/bin

# Uninstall only zbox symlinks:
sudo /usr/local/bin/zbox --uninstall /usr/local/bin
```

### Packaging (`DESTDIR` / Chimera Linux `cports`)

Use `--relative` (symlinks point to `zbox`) or `--target=../../bin/zbox` (for `/usr/lib/zbox/bin/`):

```sh
install -Dm755 zig-out/bin/zbox "$DESTDIR/usr/bin/zbox"
./zig-out/bin/zbox --install --relative "$DESTDIR/usr/bin"
```

## Applets (147)

- **File, archive & compression**: `chgrp`, `chmod`, `chown`, `cmp`, `cp`, `dd`, `df`, `diff`, `dir`, `du`, `fallocate`, `find`, `gunzip`, `gzcat`, `gzip`, `install`, `link`, `ln`, `ls`, `mkdir`, `mkfifo`, `mknod`, `mktemp`, `mv`, `patch`, `pathchk`, `pwd`, `readlink`, `realpath`, `rm`, `rmdir`, `shred`, `split`, `stat`, `sync`, `tar`, `touch`, `truncate`, `unlink`, `unxz`, `unzstd`, `vdir`, `xz`, `xzcat`, `zcat`, `zstd`, `zstdcat`
- **Text, data & regex processing**: `awk`, `cal`, `cat`, `column`, `comm`, `cut`, `echo`, `egrep`, `expand`, `factor`, `fgrep`, `fmt`, `fold`, `grep`, `hd`, `head`, `hexdump`, `join`, `nl`, `od`, `paste`, `printf`, `rev`, `rgrep`, `sed`, `shuf`, `sort`, `strings`, `tac`, `tail`, `tee`, `tr`, `tsort`, `unexpand`, `uniq`, `wc`, `xxd`
- **Hashes & encoding**: `b2sum`, `base32`, `base64`, `cksum`, `md5`, `md5sum`, `sha1`, `sha1sum`, `sha224`, `sha224sum`, `sha256`, `sha256sum`, `sha384`, `sha384sum`, `sha512`, `sha512sum`, `sum`
- **System, processes & shell**: `[`, `arch`, `basename`, `chroot`, `clear`, `date`, `dirname`, `env`, `expr`, `false`, `flock`, `free`, `getopt`, `groups`, `hostid`, `hostname`, `id`, `kill`, `killall`, `logname`, `mcookie`, `nice`, `nohup`, `nproc`, `pgrep`, `pidof`, `pkill`, `printenv`, `ps`, `renice`, `seq`, `setsid`, `sleep`, `stty`, `test`, `time`, `timeout`, `true`, `tty`, `uname`, `uptime`, `watch`, `which`, `whoami`, `xargs`, `yes`

## License

BSD 3-Clause. See [LICENSE](LICENSE).
