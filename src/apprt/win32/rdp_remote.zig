//! Remote Desktop sessions in processes of their own.
//!
//! The Remote Desktop control (`mstscax.dll`, `rdp_pane.Local`) used to run
//! on koreterm's UI thread, the one every window and tab runs on, so a call
//! into it that waited on its server, a clipboard render it owed another
//! program, or any fault in it froze all of koreterm until the process was
//! ended, and every tab went with it (reported 2026-12-07). A thread of its
//! own would not help: a child window on a stuck thread still blocks its
//! parent, and a thread cannot be ended safely.
//!
//! So each session runs in a copy of koreterm.exe started as its host
//! (`--koreterm-rdp-host`, `hostMain`). The host makes the control a child
//! window of the tab's pane, across the process boundary, and runs it on its
//! own message loop. This side keeps a proxy, `Pane`, with the same
//! interface the tabs and groups used before:
//! - Commands go to the host over a named pipe (`Kind`), never as a
//!   message sent to its windows, so this UI thread never waits on it,
//!   except for a move to another parent window (`reparent`) and the end
//!   (`destroy`), which wait a bounded time and still answer sent messages.
//! - The host's events come back over a second pipe, read on a thread of
//!   this process and posted to a message-only window (`notifyProc`).
//! - A watch thread per session pings the host's control window. One that
//!   does not answer for `kill_after_ms` has its process dumped
//!   (`koreterm-rdphost-*.dmp` in the crash folder) and ended; the tab says
//!   so (`Events.hung`) and every other tab goes on. A host whose parent
//!   window is waiting on it frees it by ending.
//! - The host ends itself when koreterm ends (`watchParent`).
//!
//! Nothing here logs a server, a user or a password.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const windows = std.os.windows;

const rdp_pane = @import("rdp_pane.zig");
const sys = @import("sys.zig");
const types = @import("../win32_types.zig");
const minidump = @import("../../crash/minidump_windows.zig");
const hang_watch = @import("hang_watch.zig");

const HWND = types.HWND;
const HANDLE = windows.HANDLE;
const BOOL = types.BOOL;
const UINT = types.UINT;
const WPARAM = types.WPARAM;
const LPARAM = types.LPARAM;
const LRESULT = types.LRESULT;
const L = std.unicode.utf8ToUtf16LeStringLiteral;
const log = std.log.scoped(.win32_rdp_remote);

/// The argument that starts koreterm.exe as a session's host.
pub const host_flag = "--koreterm-rdp-host";

/// How long a host's control may go without answering before the host is
/// ended. The control's own waits (connecting, signing in) do not block its
/// thread; a Windows "Not responding" comes after 5 s.
pub const kill_after_ms: u64 = 10_000;
/// How long a host may take to show its control before it is ended.
const start_limit_ms: u64 = 30_000;
/// How long `reparent` and `destroy` wait for the host.
const reparent_wait_ms: u32 = 3000;
const quit_wait_ms: u32 = 3000;
/// The most one frame may carry.
const max_frame_len: u32 = 1 << 20;
/// Pipe buffers: room for every command a stuck host could be sent before
/// the watch ends it, so this side's writes do not wait.
const pipe_buffer_len: u32 = 1 << 20;

const WM_APP: UINT = 0x8000;
/// This side: a frame from the host (`lParam`, a `*Frame`).
const WM_RDP_REMOTE_FRAME: UINT = WM_APP + 0x152;
/// The host: a command from koreterm (`lParam`, a `*Frame`), or the end of
/// the commands (`lParam` 0).
const WM_RDP_HOST_COMMAND: UINT = WM_APP + 0x153;
const WM_NULL: UINT = 0;

// --- The wire ----------------------------------------------------------

/// One frame: `Header`, then `len` bytes. Numbers are in this machine's
/// order: both ends are the same executable.
const Kind = enum(u8) {
    // koreterm to the host
    init = 1,
    resize,
    place_in,
    keep_desktop,
    desktop_scale,
    desktop_size,
    reparent,
    interactive,
    reconnect_now,
    options,
    focus,
    run_line,
    task_manager,
    quit,
    // the host to koreterm
    ready = 64,
    failed,
    connected,
    ended,
    released,
    sent,
    send_refused,
    waiting,
    paused,
    state,
    login,
    reparented,
    // this side only: the pipes are connected, or the host is gone
    linked = 128,
    gone,
    _,
};

const Header = extern struct {
    kind: u8,
    pad: [3]u8 = .{ 0, 0, 0 },
    len: u32,
};

const Frame = struct {
    kind: Kind,
    payload: []u8,

    fn free(self: *Frame) void {
        @memset(self.payload, 0); // a login or an init carries a password
        frame_alloc.free(self.payload);
        frame_alloc.destroy(self);
    }
};

/// Frames cross threads: an allocator any thread may use.
const frame_alloc = std.heap.smp_allocator;

const Rect = extern struct { x: i32, y: i32, w: i32, h: i32 };
const State = extern struct { connected: u8, paused: u8, pad: [2]u8 = .{ 0, 0 }, desk_w: i32, desk_h: i32 };
const Ready = extern struct { control: u64, transfer_letter: u8, pad: [7]u8 = .{0} ** 7 };

const Init = struct {
    parent: u64,
    width: i32,
    height: i32,
    server: []const u8,
    port: u16,
    user: []const u8,
    password: ?[]const u8 = null,
    profile_id: ?[]const u8 = null,
    transfer_dir: ?[]const u8 = null,
    options: rdp_pane.Options,
};

const RunLine = struct {
    line: []const u8,
    clipboard_after: ?[]const u8 = null,
};

const Login = struct {
    user: []const u8,
    password: ?[]const u8 = null,
};

fn writeAll(handle: HANDLE, bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        var written: u32 = 0;
        const chunk: u32 = @intCast(@min(bytes.len - at, 1 << 30));
        if (WriteFile(handle, bytes.ptr + at, chunk, &written, null) == 0) return false;
        if (written == 0) return false;
        at += written;
    }
    return true;
}

fn writeFrame(handle: HANDLE, kind: Kind, payload: []const u8) bool {
    const header: Header = .{ .kind = @intFromEnum(kind), .len = @intCast(payload.len) };
    return writeAll(handle, std.mem.asBytes(&header)) and writeAll(handle, payload);
}

fn readExact(handle: HANDLE, buf: []u8) bool {
    var at: usize = 0;
    while (at < buf.len) {
        var got: u32 = 0;
        if (ReadFile(handle, buf.ptr + at, @intCast(buf.len - at), &got, null) == 0) return false;
        if (got == 0) return false;
        at += got;
    }
    return true;
}

/// The next frame, or null at the end of the pipe (or a broken one).
fn readFrame(handle: HANDLE) ?*Frame {
    var header: Header = undefined;
    if (!readExact(handle, std.mem.asBytes(&header))) return null;
    if (header.len > max_frame_len) return null;
    const payload = frame_alloc.alloc(u8, header.len) catch return null;
    if (!readExact(handle, payload)) {
        frame_alloc.free(payload);
        return null;
    }
    const frame = frame_alloc.create(Frame) catch {
        frame_alloc.free(payload);
        return null;
    };
    frame.* = .{ .kind = @enumFromInt(header.kind), .payload = payload };
    return frame;
}

fn emptyFrame(kind: Kind) ?*Frame {
    const frame = frame_alloc.create(Frame) catch return null;
    frame.* = .{ .kind = kind, .payload = &.{} };
    return frame;
}

fn asValue(comptime T: type, payload: []const u8) ?T {
    if (payload.len != @sizeOf(T)) return null;
    return std.mem.bytesToValue(T, payload[0..@sizeOf(T)]);
}

fn jsonAlloc(alloc: Allocator, value: anytype) ![]u8 {
    return std.fmt.allocPrint(alloc, "{f}", .{std.json.fmt(value, .{})});
}

// --- Hosts alive, for the clipboard and the hang watch --------------------

var host_pids_mutex: std.Thread.Mutex = .{};
var host_pids: [64]u32 = .{0} ** 64;
var live_hosts = std.atomic.Value(u32).init(0);

fn addHostPid(pid: u32) void {
    host_pids_mutex.lock();
    defer host_pids_mutex.unlock();
    for (&host_pids) |*slot| if (slot.* == 0) {
        slot.* = pid;
        return;
    };
}

fn removeHostPid(pid: u32) void {
    host_pids_mutex.lock();
    defer host_pids_mutex.unlock();
    for (&host_pids) |*slot| if (slot.* == pid) {
        slot.* = 0;
    };
}

/// `pid` is a session host this koreterm started (its control owns what
/// was copied in its session: `rdp_clipboard.sessionOwner`).
pub fn isHostProcess(pid: u32) bool {
    if (pid == 0) return false;
    host_pids_mutex.lock();
    defer host_pids_mutex.unlock();
    for (host_pids) |slot| if (slot == pid) return true;
    return false;
}

/// Session hosts running now.
pub fn liveCount() u32 {
    return live_hosts.load(.acquire);
}

// --- This side: the link to one host ----------------------------------------

/// What the proxy shares with its reader and watch threads. Freed by the
/// last of the three to let go.
const Link = struct {
    refs: std.atomic.Value(u32) = .init(1),
    process: HANDLE,
    pid: u32,
    /// Server ends: this side writes `commands` and reads `events`.
    commands: HANDLE,
    events: HANDLE,
    /// The pipes' names, for `unblockConnect`.
    commands_name: [:0]u16,
    events_name: [:0]u16,
    /// The proxy's message window, 0 once the proxy is gone.
    notify: std.atomic.Value(usize) = .init(0),
    /// The host's control window, once it said `ready`.
    control: std.atomic.Value(usize) = .init(0),
    linked: std.atomic.Value(bool) = .init(false),
    /// The watch ended the host for not answering.
    hung: std.atomic.Value(bool) = .init(false),
    /// Set when the host has moved the control (`reparented`).
    ack: HANDLE,
    started_ms: u64,

    fn retain(self: *Link) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    fn release(self: *Link) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        removeHostPid(self.pid);
        _ = live_hosts.fetchSub(1, .acq_rel);
        _ = CloseHandle(self.commands);
        _ = CloseHandle(self.events);
        _ = CloseHandle(self.ack);
        _ = CloseHandle(self.process);
        frame_alloc.free(self.commands_name);
        frame_alloc.free(self.events_name);
        frame_alloc.destroy(self);
    }

    /// Hand `frame` to the proxy's window; freed here when there is none.
    fn post(self: *Link, frame: *Frame) void {
        const notify = self.notify.load(.acquire);
        if (notify != 0 and sys.PostMessageW(@ptrFromInt(notify), WM_RDP_REMOTE_FRAME, 0, @bitCast(@intFromPtr(frame))) != 0) return;
        frame.free();
    }

    fn postEmpty(self: *Link, kind: Kind) void {
        if (emptyFrame(kind)) |frame| self.post(frame);
    }

    /// Start the host: two pipes with a name no other process can guess,
    /// then koreterm.exe with `host_flag`, the pipes' name and this pid.
    fn spawn() !*Link {
        var random: [16]u8 = undefined;
        std.crypto.random.bytes(&random);
        const pid = GetCurrentProcessId();
        var base_buf: [128]u8 = undefined;
        const hex = std.fmt.bytesToHex(random, .lower);
        const base = try std.fmt.bufPrint(&base_buf, "koreterm-rdp-{d}-{s}", .{ pid, &hex });

        var name_buf: [160]u8 = undefined;
        const commands_name = try std.unicode.utf8ToUtf16LeAllocZ(frame_alloc, try std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\{s}-c", .{base}));
        errdefer frame_alloc.free(commands_name);
        const events_name = try std.unicode.utf8ToUtf16LeAllocZ(frame_alloc, try std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\{s}-e", .{base}));
        errdefer frame_alloc.free(events_name);

        const commands = CreateNamedPipeW(commands_name.ptr, PIPE_ACCESS_OUTBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_TYPE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, pipe_buffer_len, 0, 0, null);
        if (commands == windows.INVALID_HANDLE_VALUE) return error.PipeFailed;
        errdefer _ = CloseHandle(commands);
        const events = CreateNamedPipeW(events_name.ptr, PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_TYPE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 0, pipe_buffer_len, 0, null);
        if (events == windows.INVALID_HANDLE_VALUE) return error.PipeFailed;
        errdefer _ = CloseHandle(events);
        const ack = CreateEventW(null, 0, 0, null) orelse return error.EventFailed;
        errdefer _ = CloseHandle(ack);

        var exe_buf: [windows.PATH_MAX_WIDE:0]u16 = undefined;
        const exe_len = GetModuleFileNameW(null, &exe_buf, @intCast(exe_buf.len));
        if (exe_len == 0 or exe_len >= exe_buf.len) return error.NoExecutable;
        var args_buf: [256]u8 = undefined;
        const args = try std.fmt.bufPrint(&args_buf, " " ++ host_flag ++ " {s} {d}", .{ base, pid });
        const args_w = try std.unicode.utf8ToUtf16LeAlloc(frame_alloc, args);
        defer frame_alloc.free(args_w);
        const command_line = try std.mem.concatWithSentinel(frame_alloc, u16, &.{ L("\""), exe_buf[0..exe_len], L("\""), args_w }, 0);
        defer frame_alloc.free(command_line);

        var si: STARTUPINFOW = .{ .cb = @sizeOf(STARTUPINFOW) };
        var pi: PROCESS_INFORMATION = undefined;
        // No handle is inherited: the host opens the pipes by name.
        if (CreateProcessW(null, command_line.ptr, null, null, 0, 0, null, null, &si, &pi) == 0) return error.ProcessFailed;
        _ = CloseHandle(pi.hThread);
        const process = pi.hProcess orelse return error.ProcessFailed;

        const self = frame_alloc.create(Link) catch |err| {
            _ = TerminateProcess(process, 1);
            _ = CloseHandle(process);
            return err;
        };
        self.* = .{
            .process = process,
            .pid = pi.dwProcessId,
            .commands = commands,
            .events = events,
            .commands_name = commands_name,
            .events_name = events_name,
            .ack = ack,
            .started_ms = hang_watch.monotonicMs(),
        };
        addHostPid(self.pid);
        _ = live_hosts.fetchAdd(1, .acq_rel);
        return self;
    }

    /// Connect the pipes, then hand every event to the proxy until the
    /// host is gone.
    fn readLoop(self: *Link) void {
        defer self.release();
        if (!connectPipe(self.commands) or !connectPipe(self.events)) {
            self.postGone();
            return;
        }
        self.linked.store(true, .release);
        self.postEmpty(.linked);
        while (readFrame(self.events)) |frame| {
            if (frame.kind == .reparented) {
                _ = SetEvent(self.ack);
                frame.free();
                continue;
            }
            if (frame.kind == .ready) if (asValue(Ready, frame.payload)) |ready| {
                self.control.store(@intCast(ready.control), .release);
            };
            self.post(frame);
        }
        self.postGone();
    }

    fn postGone(self: *Link) void {
        const frame = emptyFrame(.gone) orelse return;
        self.post(frame);
    }

    /// Ping the host's control once a second; end a host that stops
    /// answering, or that never shows its control.
    fn watchLoop(self: *Link) void {
        defer self.release();
        var stalled_since: ?u64 = null;
        while (true) {
            if (WaitForSingleObject(self.process, 1000) == WAIT_OBJECT_0) {
                // Dead before it connected: the reader still waits there.
                if (!self.linked.load(.acquire)) self.unblockConnect();
                return;
            }
            const now = hang_watch.monotonicMs();
            const control = self.control.load(.acquire);
            if (control == 0) {
                if (now -| self.started_ms >= start_limit_ms) {
                    hang_watch.note("rdp host pid={d} showed no control in {d} ms: ended", .{ self.pid, now -| self.started_ms });
                    self.hung.store(true, .release);
                    _ = TerminateProcess(self.process, 0xC0DE);
                }
                continue;
            }
            const window: HWND = @ptrFromInt(control);
            var result: usize = 0;
            if (sys.SendMessageTimeoutW(window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 1000, &result) != 0 or sys.IsWindow(window) == 0) {
                if (stalled_since) |since| {
                    const ms = hang_watch.monotonicMs() -| since;
                    if (ms >= 2000) hang_watch.note("rdp host pid={d} answers again after {d} ms", .{ self.pid, ms });
                }
                stalled_since = null;
                continue;
            }
            const since = stalled_since orelse blk: {
                stalled_since = now;
                break :blk now;
            };
            if (now -| since < kill_after_ms) continue;
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = minidump.writeProcessHangDump(self.process, self.pid, &path_buf) catch |err| blk: {
                log.warn("rdp host dump not written err={}", .{err});
                break :blk "(no dump)";
            };
            hang_watch.note("rdp host pid={d} did not answer for {d} ms: ended; dump={s}", .{ self.pid, now -| since, std.fs.path.basename(path) });
            self.hung.store(true, .release);
            _ = TerminateProcess(self.process, 0xC0DE);
            stalled_since = null;
        }
    }

    /// The reader waits in ConnectNamedPipe for a host that died first:
    /// connect to the pipes and let go at once, so it reads their end.
    fn unblockConnect(self: *Link) void {
        for ([_][:0]const u16{ self.commands_name, self.events_name }) |name| {
            const access: u32 = if (name.ptr == self.commands_name.ptr) windows.GENERIC_READ else windows.GENERIC_WRITE;
            const client = windows.kernel32.CreateFileW(name.ptr, access, 0, null, windows.OPEN_EXISTING, 0, null);
            if (client != windows.INVALID_HANDLE_VALUE) _ = CloseHandle(client);
        }
    }
};

fn connectPipe(pipe: HANDLE) bool {
    if (ConnectNamedPipe(pipe, null) != 0) return true;
    return windows.kernel32.GetLastError() == .PIPE_CONNECTED;
}

/// Wait up to `ms` for one of `handles`, answering the messages other
/// threads send this one meanwhile (a host's window under this thread's
/// window sends some while it moves or goes). The index signalled, or null.
fn waitAnswering(handles: []const HANDLE, ms: u32) ?usize {
    const deadline = hang_watch.monotonicMs() + ms;
    while (true) {
        const now = hang_watch.monotonicMs();
        if (now >= deadline) return null;
        const left: u32 = @intCast(deadline - now);
        const r = MsgWaitForMultipleObjects(@intCast(handles.len), handles.ptr, 0, left, QS_SENDMESSAGE);
        if (r < WAIT_OBJECT_0 + handles.len) return r - WAIT_OBJECT_0;
        if (r == WAIT_OBJECT_0 + handles.len) {
            var msg: sys.MSG = undefined;
            // Dispatches the sent messages; removes nothing posted.
            _ = sys.PeekMessageW(&msg, null, 0, 0, PM_NOREMOVE | PM_QS_SENDMESSAGE);
            continue;
        }
        return null;
    }
}

// --- This side: the proxy -----------------------------------------------

/// A Remote Desktop session run by a host process; the interface
/// `rdp_pane.Local` has, for the tabs and groups. What the host reports
/// (connected, paused, the desktop's size) is kept here as it arrives.
pub const Pane = struct {
    alloc: Allocator,
    link: *Link,
    notify: HWND,
    events: rdp_pane.Events,
    options: rdp_pane.Options,
    profile_id: ?[]u8 = null,
    server: []u8 = &.{},
    port: u16 = 3389,
    user: []u8 = &.{},
    password: ?[]u8 = null,
    transfer_dir: ?[]u8 = null,
    transfer_letter: ?u8 = null,
    connected: bool = false,
    paused: bool = false,
    desk_w: i32,
    desk_h: i32,
    /// A line is being typed into the session (`typeRunLine`).
    sending: bool = false,
    /// Frames written before the pipes connected.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// The host is gone; nothing more is written.
    gone: bool = false,

    /// Start a host covering `parent`'s client area (`width` x `height`)
    /// with a session to `target`. Null when no host can be started; a
    /// host that cannot make the control ends the session (`Events.ended`).
    pub fn create(alloc: Allocator, parent: HWND, target: rdp_pane.Target, login: rdp_pane.Login, width: i32, height: i32, options: rdp_pane.Options, events: rdp_pane.Events) ?*Pane {
        clipChildren(parent);
        const link = Link.spawn() catch |err| {
            log.warn("rdp host could not start err={}", .{err});
            return null;
        };
        const self = alloc.create(Pane) catch {
            _ = TerminateProcess(link.process, 1);
            link.release();
            return null;
        };
        self.* = .{
            .alloc = alloc,
            .link = link,
            .notify = undefined,
            .events = events,
            .options = options,
            .desk_w = std.math.clamp(width, 200, 8192),
            .desk_h = std.math.clamp(height, 200, 8192),
            .server = alloc.dupe(u8, target.server) catch &.{},
            .port = target.port,
            .user = alloc.dupe(u8, login.user) catch &.{},
        };
        self.profile_id = if (login.profile_id) |id| alloc.dupe(u8, id) catch null else null;
        self.password = if (login.password) |text| alloc.dupe(u8, text) catch null else null;
        self.transfer_dir = if (login.transfer_dir) |dir| alloc.dupe(u8, dir) catch null else null;
        self.notify = createNotifyWindow(self) orelse {
            _ = TerminateProcess(link.process, 1);
            self.freeOwned();
            link.release();
            alloc.destroy(self);
            return null;
        };
        link.notify.store(@intFromPtr(self.notify), .release);

        link.retain();
        const reader = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Link.readLoop, .{link}) catch {
            link.release();
            self.abandon();
            return null;
        };
        reader.detach();
        link.retain();
        const watcher = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Link.watchLoop, .{link}) catch {
            link.release();
            // The reader ends when the process does.
            self.abandon();
            return null;
        };
        watcher.detach();

        const init: Init = .{
            .parent = @intFromPtr(parent),
            .width = width,
            .height = height,
            .server = target.server,
            .port = target.port,
            .user = login.user,
            .password = login.password,
            .profile_id = login.profile_id,
            .transfer_dir = login.transfer_dir,
            .options = options,
        };
        const json = jsonAlloc(alloc, init) catch {
            self.abandon();
            return null;
        };
        defer {
            @memset(json, 0);
            alloc.free(json);
        }
        self.send(.init, json);
        return self;
    }

    /// End the host at once and free the proxy, telling no one: a create
    /// that failed half way.
    fn abandon(self: *Pane) void {
        _ = TerminateProcess(self.link.process, 1);
        self.free();
    }

    fn send(self: *Pane, kind: Kind, payload: []const u8) void {
        if (self.gone) return;
        if (!self.link.linked.load(.acquire)) {
            const header: Header = .{ .kind = @intFromEnum(kind), .len = @intCast(payload.len) };
            self.pending.appendSlice(self.alloc, std.mem.asBytes(&header)) catch return;
            self.pending.appendSlice(self.alloc, payload) catch return;
            return;
        }
        if (!writeFrame(self.link.commands, kind, payload)) self.gone = true;
    }

    fn sendValue(self: *Pane, kind: Kind, value: anytype) void {
        self.send(kind, std.mem.asBytes(&value));
    }

    fn flushPending(self: *Pane) void {
        defer {
            @memset(self.pending.items, 0);
            self.pending.clearAndFree(self.alloc);
        }
        if (self.gone or self.pending.items.len == 0) return;
        if (!writeAll(self.link.commands, self.pending.items)) self.gone = true;
    }

    pub fn transfer(self: *const Pane) ?struct { dir: []const u8, letter: u8 } {
        const dir = self.transfer_dir orelse return null;
        return .{ .dir = dir, .letter = self.transfer_letter orelse return null };
    }

    pub fn resize(self: *Pane, width: i32, height: i32) void {
        self.sendValue(.resize, Rect{ .x = 0, .y = 0, .w = width, .h = height });
    }

    pub fn placeIn(self: *Pane, x: i32, y: i32, width: i32, height: i32) void {
        self.sendValue(.place_in, Rect{ .x = x, .y = y, .w = width, .h = height });
    }

    pub fn keepDesktop(self: *Pane, on: bool) void {
        self.sendValue(.keep_desktop, @as(u8, @intFromBool(on)));
    }

    pub fn setDesktopScale(self: *Pane, pct: u8) void {
        self.sendValue(.desktop_scale, pct);
    }

    pub fn desktopSize(self: *const Pane) [2]i32 {
        return .{ self.desk_w, self.desk_h };
    }

    pub fn setDesktopSize(self: *Pane, width: i32, height: i32) void {
        self.sendValue(.desktop_size, Rect{ .x = 0, .y = 0, .w = width, .h = height });
    }

    /// Move the control under `parent`, telling `events` from now on.
    /// Waits (up to `reparent_wait_ms`) for the host to have moved it: the
    /// caller may destroy the old parent next, and that would take the
    /// host's control with it. A host that does not answer is ended.
    pub fn reparent(self: *Pane, parent: HWND, events: rdp_pane.Events) void {
        self.events = events;
        if (self.gone) return;
        clipChildren(parent);
        _ = ResetEvent(self.link.ack);
        self.sendValue(.reparent, @as(u64, @intFromPtr(parent)));
        if (self.gone) return;
        // A host still starting (its control not shown yet) takes the
        // command once it has made the control: give it its start's time.
        const limit: u32 = if (self.link.control.load(.acquire) == 0) @intCast(start_limit_ms) else reparent_wait_ms;
        if (waitAnswering(&.{ self.link.ack, self.link.process }, limit) == null) self.endStuckHost("reparent");
    }

    fn endStuckHost(self: *Pane, what: []const u8) void {
        hang_watch.note("rdp host pid={d} did not answer {s} in time: ended", .{ self.link.pid, what });
        self.link.hung.store(true, .release);
        _ = TerminateProcess(self.link.process, 0xC0DE);
        _ = WaitForSingleObject(self.link.process, 2000);
        self.gone = true;
    }

    pub fn setInteractive(self: *Pane, on: bool) void {
        self.sendValue(.interactive, @as(u8, @intFromBool(on)));
    }

    pub fn isPaused(self: *const Pane) bool {
        return self.paused;
    }

    pub fn reconnectNow(self: *Pane) void {
        self.send(.reconnect_now, &.{});
    }

    pub fn applyOptions(self: *Pane, options: rdp_pane.Options) void {
        self.options = options;
        const json = jsonAlloc(self.alloc, options) catch return;
        defer self.alloc.free(json);
        self.send(.options, json);
    }

    pub fn focus(self: *Pane) void {
        self.send(.focus, &.{});
    }

    pub fn isConnected(self: *Pane) bool {
        return self.connected and !self.gone;
    }

    pub fn remoting(self: *const Pane) rdp_pane.Remoting {
        return .{ .server = self.server, .user = self.user, .password = self.password, .profile_id = self.profile_id, .port = self.port };
    }

    pub fn typeRunLine(self: *Pane, line: []const u8) rdp_pane.SendError!void {
        return self.typeRunLineThen(line, null);
    }

    /// As `rdp_pane.Local.typeRunLineThen`, in the host. What it refuses
    /// there comes back as `Events.sent(.failed)`.
    pub fn typeRunLineThen(self: *Pane, line: []const u8, clipboard_after: ?[]const u8) rdp_pane.SendError!void {
        if (!self.isConnected()) return error.NotConnected;
        if (self.sending) return error.Busy;
        const json = jsonAlloc(self.alloc, RunLine{ .line = line, .clipboard_after = clipboard_after }) catch return error.OutOfMemory;
        defer self.alloc.free(json);
        self.sending = true;
        self.send(.run_line, json);
    }

    pub fn openTaskManager(self: *Pane) rdp_pane.SendError!void {
        if (!self.isConnected()) return error.NotConnected;
        if (self.sending) return error.Busy;
        self.send(.task_manager, &.{});
    }

    /// End the session and the host. The host disconnects and ends; one
    /// that does not within `quit_wait_ms` is ended, so the windows under
    /// which its control lives can go.
    pub fn destroy(self: *Pane) void {
        if (!self.gone and self.link.linked.load(.acquire)) {
            self.send(.quit, &.{});
            if (waitAnswering(&.{self.link.process}, quit_wait_ms) == null) {
                hang_watch.note("rdp host pid={d} did not end in {d} ms: ended", .{ self.link.pid, quit_wait_ms });
                _ = TerminateProcess(self.link.process, 0xC0DE);
                _ = WaitForSingleObject(self.link.process, 2000);
            }
        } else {
            _ = TerminateProcess(self.link.process, 0);
            _ = WaitForSingleObject(self.link.process, 2000);
        }
        self.free();
    }

    /// Free the proxy and its window; the threads let go of the link.
    fn free(self: *Pane) void {
        self.link.notify.store(0, .release);
        // Frames posted and not yet handled are freed with the window.
        var msg: sys.MSG = undefined;
        while (sys.PeekMessageW(&msg, self.notify, WM_RDP_REMOTE_FRAME, WM_RDP_REMOTE_FRAME, PM_REMOVE) != 0) {
            if (msg.lParam != 0) {
                const frame: *Frame = @ptrFromInt(@as(usize, @bitCast(msg.lParam)));
                frame.free();
            }
        }
        _ = sys.SetWindowLongPtrW(self.notify, GWLP_USERDATA, 0);
        _ = sys.DestroyWindow(self.notify);
        self.freeOwned();
        self.link.release();
        self.alloc.destroy(self);
    }

    fn freeOwned(self: *Pane) void {
        @memset(self.pending.items, 0);
        self.pending.deinit(self.alloc);
        if (self.password) |text| {
            @memset(text, 0);
            self.alloc.free(text);
        }
        self.password = null;
        self.alloc.free(self.user);
        self.alloc.free(self.server);
        if (self.profile_id) |id| self.alloc.free(id);
        if (self.transfer_dir) |dir| self.alloc.free(dir);
    }

    /// The session is over: free the proxy, then tell the caller, as
    /// `rdp_pane.Local` does (the pane is gone when `ended` runs).
    fn finish(self: *Pane, hung: bool) void {
        const events = self.events;
        if (!self.gone) _ = WaitForSingleObject(self.link.process, 1000);
        self.gone = true;
        self.free();
        if (hung) {
            if (events.hung) |cb| return cb(events.ctx);
        }
        events.ended(events.ctx);
    }

    fn onFrame(self: *Pane, frame: *Frame) void {
        defer frame.free();
        switch (frame.kind) {
            .linked => self.flushPending(),
            .ready => if (asValue(Ready, frame.payload)) |ready| {
                if (ready.transfer_letter != 0) self.transfer_letter = ready.transfer_letter;
            },
            .failed => {
                log.warn("rdp host could not make the Remote Desktop control", .{});
                self.finish(false);
            },
            .connected => self.events.connected(self.events.ctx),
            .ended => self.finish(false),
            .released => self.events.released(self.events.ctx),
            .sent => if (frame.payload.len == 1) {
                self.sending = false;
                self.events.sent(self.events.ctx, if (frame.payload[0] == 0) .run_line else .failed);
            },
            .send_refused => {
                self.sending = false;
                self.events.sent(self.events.ctx, .failed);
            },
            .waiting => if (self.events.waiting) |cb| cb(self.events.ctx),
            .paused => if (asValue(u32, frame.payload)) |minutes| {
                if (self.events.paused) |cb| cb(self.events.ctx, minutes);
            },
            .state => if (asValue(State, frame.payload)) |state| {
                self.connected = state.connected != 0;
                self.paused = state.paused != 0;
                self.desk_w = state.desk_w;
                self.desk_h = state.desk_h;
            },
            .login => self.takeLogin(frame.payload),
            .gone => self.finish(self.link.hung.load(.acquire)),
            else => {},
        }
    }

    /// The login typed into the host's credential prompt, for PowerShell
    /// remoting (`remoting`).
    fn takeLogin(self: *Pane, payload: []const u8) void {
        const parsed = std.json.parseFromSlice(Login, self.alloc, payload, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const user = self.alloc.dupe(u8, parsed.value.user) catch return;
        const password = if (parsed.value.password) |text| self.alloc.dupe(u8, text) catch {
            self.alloc.free(user);
            return;
        } else null;
        self.alloc.free(self.user);
        self.user = user;
        if (self.password) |text| {
            @memset(text, 0);
            self.alloc.free(text);
        }
        self.password = password;
        if (parsed.value.password) |text| @memset(@constCast(text), 0);
    }
};

/// The pane's own painting must not cover the host's control.
fn clipChildren(parent: HWND) void {
    const WS_CLIPCHILDREN: isize = 0x02000000;
    _ = sys.SetWindowLongPtrW(parent, GWL_STYLE, sys.GetWindowLongPtrW(parent, GWL_STYLE) | WS_CLIPCHILDREN);
}

const notify_class = L("koreterm.rdp_remote");
var notify_class_registered = false;

fn createNotifyWindow(pane: *Pane) ?HWND {
    const instance = sys.GetModuleHandleW(null);
    if (!notify_class_registered) {
        const wc: types.WNDCLASSEXW = .{
            .cbSize = @sizeOf(types.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &notifyProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = instance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = notify_class,
            .hIconSm = null,
        };
        if (sys.RegisterClassExW(&wc) == 0 and windows.kernel32.GetLastError() != .CLASS_ALREADY_EXISTS) return null;
        notify_class_registered = true;
    }
    const HWND_MESSAGE: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
    const hwnd = sys.CreateWindowExW(0, notify_class, notify_class, 0, 0, 0, 0, 0, HWND_MESSAGE, null, instance, null) orelse return null;
    _ = sys.SetWindowLongPtrW(hwnd, GWLP_USERDATA, @bitCast(@intFromPtr(pane)));
    return hwnd;
}

fn notifyProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(.winapi) LRESULT {
    if (msg == WM_RDP_REMOTE_FRAME) {
        if (lparam == 0) return 0;
        const frame: *Frame = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const raw = sys.GetWindowLongPtrW(hwnd, GWLP_USERDATA);
        if (raw == 0) {
            frame.free();
            return 0;
        }
        const pane: *Pane = @ptrFromInt(@as(usize, @bitCast(raw)));
        pane.onFrame(frame);
        return 0;
    }
    return sys.DefWindowProcW(hwnd, msg, wparam, lparam);
}

// --- The host process ---------------------------------------------------

/// Run as a session's host when the command line asks for it
/// (`host_flag`); the process's exit code, or null for a normal start.
pub fn maybeRunHost() ?u8 {
    var args = std.process.argsWithAllocator(std.heap.page_allocator) catch return null;
    defer args.deinit();
    _ = args.next();
    const flag = args.next() orelse return null;
    if (!std.mem.eql(u8, flag, host_flag)) return null;
    const base = args.next() orelse return 2;
    const parent_pid = std.fmt.parseInt(u32, args.next() orelse return 2, 10) catch return 2;
    return hostMain(base, parent_pid);
}

const Host = struct {
    alloc: Allocator,
    commands: HANDLE,
    events: HANDLE,
    window: HWND,
    local: ?*rdp_pane.Local = null,
    last_state: State = .{ .connected = 0xFF, .paused = 0xFF, .desk_w = 0, .desk_h = 0 },
    last_password: ?[*]const u8 = null,
    quitting: bool = false,

    fn emit(self: *Host, kind: Kind, payload: []const u8) void {
        _ = writeFrame(self.events, kind, payload);
    }

    fn emitValue(self: *Host, kind: Kind, value: anytype) void {
        self.emit(kind, std.mem.asBytes(&value));
    }

    fn paneEvents(self: *Host) rdp_pane.Events {
        return .{
            .ctx = self,
            .ended = &onEnded,
            .released = &onReleased,
            .connected = &onConnected,
            .sent = &onSent,
            .waiting = &onWaiting,
            .paused = &onPaused,
        };
    }

    fn of(ctx: *anyopaque) *Host {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEnded(ctx: *anyopaque) void {
        const self = of(ctx);
        // The control destroyed itself.
        self.local = null;
        self.emit(.ended, &.{});
        self.quit();
    }
    fn onReleased(ctx: *anyopaque) void {
        of(ctx).emit(.released, &.{});
    }
    fn onConnected(ctx: *anyopaque) void {
        const self = of(ctx);
        self.syncState();
        self.emit(.connected, &.{});
    }
    fn onSent(ctx: *anyopaque, outcome: rdp_pane.Sent) void {
        of(ctx).emitValue(.sent, @as(u8, if (outcome == .run_line) 0 else 1));
    }
    fn onWaiting(ctx: *anyopaque) void {
        of(ctx).emit(.waiting, &.{});
    }
    fn onPaused(ctx: *anyopaque, minutes: u32) void {
        const self = of(ctx);
        self.syncState();
        self.emitValue(.paused, minutes);
    }

    fn quit(self: *Host) void {
        if (self.quitting) return;
        self.quitting = true;
        sys.PostQuitMessage(0);
    }

    /// What koreterm keeps of the session, sent when it changes; and a
    /// login typed into the credential prompt.
    fn syncState(self: *Host) void {
        const local = self.local orelse return;
        const size = local.desktopSize();
        const state: State = .{
            .connected = @intFromBool(local.isConnected()),
            .paused = @intFromBool(local.isPaused()),
            .desk_w = size[0],
            .desk_h = size[1],
        };
        if (!std.mem.eql(u8, std.mem.asBytes(&state), std.mem.asBytes(&self.last_state))) {
            self.last_state = state;
            self.emitValue(.state, state);
        }
        const password_ptr: ?[*]const u8 = if (local.password) |text| text.ptr else null;
        if (password_ptr != self.last_password) {
            self.last_password = password_ptr;
            const json = jsonAlloc(self.alloc, Login{ .user = local.user, .password = local.password }) catch return;
            defer {
                @memset(json, 0);
                self.alloc.free(json);
            }
            self.emit(.login, json);
        }
    }

    fn command(self: *Host, frame: *Frame) void {
        const local = self.local orelse {
            // Ending: koreterm still waits for its move.
            if (frame.kind == .reparent) self.emit(.reparented, &.{});
            return;
        };
        switch (frame.kind) {
            .resize => if (asValue(Rect, frame.payload)) |r| local.resize(r.w, r.h),
            .place_in => if (asValue(Rect, frame.payload)) |r| local.placeIn(r.x, r.y, r.w, r.h),
            .keep_desktop => if (frame.payload.len == 1) local.keepDesktop(frame.payload[0] != 0),
            .desktop_scale => if (frame.payload.len == 1) local.setDesktopScale(frame.payload[0]),
            .desktop_size => if (asValue(Rect, frame.payload)) |r| local.setDesktopSize(r.w, r.h),
            .reparent => if (asValue(u64, frame.payload)) |parent| {
                if (parent != 0) local.reparent(@ptrFromInt(@as(usize, @intCast(parent))), self.paneEvents());
                self.emit(.reparented, &.{});
            },
            .interactive => if (frame.payload.len == 1) local.setInteractive(frame.payload[0] != 0),
            .reconnect_now => local.reconnectNow(),
            .options => {
                const parsed = std.json.parseFromSlice(rdp_pane.Options, self.alloc, frame.payload, .{ .ignore_unknown_fields = true }) catch return;
                defer parsed.deinit();
                local.applyOptions(parsed.value);
            },
            .focus => local.focus(),
            .run_line => {
                const parsed = std.json.parseFromSlice(RunLine, self.alloc, frame.payload, .{ .ignore_unknown_fields = true }) catch
                    return self.emit(.send_refused, &.{});
                defer parsed.deinit();
                local.typeRunLineThen(parsed.value.line, parsed.value.clipboard_after) catch
                    return self.emit(.send_refused, &.{});
            },
            .task_manager => local.openTaskManager() catch return self.emit(.send_refused, &.{}),
            .quit => {
                self.local = null;
                local.destroy();
                self.quit();
                return;
            },
            else => {},
        }
        self.syncState();
    }
};

var host_state: ?*Host = null;
const state_timer: usize = 0x5253_5441; // "RSTA"

fn hostProc(hwnd: HWND, msg: UINT, wparam: WPARAM, lparam: LPARAM) callconv(.winapi) LRESULT {
    if (msg == WM_RDP_HOST_COMMAND) {
        const host = host_state orelse return 0;
        if (lparam == 0) {
            // koreterm closed the pipe: it is gone, or done with us.
            if (host.local) |local| {
                host.local = null;
                local.destroy();
            }
            host.quit();
            return 0;
        }
        const frame: *Frame = @ptrFromInt(@as(usize, @bitCast(lparam)));
        defer frame.free();
        host.command(frame);
        return 0;
    }
    return sys.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn hostTimer(_: ?HWND, _: UINT, _: usize, _: u32) callconv(.winapi) void {
    if (host_state) |host| host.syncState();
}

/// Read koreterm's commands and post them to the host's window; the end of
/// the pipe posts a null.
fn hostReadLoop(commands: HANDLE, window: HWND) void {
    while (readFrame(commands)) |frame| {
        if (sys.PostMessageW(window, WM_RDP_HOST_COMMAND, 0, @bitCast(@intFromPtr(frame))) == 0) frame.free();
    }
    _ = sys.PostMessageW(window, WM_RDP_HOST_COMMAND, 0, 0);
}

/// End the host when koreterm ends, even while its UI thread is stuck.
fn watchParent(parent: HANDLE) void {
    _ = WaitForSingleObject(parent, INFINITE);
    _ = TerminateProcess(GetCurrentProcess(), 0);
}

fn openPipe(name: []const u8, access: u32) ?HANDLE {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(frame_alloc, name) catch return null;
    defer frame_alloc.free(wide);
    var tries: u32 = 0;
    while (tries < 50) : (tries += 1) {
        const handle = windows.kernel32.CreateFileW(wide.ptr, access, 0, null, windows.OPEN_EXISTING, 0, null);
        if (handle != windows.INVALID_HANDLE_VALUE) return handle;
        if (windows.kernel32.GetLastError() == .PIPE_BUSY) _ = WaitNamedPipeW(wide.ptr, 200) else return null;
    }
    return null;
}

fn hostMain(base: []const u8, parent_pid: u32) u8 {
    const alloc = std.heap.smp_allocator;
    const parent = OpenProcess(SYNCHRONIZE, 0, parent_pid) orelse return 3;
    const parent_watch = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, watchParent, .{parent}) catch return 3;
    parent_watch.detach();

    var name_buf: [160]u8 = undefined;
    const commands = openPipe(std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\{s}-c", .{base}) catch return 4, windows.GENERIC_READ) orelse return 4;
    const events = openPipe(std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\{s}-e", .{base}) catch return 4, windows.GENERIC_WRITE) orelse return 4;

    _ = sys.OleInitialize(null);

    const init_frame = readFrame(commands) orelse return 5;
    defer init_frame.free();
    if (init_frame.kind != .init) return 5;
    const parsed = std.json.parseFromSlice(Init, alloc, init_frame.payload, .{ .ignore_unknown_fields = true }) catch return 5;
    defer parsed.deinit();
    const init = parsed.value;

    const instance = sys.GetModuleHandleW(null);
    const class = L("koreterm.rdp_host");
    const wc: types.WNDCLASSEXW = .{
        .cbSize = @sizeOf(types.WNDCLASSEXW),
        .style = 0,
        .lpfnWndProc = &hostProc,
        .cbClsExtra = 0,
        .cbWndExtra = 0,
        .hInstance = instance,
        .hIcon = null,
        .hCursor = null,
        .hbrBackground = null,
        .lpszMenuName = null,
        .lpszClassName = class,
        .hIconSm = null,
    };
    _ = sys.RegisterClassExW(&wc);
    const HWND_MESSAGE: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));
    const window = sys.CreateWindowExW(0, class, class, 0, 0, 0, 0, 0, HWND_MESSAGE, null, instance, null) orelse return 6;

    var host: Host = .{ .alloc = alloc, .commands = commands, .events = events, .window = window };
    host_state = &host;

    const parent_window: HWND = @ptrFromInt(@as(usize, @intCast(init.parent)));
    host.local = rdp_pane.Local.create(alloc, parent_window, .{
        .protocol = .rdp,
        .server = init.server,
        .port = init.port,
        .user = init.user,
    }, .{
        .profile_id = init.profile_id,
        .user = init.user,
        .password = init.password,
        .transfer_dir = init.transfer_dir,
    }, init.width, init.height, init.options, host.paneEvents());
    if (init.password) |text| @memset(@constCast(text), 0);
    const local = host.local orelse {
        host.emit(.failed, &.{});
        return 7;
    };
    // The password the init carried is not a typed one.
    host.last_password = if (local.password) |text| text.ptr else null;
    const transfer = local.transfer();
    host.emitValue(.ready, Ready{
        .control = @intFromPtr(local.hwnd),
        .transfer_letter = if (transfer) |t| t.letter else 0,
    });
    host.syncState();

    const reader = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, hostReadLoop, .{ commands, window }) catch return 8;
    reader.detach();
    _ = sys.SetTimer(window, state_timer, 500, @ptrCast(&hostTimer));

    var msg: sys.MSG = undefined;
    while (sys.GetMessageW(&msg, null, 0, 0) > 0) {
        if (rdp_pane.takeReleaseKey(msg.hwnd, msg.message, msg.wParam)) continue;
        _ = sys.TranslateMessage(&msg);
        _ = sys.DispatchMessageW(&msg);
    }
    if (host.local) |still| {
        host.local = null;
        still.destroy();
    }
    host_state = null;
    // Unloading the control's DLLs has nothing to save: end at once.
    _ = TerminateProcess(GetCurrentProcess(), 0);
    return 0;
}

// --- Win32 ----------------------------------------------------------------

const GWL_STYLE: i32 = -16;
const GWLP_USERDATA: i32 = -21;
const PIPE_ACCESS_INBOUND: u32 = 0x1;
const PIPE_ACCESS_OUTBOUND: u32 = 0x2;
const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x00080000;
const PIPE_TYPE_BYTE: u32 = 0x0;
const PIPE_WAIT: u32 = 0x0;
const PIPE_REJECT_REMOTE_CLIENTS: u32 = 0x8;
const SMTO_ABORTIFHUNG: u32 = 0x2;
const WAIT_OBJECT_0: u32 = 0;
const INFINITE: u32 = 0xFFFF_FFFF;
const QS_SENDMESSAGE: u32 = 0x0040;
const PM_NOREMOVE: u32 = 0x0000;
const PM_REMOVE: u32 = 0x0001;
const PM_QS_SENDMESSAGE: u32 = QS_SENDMESSAGE << 16;
const SYNCHRONIZE: u32 = 0x00100000;

const STARTUPINFOW = extern struct {
    cb: u32,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};
const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE,
    hThread: ?HANDLE,
    dwProcessId: u32,
    dwThreadId: u32,
};

extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_size: u32, in_size: u32, timeout: u32, attributes: ?*anyopaque) callconv(.winapi) HANDLE;
extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, ms: u32) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(file: HANDLE, buf: [*]u8, size: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(file: HANDLE, buf: [*]const u8, size: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(handle: ?HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual_reset: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(event: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn ResetEvent(event: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(handle: HANDLE, ms: u32) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(process: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(access: u32, inherit: BOOL, pid: u32) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, name: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: [*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
extern "user32" fn MsgWaitForMultipleObjects(count: u32, handles: [*]const HANDLE, wait_all: BOOL, ms: u32, wake_mask: u32) callconv(.winapi) u32;

test "rdp remote: frame header is eight bytes, kind first" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Header));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Header, "kind"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(Header, "len"));
}

test "rdp remote: an init survives the trip as JSON, options included" {
    const alloc = std.testing.allocator;
    const init: Init = .{
        .parent = 0x1234,
        .width = 800,
        .height = 600,
        .server = "srv",
        .port = 3390,
        .user = "u",
        .password = "p",
        .options = .{ .colors = 16, .experience = .fast, .scaling = .fill, .persistent_reconnect = true },
    };
    const json = try jsonAlloc(alloc, init);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(Init, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 0x1234), parsed.value.parent);
    try std.testing.expectEqualStrings("srv", parsed.value.server);
    try std.testing.expectEqual(@as(u16, 3390), parsed.value.port);
    try std.testing.expectEqualStrings("p", parsed.value.password.?);
    try std.testing.expectEqual(@as(i32, 16), parsed.value.options.colors);
    try std.testing.expectEqual(rdp_pane.Scaling.fill, parsed.value.options.scaling);
    try std.testing.expect(parsed.value.options.persistent_reconnect);
}

test "rdp remote: host pids are found until removed" {
    addHostPid(4242);
    try std.testing.expect(isHostProcess(4242));
    removeHostPid(4242);
    try std.testing.expect(!isHostProcess(4242));
    try std.testing.expect(!isHostProcess(0));
}
