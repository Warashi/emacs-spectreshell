//! eshell のパイプ最終段で、Emacs と実コマンドの間に入る helper
//! (docs/issues.org の M-17)。
//!
//!     spectreshell-pipe-helper SOCKET ROWS COLS PROGRAM [ARGS...]
//!
//! 自前の pty を開き、PROGRAM をその pty を制御端末とする新しい
//! session で exec する。PROGRAM の stdin は helper の stdin (eshell
//! の前段からの pipe) をそのまま継ぎ、stdout は pty の slave にする。
//! stderr は helper の stdout と同じ先 (eshell が分けていない) なら
//! slave に、別なら helper の stderr を継ぐ。
//!
//! Emacs が SOCKET で listen している unix socket に繋ぎ、そこから届く
//! キー入力・端末応答・サイズ (pipe_frame.zig) を pty の master に
//! 渡す。master から読んだ出力は helper の stdout (Emacs) へ書く。
//! 受けたシグナルは PROGRAM のプロセスグループへ転送し、PROGRAM の終了
//! ステータス (シグナル死なら同じシグナル) を引き継いで終わる。
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const frame = @import("pipe_frame.zig");

extern "c" fn posix_openpt(oflag: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const TIOCSCTTY: u32 = switch (builtin.os.tag) {
    .linux => std.os.linux.T.IOCSCTTY,
    // <sys/ttycom.h>: _IO('t', 97)。std.c の darwin 向け T には無い。
    .macos => 0x20007461,
    else => @compileError("unsupported OS"),
};

const TIOCSWINSZ: u32 = switch (builtin.os.tag) {
    .linux => std.os.linux.T.IOCSWINSZ,
    // <sys/ttycom.h>: _IOW('t', 103, struct winsize)。
    .macos => 0x80087467,
    else => @compileError("unsupported OS"),
};

/// 転送するシグナル。SIGKILL / SIGSTOP は受けられないので、helper が
/// SIGKILL で死んだときは master が閉じて PROGRAM の session に
/// SIGHUP が届くことに任せる。
const forwarded = [_]c.SIG{ .HUP, .INT, .QUIT, .TERM, .USR1, .USR2, .CONT, .TSTP };

/// 子が終わった後、出力の続きを待つ上限 (ミリ秒)。slave を持ったまま
/// 生き残った孫がいると master は EOF にならない。
const drain_idle_ms = 100;

/// socket から受けた入力を master へ書けずに溜めてよい上限。超えたら
/// 書けるまで socket を読まない。
const pending_limit = 64 * 1024;

var child_pid: c.pid_t = 0;
var signal_pipe: [2]c.fd_t = .{ -1, -1 };

pub fn main(init: std.process.Init) void {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch fatal("out of memory", .{});
    if (args.len < 5) fatal("usage: {s} SOCKET ROWS COLS PROGRAM [ARGS...]", .{args[0]});
    const size: c.winsize = .{
        .row = std.fmt.parseInt(u16, args[2], 10) catch fatal("bad ROWS: {s}", .{args[2]}),
        .col = std.fmt.parseInt(u16, args[3], 10) catch fatal("bad COLS: {s}", .{args[3]}),
        .xpixel = 0,
        .ypixel = 0,
    };

    const sock = connectSocket(args[1]);
    const master = openMaster();
    const slave = openSlave(master);
    setSize(slave, size);
    const stderr_to_pty = sameFile(1, 2);
    const argv = execArgv(init.arena.allocator(), args[4..]);

    if (c.pipe(&signal_pipe) != 0) fatal("pipe: {t}", .{c.errno(-1)});
    setCloexec(signal_pipe[0]);
    setCloexec(signal_pipe[1]);
    setNonblock(signal_pipe[1]);

    const pid = c.fork();
    if (pid < 0) fatal("fork: {t}", .{c.errno(-1)});
    if (pid == 0) execChild(slave, stderr_to_pty, argv);
    child_pid = pid;

    installSignalHandlers();
    // handler を入れる前に子が終わっていたら SIGCHLD は捨てられている。
    // 最初の周回で waitpid を一度走らせる。
    noteChild(.CHLD);
    // 子が stdin を閉じたら前段が EPIPE で気付けるように、helper 自身は
    // 前段からの pipe を手放す。
    replaceWithNull(0);
    setNonblock(master);
    run(master, slave, sock);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "spectreshell-pipe-helper: " ++ format ++ "\n", args) catch "spectreshell-pipe-helper: error\n";
    writeAll(2, msg) catch {};
    c._exit(127);
}

fn warn(comptime format: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "spectreshell-pipe-helper: " ++ format ++ "\n", args) catch return;
    writeAll(2, msg) catch {};
}

fn writeAll(fd: c.fd_t, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            else => return error.WriteFailed,
        };
        rest = rest[@intCast(n)..];
    }
}

fn setCloexec(fd: c.fd_t) void {
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
}

fn setNonblock(fd: c.fd_t) void {
    const flags = c.fcntl(fd, c.F.GETFL);
    var o: c.O = @bitCast(@as(u32, @bitCast(flags)));
    o.NONBLOCK = true;
    _ = c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(@as(u32, @bitCast(o)))));
}

fn ioctl(fd: c.fd_t, request: u32, arg: anytype) c_int {
    return c.ioctl(fd, @bitCast(request), arg);
}

/// 繋げなくても PROGRAM は動かす。出力は届き、入力だけが届かない。
fn connectSocket(path: []const u8) ?c.fd_t {
    var addr: c.sockaddr.un = .{ .path = undefined };
    if (path.len >= addr.path.len) {
        warn("socket path too long: {s}", .{path});
        return null;
    }
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) {
        warn("socket: {t}", .{c.errno(fd)});
        return null;
    }
    setCloexec(fd);
    while (true) {
        if (c.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) == 0) return fd;
        const err = c.errno(-1);
        if (err == .INTR) continue;
        warn("connect {s}: {t}", .{ path, err });
        _ = c.close(fd);
        return null;
    }
}

fn openMaster() c.fd_t {
    const flags: c.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };
    const master = posix_openpt(@bitCast(@as(u32, @bitCast(flags))));
    if (master < 0) fatal("posix_openpt: {t}", .{c.errno(-1)});
    if (grantpt(master) != 0) fatal("grantpt: {t}", .{c.errno(-1)});
    if (unlockpt(master) != 0) fatal("unlockpt: {t}", .{c.errno(-1)});
    setCloexec(master);
    return master;
}

fn openSlave(master: c.fd_t) c.fd_t {
    const name = ptsname(master) orelse fatal("ptsname: {t}", .{c.errno(-1)});
    const slave = c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    if (slave < 0) fatal("open {s}: {t}", .{ name, c.errno(-1) });
    setCloexec(slave);
    return slave;
}

/// termios には触れない。Emacs が自分の開く pty に入れる変更 (ECHO・
/// ONLCR・VERASE を落とす) をこの pty は受けておらず、開いたばかりの
/// pty は `stty sane` 相当で erase は DEL になっている (Linux で実測、
/// macOS は ERT の spectreshell-eshell-test-pipe-stage-pty-is-sane が
/// 確かめる)。
fn setSize(slave: c.fd_t, size: c.winsize) void {
    if (ioctl(slave, TIOCSWINSZ, &size) != 0) fatal("TIOCSWINSZ: {t}", .{c.errno(-1)});
}

const FileId = struct { dev_major: u64, dev_minor: u64, ino: u64 };

fn fileId(fd: c.fd_t) ?FileId {
    switch (builtin.os.tag) {
        // std.c は Linux の fstat を持たない。
        .linux => {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (c.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st) != 0) return null;
            return .{ .dev_major = st.dev_major, .dev_minor = st.dev_minor, .ino = st.ino };
        },
        else => {
            var st: c.Stat = undefined;
            if (c.fstat(fd, &st) != 0) return null;
            return .{ .dev_major = @intCast(st.dev), .dev_minor = 0, .ino = st.ino };
        },
    }
}

fn sameFile(a: c.fd_t, b: c.fd_t) bool {
    const ia = fileId(a) orelse return false;
    const ib = fileId(b) orelse return false;
    return std.meta.eql(ia, ib);
}

fn emptySigset() c.sigset_t {
    var set: c.sigset_t = undefined;
    _ = c.sigemptyset(&set);
    return set;
}

fn replaceWithNull(fd: c.fd_t) void {
    const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR });
    if (null_fd < 0) return;
    _ = c.dup2(null_fd, fd);
    _ = c.close(null_fd);
}

/// 呼んだプロセスを新しい session の leader にし、`slave` をその制御
/// 端末にする。Linux は session leader が O_NOCTTY 無しで開けば制御
/// 端末になるが、macOS は明示的に TIOCSCTTY しないとならない。
fn takeControllingTerminal(slave: c.fd_t) error{ Setsid, Ctty }!void {
    if (c.setsid() < 0) return error.Setsid;
    if (ioctl(slave, TIOCSCTTY, @as(c_int, 0)) != 0) return error.Ctty;
}

fn execChild(slave: c.fd_t, stderr_to_pty: bool, argv: [*:null]const ?[*:0]const u8) noreturn {
    takeControllingTerminal(slave) catch |err| childFatal(@errorName(err), argv[0]);
    if (c.dup2(slave, 1) < 0) childFatal("dup2", argv[0]);
    if (stderr_to_pty and c.dup2(slave, 2) < 0) childFatal("dup2", argv[0]);

    _ = c.execve(argv[0].?, argv, @ptrCast(c.environ));
    childFatal("exec", argv[0]);
}

/// fork の後にメモリを確保しないよう、execve に渡す形を先に作る。
fn execArgv(allocator: std.mem.Allocator, args: []const [:0]const u8) [*:null]const ?[*:0]const u8 {
    const buf = allocator.allocSentinel(?[*:0]const u8, args.len, null) catch fatal("out of memory", .{});
    for (args, buf) |arg, *slot| slot.* = arg.ptr;
    return buf.ptr;
}

fn childFatal(what: []const u8, program: ?[*:0]const u8) noreturn {
    const err = c.errno(-1);
    warn("{s} {s}: {t}", .{ what, std.mem.span(program.?), err });
    c._exit(if (err == .NOENT) 127 else 126);
}

fn installSignalHandlers() void {
    var act: c.Sigaction = .{
        .handler = .{ .handler = forwardSignal },
        .mask = emptySigset(),
        .flags = c.SA.RESTART,
    };
    for (forwarded) |sig| _ = c.sigaction(sig, &act, null);
    act.handler = .{ .handler = noteChild };
    act.flags = c.SA.RESTART | c.SA.NOCLDSTOP;
    _ = c.sigaction(.CHLD, &act, null);
    // Emacs 側の pipe が閉じたら write の失敗で気付く。
    act.handler = .{ .handler = c.SIG.IGN };
    act.flags = 0;
    _ = c.sigaction(.PIPE, &act, null);
}

fn forwardSignal(sig: c.SIG) callconv(.c) void {
    _ = c.kill(-child_pid, sig);
}

fn noteChild(_: c.SIG) callconv(.c) void {
    const byte: [1]u8 = .{0};
    _ = c.write(signal_pipe[1], &byte, 1);
}

/// `null` は子がまだ終わっていない。
fn reapChild() ?c_int {
    var status: c_int = 0;
    while (true) {
        const r = c.waitpid(child_pid, &status, c.W.NOHANG);
        if (r == child_pid) return status;
        if (r == 0) return null;
        if (c.errno(r) == .INTR) continue;
        fatal("waitpid: {t}", .{c.errno(r)});
    }
}

fn run(master: c.fd_t, slave_arg: c.fd_t, sock_arg: ?c.fd_t) noreturn {
    var slave = slave_arg;
    var sock = sock_arg;
    var decoder: frame.Decoder = .{};
    var pending: std.ArrayList(u8) = .empty;
    var pending_start: usize = 0;
    var status: ?c_int = null;
    var output_open = true;
    var buf: [16 * 1024]u8 = undefined;

    while (true) {
        var fds: [3]c.pollfd = undefined;
        var nfds: usize = 0;
        fds[nfds] = .{ .fd = master, .events = c.POLL.IN, .revents = 0 };
        if (pending.items.len > pending_start) fds[nfds].events |= c.POLL.OUT;
        nfds += 1;
        const sock_index = nfds;
        if (sock) |fd| if (pending.items.len - pending_start < pending_limit) {
            fds[nfds] = .{ .fd = fd, .events = c.POLL.IN, .revents = 0 };
            nfds += 1;
        };
        const signal_index = nfds;
        fds[nfds] = .{ .fd = signal_pipe[0], .events = c.POLL.IN, .revents = 0 };
        nfds += 1;

        const timeout: c_int = if (status != null) drain_idle_ms else -1;
        const ready = c.poll(&fds, @intCast(nfds), timeout);
        if (ready < 0) {
            if (c.errno(ready) == .INTR) continue;
            fatal("poll: {t}", .{c.errno(ready)});
        }
        if (ready == 0) finish(status.?);

        if (fds[signal_index].revents != 0) {
            _ = c.read(signal_pipe[0], &buf, buf.len);
            if (status == null) if (reapChild()) |s| {
                status = s;
                // これで slave を持つのが孫だけになり、孫がいなければ
                // master の読み残しの後に EIO (Linux) か EOF (macOS) が来る。
                _ = c.close(slave);
                slave = -1;
            };
        }

        if (fds[0].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) {
            const n = c.read(master, &buf, buf.len);
            if (n > 0) {
                if (output_open) writeAll(1, buf[0..@intCast(n)]) catch {
                    output_open = false;
                    _ = c.kill(-child_pid, .HUP);
                };
            } else if (n == 0 or c.errno(n) != .AGAIN and c.errno(n) != .INTR) {
                if (status) |s| finish(s);
                // 子が生きているのに master が使えない。子の終了を待つ。
                waitChildAndFinish();
            }
        }

        if (fds[0].revents & c.POLL.OUT != 0) {
            const rest = pending.items[pending_start..];
            const n = c.write(master, rest.ptr, rest.len);
            if (n > 0) {
                pending_start += @intCast(n);
                if (pending_start == pending.items.len) {
                    pending.clearRetainingCapacity();
                    pending_start = 0;
                }
            }
        }

        if (sock) |fd| if (sock_index < signal_index and fds[sock_index].revents != 0) {
            const n = c.read(fd, &buf, buf.len);
            if (n > 0) {
                var rest: []const u8 = buf[0..@intCast(n)];
                while (rest.len > 0) {
                    const step = decoder.next(rest) catch {
                        warn("unknown frame from Emacs", .{});
                        _ = c.close(fd);
                        sock = null;
                        break;
                    };
                    rest = rest[step.used..];
                    if (step.event) |event| switch (event) {
                        .data => |bytes| pending.appendSlice(std.heap.c_allocator, bytes) catch fatal("out of memory", .{}),
                        .resize => |size| {
                            const ws: c.winsize = .{ .row = size.rows, .col = size.cols, .xpixel = 0, .ypixel = 0 };
                            _ = ioctl(master, TIOCSWINSZ, &ws);
                        },
                    };
                }
            } else if (n == 0 or c.errno(n) != .AGAIN and c.errno(n) != .INTR) {
                _ = c.close(fd);
                sock = null;
            }
        };
    }
}

fn waitChildAndFinish() noreturn {
    while (true) {
        var status: c_int = 0;
        const r = c.waitpid(child_pid, &status, 0);
        if (r == child_pid) finish(status);
        if (c.errno(r) != .INTR) fatal("waitpid: {t}", .{c.errno(r)});
    }
}

fn finish(status: c_int) noreturn {
    const s: u32 = @bitCast(status);
    if (c.W.IFSIGNALED(s)) {
        const sig = c.W.TERMSIG(s);
        var act: c.Sigaction = .{
            .handler = .{ .handler = c.SIG.DFL },
            .mask = emptySigset(),
            .flags = 0,
        };
        _ = c.sigaction(sig, &act, null);
        var set = emptySigset();
        _ = c.sigaddset(&set, sig);
        _ = c.sigprocmask(c.SIG.UNBLOCK, &set, null);
        _ = c.raise(sig);
        c._exit(128 + @as(u8, @intCast(@backingInt(sig))));
    }
    c._exit(c.W.EXITSTATUS(s));
}

test {
    _ = frame;
}

test "pty: 子は slave を制御端末にして /dev/tty に書け、master で読める" {
    const master = openMaster();
    defer _ = c.close(master);
    const slave = openSlave(master);
    defer _ = c.close(slave);
    setSize(slave, .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 });

    const pid = c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        takeControllingTerminal(slave) catch c._exit(1);
        const tty = c.open("/dev/tty", .{ .ACCMODE = .RDWR });
        if (tty < 0) c._exit(2);
        writeAll(tty, "ok") catch c._exit(3);
        c._exit(0);
    }
    // 子を reap する前に master を読む。制御端末を持つ session leader の
    // exit が未読の出力を待つ OS で、親子が互いを待って止まらないように。
    var buf: [16]u8 = undefined;
    var n: isize = 0;
    var fds = [_]c.pollfd{.{ .fd = master, .events = c.POLL.IN, .revents = 0 }};
    if (c.poll(&fds, 1, 5000) == 1) n = c.read(master, &buf, buf.len);

    var status: c_int = 0;
    try std.testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    try std.testing.expect(c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u8, 0), c.W.EXITSTATUS(@bitCast(status)));
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings("ok", buf[0..@intCast(n)]);
}
