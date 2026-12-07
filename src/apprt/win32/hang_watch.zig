//! Watches koreterm's UI thread from a thread of its own, and leaves
//! evidence when it stops answering.
//!
//! Every window, tab and hosted Remote Desktop control runs on the one UI
//! thread, so a call that never returns there (a Remote Desktop control
//! waiting on its server, a clipboard render, a driver) freezes all of
//! koreterm, and Windows records nothing more than "AppHangB1" without a
//! dump. Once a second the watch sends the App's message window a WM_NULL
//! with a timeout: a thread inside a modal loop (a menu, a move, a COM wait)
//! still answers it, so only a real stall counts. After `dump_after_ms` of
//! stall it writes, once per stall:
//! - `koreterm-hang-<pid>-<ms>.dmp` in the crash folder
//!   (`crash/minidump_windows.zig` `writeHangDump`): every thread's stack;
//! - a line in `hangs.log` beside it: how long, and which Remote Desktop
//!   call was in flight on the UI thread (`rdp_pane.inFlight`), by member
//!   name only, never a server or a user, and how many session hosts run
//!   (`rdp_remote.zig`: sessions run out of process since 2026-12-07, so a
//!   stall with hosts>0 and no call in flight is a wait on a host).
//! When the thread answers again a second line says how long it stalled.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const types = @import("../win32_types.zig");
const minidump = @import("../../crash/minidump_windows.zig");
const rdp_pane = @import("rdp_pane.zig");
const rdp_remote = @import("rdp_remote.zig");

const HWND = types.HWND;
const log = std.log.scoped(.win32_hang_watch);

const WM_NULL: u32 = 0x0000;
const SMTO_NORMAL: u32 = 0x0000;
/// How long one ping waits for the UI thread.
const ping_timeout_ms: u32 = 1000;
/// How often the UI thread is pinged while it answers.
const ping_every_ms: u64 = 1000;
/// Stall length that writes the dump: past Windows' own 5 s "Not
/// responding", before a person gives up and ends the process.
pub const dump_after_ms: u64 = 6000;
/// Stalls shorter than this are not worth a line.
const note_after_ms: u64 = 2000;

pub const Watch = struct {
    target: HWND,
    stop: std.Thread.ResetEvent = .{},
    thread: ?std.Thread = null,

    /// Start watching the thread that owns `target` (the App's message
    /// window). Null in tests, and when no thread can be made.
    pub fn start(alloc: std.mem.Allocator, target: HWND) ?*Watch {
        if (builtin.is_test) return null;
        const self = alloc.create(Watch) catch return null;
        self.* = .{ .target = target };
        self.thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{self}) catch |err| {
            log.warn("hang watch unavailable err={}", .{err});
            alloc.destroy(self);
            return null;
        };
        return self;
    }

    /// Stop and free the watch; call before `target` is destroyed.
    pub fn deinit(self: *Watch, alloc: std.mem.Allocator) void {
        self.stop.set();
        if (self.thread) |thread| thread.join();
        alloc.destroy(self);
    }

    fn run(self: *Watch) void {
        var stalled_since: ?u64 = null;
        var dumped = false;
        while (true) {
            if (self.stop.isSet()) return;
            var result: usize = 0;
            const answered = sys.SendMessageTimeoutW(self.target, WM_NULL, 0, 0, SMTO_NORMAL, ping_timeout_ms, &result) != 0;
            if (self.stop.isSet()) return;
            const now = monotonicMs();
            if (answered) {
                if (stalled_since) |since| {
                    const ms = now -| since + ping_timeout_ms;
                    if (ms >= note_after_ms or dumped) note("ui thread answers again after {d} ms", .{ms});
                }
                stalled_since = null;
                dumped = false;
                self.stop.timedWait(ping_every_ms * std.time.ns_per_ms) catch {};
                continue;
            }
            const since = stalled_since orelse blk: {
                // The ping itself waited `ping_timeout_ms`.
                stalled_since = now -| ping_timeout_ms;
                break :blk stalled_since.?;
            };
            if (!dumped and now -| since >= dump_after_ms) {
                dumped = true;
                self.recordStall(now -| since);
            }
        }
    }

    fn recordStall(_: *Watch, ms: u64) void {
        const call = rdp_pane.inFlight();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = minidump.writeHangDump(&path_buf) catch |err| blk: {
            log.warn("hang dump not written err={}", .{err});
            break :blk "(no dump)";
        };
        var name_buf: [64]u8 = undefined;
        if (call) |c| {
            note("ui thread stalled {d} ms; remote desktop call in flight: {s} for {d} ms, panes={d}, hosts={d}; dump={s}", .{
                ms,
                c.nameUtf8(&name_buf),
                monotonicMs() -| c.since_ms,
                rdp_pane.liveCount(),
                rdp_remote.liveCount(),
                std.fs.path.basename(path),
            });
        } else {
            note("ui thread stalled {d} ms; no remote desktop call in flight, panes={d}, hosts={d}; dump={s}", .{
                ms,
                rdp_pane.liveCount(),
                rdp_remote.liveCount(),
                std.fs.path.basename(path),
            });
        }
    }
};

pub fn monotonicMs() u64 {
    return sys.GetTickCount64();
}

/// One line in `hangs.log` in the crash folder, with the wall-clock time.
/// Best effort; the file starts again past 256 KiB.
pub fn note(comptime fmt: []const u8, args: anytype) void {
    log.warn(fmt, args);
    const dir_path = minidump.directory();
    if (dir_path.len == 0) return;
    var dir = std.fs.openDirAbsolute(dir_path, .{}) catch return;
    defer dir.close();
    const file = dir.createFile("hangs.log", .{ .truncate = false }) catch return;
    defer file.close();
    const end = file.getEndPos() catch 0;
    if (end > 256 * 1024) file.setEndPos(0) catch {} else file.seekTo(end) catch {};
    var buf: [512]u8 = undefined;
    const stamp = std.fmt.bufPrint(&buf, "{d} ", .{std.time.timestamp()}) catch return;
    const rest = std.fmt.bufPrint(buf[stamp.len..], fmt ++ "\n", args) catch return;
    file.writeAll(buf[0 .. stamp.len + rest.len]) catch {};
}
