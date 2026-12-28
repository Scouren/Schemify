//! The PDK store driven as the editor drives it (`parse` then `run`, a confirm taking the listed
//! prune plan), in a scratch project with fake `ciel`, `schemify-interop`, `git`, `curl`, `tar`,
//! `rsync` and `ssh` first on `PATH`: shell scripts that write a tiny tree and log their argv. The
//! fake `ssh` runs the remote command locally, against a fixture kit outside the project.
//!
//! Layout: `.zig-cache/tmp/pdk-<tag>-<pid>/{p (the project), kit, host, ext}`, so every
//! path is a grammar path (`remote.destRefusal`) and the kits sit outside the project.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const pdk = @import("pdk.zig");
const io = testing.io;
const cwd = std.Io.Dir.cwd();

const FAKE_CIEL =
    \\#!/bin/sh
    \\echo "ciel $*" >> "$FAKE_LOG"
    \\case "$1" in
    \\ls-remote)
    \\  echo "Pre-built $3 PDK versions"
    \\  echo "├── 1111111111111111111111111111111111111111 (2024.01.01)"
    \\  echo "└── 2222222222222222222222222222222222222222 (2023.12.01)"
    \\  exit 0 ;;
    \\enable)
    \\  root="$5"; eval "ver=\${$#}"
    \\  printf 'XDG_DATA_HOME=%s\nPYTHONPATH=%s\nPYTHONHOME=%s\nSFY_JOB=%s\n' \
    \\    "${XDG_DATA_HOME-unset}" "${PYTHONPATH-unset}" "${PYTHONHOME-unset}" \
    \\    "${SFY_JOB-unset}" > "$FAKE_LOG.env"
    \\  if [ "$ver" = "$FAIL_CIEL" ]; then
    \\    echo "downloading $ver"; echo "error: network unreachable" >&2; exit 3
    \\  fi
    \\  case "$3" in sky130) v=sky130A ;; gf180mcu) v=gf180mcuD ;; *) v="$3" ;; esac
    \\  x="$root/$v/libs.tech/xschem"
    \\  mkdir -p "$x" && echo "set PDK_ROOT x" > "$x/xschemrc"
    \\  echo "Version $ver enabled for the $3 PDK."
    \\  exit 0 ;;
    \\esac
    \\exit 64
    \\
;

const FAKE_INTEROP =
    \\#!/bin/sh
    \\if [ "$1" = ciel ]; then shift; exec "$(dirname "$0")/ciel" "$@"; fi
    \\echo "schemify-interop $*" >> "$FAKE_LOG"
    \\case "$1" in
    \\xschem-export|virtuoso-export|pdk-models) echo "exported"; exit 0 ;;
    \\pdk-scan) exec sh "$(dirname "$0")/pdk-scan" "$@" ;;
    \\pdk-remote-models) echo "tsmc28: PDK_MODELS is /host/models (on $4)"; exit 0 ;;
    \\esac
    \\prev=""; for x in "$@"; do [ "$prev" = -o ] && out="$x"; prev="$x"; done
    \\case "$out" in *"/$FAIL_IMPORT/"*) echo "import: no symbols found" >&2; exit 2 ;; esac
    \\mkdir -p "$out/sky130_fd_pr"
    \\m="$out/schemify.project"
    \\printf 'schemify 1 project\n\nlib sky130_fd_pr path sky130_fd_pr\n\n' > "$m"
    \\printf 'set SKYWATER_MODELS ${PDK_ROOT}/${PDK}/libs.tech/combined\n' >> "$m"
    \\printf 'schemify 1 shprim\n' > "$out/sky130_fd_pr/nfet_01v8.shprim"
    \\echo "imported 1 cell"
    \\
;

const FAKE_PDK_SCAN =
    \\#!/bin/sh
    \\cells() {
    \\  printf 'pdkscan 1\nversion 0123456789abcdef\n'
    \\  printf 'file nch.shprim 18\nschemify 1 shprim\nfile pch.shprim 18\nschemify 1 shprim\n'
    \\  printf 'issue bins skipped\nend\n'
    \\}
    \\shift
    \\case "$1" in
    \\--protocol) echo "pdkscan 1"; exit 0 ;;
    \\--remote-script) cat <<'EOS'
    \\printf 'sfyframe 1\n'
    \\for p in "$@"; do
    \\  if [ -f "$p" ]; then printf 'f %s %s\n' "$(wc -c < "$p" | tr -d ' ')" "$p"; cat "$p"
    \\  else printf 'f 0 ! %s\n' "$p"; fi
    \\done
    \\printf 'end\n'
    \\EOS
    \\  exit 0 ;;
    \\--root) [ -f "$2/$4" ] || { printf 'pdkscan 1\nerror "cannot read %s"\nend\n' "$4"; exit 1; }
    \\  cells; exit 0 ;;
    \\--stdin) entry="$5"; inc="$(dirname "$entry")/inc.spice"; input="$(cat)"
    \\  case "$input" in
    \\  *"$inc"*) cells ;;
    \\  *) printf 'pdkscan 1\nversion 0123456789abcdef\nneed %s\nend\n' "$inc" ;;
    \\  esac
    \\  exit 0 ;;
    \\esac
    \\exit 64
    \\
;

const FAKE_SSH =
    \\#!/bin/sh
    \\echo "ssh $*" >> "$FAKE_LOG"
    \\while [ "$1" != "--" ]; do shift; done
    \\shift; host="$1"; shift
    \\case "$host" in *down)
    \\  echo "ssh: connect to host down port 22: Connection refused" >&2; exit 255 ;; esac
    \\if [ "$1" = schemify-interop ] && [ -n "$NO_AGENT" ]; then
    \\  echo "sh: schemify-interop: not found" >&2; exit 127
    \\fi
    \\exec sh -c "$*"
    \\
;

const FAKE_GIT =
    \\#!/bin/sh
    \\echo "git $*" >> "$FAKE_LOG"
    \\case "$1" in
    \\clone)
    \\  url="$4"; to="$5"; mkdir -p "$to"
    \\  case "$url" in
    \\  *asap7_pdk_r1p7) mkdir -p "$to/models/hspice"
    \\    for c in TT FF SS; do
    \\      f="$to/models/hspice/7nm_${c}_160803.pm"
    \\      printf '* BSD 3-Clause\n.model nmos_rvt nmos level = 72\n+l = 2.1e-008\n' > "$f"
    \\      printf '.model pmos_rvt pmos level = 72\n+l = 2.1e-008\n' >> "$f"
    \\    done ;;
    \\  *VA-Models) mkdir -p "$to/code/bsimcmg/vacode"
    \\    echo "module bsimcmg_va(d, g, s, e); endmodule" > "$to/code/bsimcmg/vacode/bsimcmg.va" ;;
    \\  esac
    \\  exit 0 ;;
    \\-C)
    \\  if [ "$5" = "$FAIL_GIT" ]; then echo "fatal: reference is not a tree: $5" >&2; exit 128; fi
    \\  exit 0 ;;
    \\esac
    \\exit 64
    \\
;

const FAKE_CURL =
    \\#!/bin/sh
    \\echo "curl $*" >> "$FAKE_LOG"
    \\mkdir -p "$(dirname "$4")" && printf 'not the kit' > "$4"
    \\
;

const FAKE_TAR =
    \\#!/bin/sh
    \\echo "tar $*" >> "$FAKE_LOG"
    \\
;

const FAKE_RSYNC =
    \\#!/bin/sh
    \\echo "rsync $*" >> "$FAKE_LOG"
    \\while [ "$1" != "--" ]; do shift; done
    \\shift; src="$1"; dst="$2"
    \\case "$src" in down:*|*@down:*)
    \\  echo "ssh: connect to host down port 22: Connection refused" >&2; exit 255 ;; esac
    \\src="${src#*:}"; base="${src%%/./*}"; rel="${src#*/./}"
    \\mkdir -p "$dst$rel" && cp -R "$base/$rel/." "$dst$rel/"
    \\
;

/// A scratch project with the fakes, as the editor's PDK commands see it.
pub const World = struct {
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    pctx: pdk.platform.Context,
    /// `<repo>/.zig-cache/tmp/pdk-<tag>-<pid>`, or `/tmp/schemify-pdk-<tag>-<pid>` when the
    /// repo's path leaves the destination grammar (`baseFor`): the project is `base/p`.
    base: []const u8,
    /// The project directory.
    dir: []const u8,
    ctx: pdk.Ctx,
    /// Extra variables for the fakes (`FAIL_CIEL`, `NO_AGENT`, …).
    env: std.ArrayList([2][]const u8) = .empty,
    /// Writes of `schemify.project` (each one makes the editor reload).
    reloads: usize = 0,
    /// The prune plan the last listing showed (a confirm removes from it).
    listed: ?[]const pdk.Fv = null,
    last: pdk.Outcome = .{ .message = "-" },
    log: []const u8,

    /// A fresh project `schemify 1 project` + `lib mine path lib`, fakes first on `PATH`.
    pub fn init(w: *World, tag: []const u8) !void {
        w.* = .{
            .arena = .init(testing.allocator),
            .environ = undefined,
            .pctx = undefined,
            .base = "",
            .dir = "",
            .ctx = undefined,
            .log = "",
        };
        const al = w.arena.allocator();
        w.environ = try testing.environ.createMap(al);
        w.pctx = .{ .io = io, .gpa = testing.allocator, .environ = &w.environ };
        w.base = try baseFor(al, try cwd.realPathFileAlloc(io, ".", al), tag);
        cwd.deleteTree(io, w.base) catch {};
        w.dir = try std.fs.path.join(al, &.{ w.base, "p" });
        const bin = try std.fs.path.join(al, &.{ w.dir, ".fakebin" });
        try cwd.createDirPath(io, bin);
        const fakes = [_][2][]const u8{
            .{ "ciel", FAKE_CIEL },   .{ "schemify-interop", FAKE_INTEROP },
            .{ "git", FAKE_GIT },     .{ "curl", FAKE_CURL },
            .{ "tar", FAKE_TAR },     .{ "ssh", FAKE_SSH },
            .{ "rsync", FAKE_RSYNC }, .{ "pdk-scan", FAKE_PDK_SCAN },
        };
        for (fakes) |f| {
            const p = try std.fs.path.join(al, &.{ bin, f[0] });
            try cwd.writeFile(io, .{ .sub_path = p, .data = f[1] });
            const r = try std.process.run(al, io, .{ .argv = &.{ "chmod", "+x", p } });
            assert(r.term == .exited);
            assert(r.term.exited == 0);
        }
        try w.write("schemify.project", "schemify 1 project\n\nlib mine path lib\n");
        const state = try std.fs.path.join(al, &.{ w.dir, ".state" });
        try cwd.createDirPath(io, state);
        w.log = try std.fs.path.join(al, &.{ w.dir, ".fakelog" });
        const path = try std.fmt.allocPrint(
            al,
            "{s}:{s}",
            .{ bin, w.environ.get("PATH") orelse "" },
        );
        const env = try al.dupe([2][]const u8, &.{ .{ "PATH", path }, .{ "FAKE_LOG", w.log } });
        w.ctx = .{
            .p = &w.pctx,
            .root = w.dir,
            .state = state,
            .env = env,
            .jobs = .{ .ctx = w, .run = @import("test_plugin.zig").run },
        };
    }

    /// The fakes' environment: the world's, then the test's variables over it.
    pub fn jobEnv(w: *World) ![]const [2][]const u8 {
        var env: std.ArrayList([2][]const u8) = .empty;
        try env.appendSlice(w.a(), w.ctx.env);
        try env.appendSlice(w.a(), w.env.items);
        return env.items;
    }

    /// Where a world lives. Kits sit beside the project and their absolute paths go through
    /// `remote`'s destination grammar (no segment starts with `-`), so a checkout under such
    /// a directory (a scratchpad `/tmp/…/-home-…`) moves the world to `/tmp`.
    fn baseFor(al: std.mem.Allocator, here: []const u8, tag: []const u8) ![]const u8 {
        assert(here.len > 0);
        const pid = std.os.linux.getpid();
        const local = try std.fmt.allocPrint(
            al,
            "{s}/.zig-cache/tmp/pdk-{s}-{d}",
            .{ here, tag, pid },
        );
        const base = if (grammarOk(local))
            local
        else
            try std.fmt.allocPrint(al, "/tmp/schemify-pdk-{s}-{d}", .{ tag, pid });
        if (!grammarOk(base)) {
            std.debug.print("pdk test world {s}: not a destination-grammar path\n", .{base});
            return error.TestWorldPath;
        }
        return base;
    }

    fn grammarOk(abs: []const u8) bool {
        assert(abs.len > 0);
        assert(abs[0] == '/');
        var it = std.mem.splitScalar(u8, abs[1..], '/');
        while (it.next()) |seg| if (!pdk.remote.segOk(seg)) return false;
        return true;
    }

    pub fn deinit(w: *World) void {
        cwd.deleteTree(io, w.base) catch {};
        w.arena.deinit();
    }

    pub fn a(w: *World) std.mem.Allocator {
        return w.arena.allocator();
    }

    /// `base/<name>`: a sibling of the project (a kit outside it).
    pub fn outside(w: *World, name: []const u8) []const u8 {
        return std.fs.path.join(w.a(), &.{ w.base, name }) catch @panic("oom");
    }

    /// Runs command `name` with `args` as the editor does; returns its outcome line, or the
    /// parse refusal (nothing ran).
    pub fn cmd(w: *World, name: []const u8, args: []const u8) ![]const u8 {
        const a_ = w.a();
        var op = switch (try pdk.parse(a_, name, args)) {
            .ok => |op| op,
            .err => |e| return e,
        };
        if (op == .prune and op.prune != null) {
            op = .{ .prune = w.listed };
            w.listed = null;
        }
        var ctx = w.ctx;
        ctx.env = try w.jobEnv();
        const out = try pdk.run(&ctx, a_, op, .{});
        if (out.reload) w.reloads += 1;
        if (out.prune) |p| w.listed = p;
        w.last = out;
        return out.message;
    }

    /// Sets or replaces fake variable `k`.
    pub fn set(w: *World, k: []const u8, v: []const u8) !void {
        for (w.env.items) |*kv| if (std.mem.eql(u8, kv[0], k)) {
            kv[1] = v;
            return;
        };
        try w.env.append(w.a(), .{ k, v });
    }

    /// A project file's text, or null.
    pub fn read(w: *World, rel: []const u8) ?[]const u8 {
        const p = std.fs.path.join(w.a(), &.{ w.dir, rel }) catch @panic("oom");
        return cwd.readFileAlloc(io, p, w.a(), .unlimited) catch null;
    }

    /// Whether project path `rel` (or an absolute path) exists.
    pub fn exists(w: *World, rel: []const u8) bool {
        const p = if (std.fs.path.isAbsolute(rel)) rel else std.fs.path.join(
            w.a(),
            &.{ w.dir, rel },
        ) catch @panic("oom");
        _ = cwd.statFile(io, p, .{}) catch return false;
        return true;
    }

    /// Writes project file `rel` (or an absolute path), creating directories.
    pub fn write(w: *World, rel: []const u8, bytes: []const u8) !void {
        const p = if (std.fs.path.isAbsolute(
            rel,
        )) rel else try std.fs.path.join(w.a(), &.{ w.dir, rel });
        try cwd.createDirPath(io, std.fs.path.dirname(p).?);
        try cwd.writeFile(io, .{ .sub_path = p, .data = bytes });
    }

    /// The fakes' argv log since the last call.
    pub fn takeLog(w: *World) ![]const []const u8 {
        const t = cwd.readFileAlloc(io, w.log, w.a(), .unlimited) catch "";
        cwd.deleteFile(io, w.log) catch {};
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l| if (l.len > 0) try out.append(w.a(), l);
        return out.items;
    }
};

/// Whether `needle` occurs in any file under `dir` (absolute).
pub fn treeContains(a: std.mem.Allocator, dir: []const u8, needle: []const u8) !bool {
    var d = try cwd.openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walk = try d.walk(a);
    defer walk.deinit(io);
    while (try walk.next(io)) |e| {
        if (e.kind != .file) continue;
        const bytes = try d.readFileAlloc(io, e.path, a, .unlimited);
        if (std.mem.indexOf(u8, bytes, needle) != null) return true;
    }
    return false;
}

/// Whether `hay` contains `needle`.
pub fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}
