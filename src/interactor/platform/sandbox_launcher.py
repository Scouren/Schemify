"""Runs one model-written or package script (tools.md section 4.2, 4.6).

    python3 -I sandbox_launcher.py request.json result.json
    python3 -I -c <this file> <request>      (exec mode: a warm package child)

The host wrote request.json and checks that result.json names its SHA-256. In exec mode the
request is the argument and the launcher, once confined, replaces itself with `exec` (argv).
Order: resource limits, the OS sandbox (Linux Landlock: files, and TCP from kernel 6.7), then
the script.
The script's stdout and stderr are this process's: the host gave it files.

request.json: script (or exec), sandbox ("require" | "try" | "off"), path (sys.path additions),
ro and rw (directories the script may read, or read and write), tmp (directories where it makes,
writes and reads files by name but lists nothing), net (TCP stays open), strict (rw paths hold no
symlink), as, cpu_s, fsize, nofile (limits).
"""

import hashlib
import json
import os
import resource
import runpy
import sys
import traceback

# Landlock access bits (linux/landlock.h): file rights in ABI order, then the TCP rights.
FS_EXEC, FS_WRITE, FS_READ, FS_READDIR = 1 << 0, 1 << 1, 1 << 2, 1 << 3
FS_FILE_ONLY = FS_EXEC | FS_WRITE | FS_READ | (1 << 14) | (1 << 15)
NET_TCP = 3  # bind | connect


def limits(r):
    """Applies the resource limits; the child cannot raise them."""
    cpu = r["cpu_s"]
    pairs = (
        (resource.RLIMIT_AS, (r["as"], r["as"])),
        (resource.RLIMIT_CPU, (cpu, cpu + 1)),
        (resource.RLIMIT_FSIZE, (r["fsize"], r["fsize"])),
        (resource.RLIMIT_NOFILE, (r["nofile"], r["nofile"])),
    )
    for which, value in pairs:
        resource.setrlimit(which, value)


def landlock(ro, rw, net_open=False, tmp=(), strict=False):
    """Restricts this process to `ro` (read, execute), `rw` and `tmp` (files made, written and
    read by name, never listed); returns whether TCP is denied. `strict`: an `rw` path with a
    symlink anywhere in it is left out (the child can make links where it writes)."""
    import ctypes
    import struct

    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long

    def call(number, *args):
        got = libc.syscall(ctypes.c_long(number), *args)
        if got < 0:
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err))
        return got

    long = ctypes.c_long
    abi = call(444, None, long(0), long(1))  # landlock_create_ruleset(NULL, 0, VERSION)
    fs = (1 << 13) - 1  # ABI 1: bits 0..12
    fs |= (1 << 13) if abi >= 2 else 0
    fs |= (1 << 14) if abi >= 3 else 0
    fs |= (1 << 15) if abi >= 5 else 0
    net = NET_TCP if abi >= 4 and not net_open else 0
    attr = struct.pack("QQ", fs, net) if abi >= 4 else struct.pack("Q", fs)
    ruleset = call(444, attr, long(len(attr)), long(0))
    own = [sys.prefix, sys.base_prefix, sys.exec_prefix]  # this interpreter, wherever it lives
    named = fs & ~(FS_EXEC | FS_READDIR)
    path_fd = os.O_PATH | os.O_CLOEXEC

    def real_open(path):
        how = struct.pack("QQQ", path_fd, 0, 4)  # RESOLVE_NO_SYMLINKS
        at, name = long(-100), os.fsencode(path)  # openat2(AT_FDCWD)
        return call(437, at, name, how, long(len(how)))

    for dirs, access in ((ro + own, FS_EXEC | FS_READ | FS_READDIR), (rw, fs), (tmp, named)):
        for path in dirs:
            try:
                fd = real_open(path) if strict and dirs is rw else os.open(path, path_fd)
            except OSError:
                continue  # a directory this machine does not have
            try:
                want = access & fs
                if not os.path.isdir(path):
                    want &= FS_FILE_ONLY
                call(445, long(ruleset), long(1), struct.pack("=Qi", want, fd), long(0))
            finally:
                os.close(fd)
    if libc.prctl(38, 1, 0, 0, 0) != 0:  # PR_SET_NO_NEW_PRIVS
        raise OSError(ctypes.get_errno(), "no_new_privs")
    call(446, long(ruleset), long(0))  # landlock_restrict_self
    os.close(ruleset)
    return net != 0


def main():
    exec_mode = sys.argv[0] == "-c"
    raw = sys.argv[1].encode() if exec_mode else open(sys.argv[1], "rb").read()
    req = json.loads(raw)
    limits(req)
    sys.path[:0] = req["path"]
    sandboxed, tcp_denied = False, False
    if req["sandbox"] != "off":
        try:
            more = (req.get("net", False), req.get("tmp", []), req.get("strict", False))
            tcp_denied = landlock(req["ro"], req["rw"], *more)
            sandboxed = True
        except Exception as e:  # noqa: BLE001 - any failure is "no sandbox here"
            if req["sandbox"] == "require":
                sys.stderr.write("sandbox: %s\n" % e)
                sys.exit(3)
    if exec_mode:
        os.execvp(req["exec"][0], req["exec"])
    code = 0
    try:
        runpy.run_path(req["script"], run_name="__main__")
    except SystemExit as e:
        code = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
        if isinstance(e.code, str):
            sys.stderr.write(e.code + "\n")
    except BaseException:  # noqa: BLE001 - the script's failure is its answer
        traceback.print_exc()
        code = 1
    sys.stdout.flush()
    sys.stderr.flush()
    result = {
        "request_sha256": hashlib.sha256(raw).hexdigest(),
        "sandboxed": sandboxed,
        "tcp_denied": tcp_denied,
    }
    with open(sys.argv[2], "w") as f:
        json.dump(result, f)
    sys.exit(code)


main()
