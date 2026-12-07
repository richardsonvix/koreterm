//! A Remote Desktop session inside a pane. A profile whose command line is
//! `mstsc.exe /v:<server>[:<port>]` (what the Terminals import writes for an
//! RDP connection) does not start mstsc.exe: its pane runs a placeholder
//! shell, and the Remote Desktop ActiveX control (`mstscax.dll`, hosted by
//! the system `atl.dll`'s `AtlAxWin` window class) covers the pane as its
//! child window. Tabs, splits, undo, close confirmation and session restore
//! keep working, because the pane is still a terminal pane underneath.
//!
//! When the session ends (the remote side logs off, the connection fails or
//! drops), the control goes and the placeholder shell shows, saying so.
//!
//! Since 2026-12-07 the control runs in a process of its own per session
//! (`rdp_remote.zig`): `Pane` is the proxy the tabs hold, `Local` the
//! control the host process runs.
//!
//! The password comes from the Windows Credential Manager
//! (`profile_credentials.zig`) and is handed to the control through
//! `IMsTscNonScriptable::put_ClearTextPassword`. Nothing here logs a server,
//! a user name, a password or a command.
//!
//! The tab menu's "Run Command on Remote Desktop..." types into the session
//! through `IMsRdpClientNonScriptable::SendKeys` (`Pane.typeRunLine`,
//! `Pane.openTaskManager`): scan codes, so a line goes through the clipboard
//! (redirected into the session) and is pasted, which no keyboard layout on
//! the server can change.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const win32_types = @import("../win32_types.zig");
const rdp_transfer = @import("rdp_transfer.zig");
const terminals_import = @import("terminals_import.zig");
const profile_credentials = @import("profile_credentials.zig");
const clipboard_write = @import("clipboard_write.zig");
const xdg = @import("../../os/xdg.zig");

const BOOL = win32_types.BOOL;
const GUID = win32_types.GUID;
const HINSTANCE = win32_types.HINSTANCE;
const HRESULT = win32_types.HRESULT;
const HWND = win32_types.HWND;
const LPCWSTR = win32_types.LPCWSTR;
const RECT = win32_types.RECT;
const UINT = win32_types.UINT;

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const log = std.log.scoped(.win32_rdp);

/// What the pane connects to: a profile's `mstsc.exe /v:` command line, read
/// back (`terminals_import.parseCommand`).
pub const Target = terminals_import.Connection;

/// The RDP target of a launch's command line, or null when it is not an
/// `mstsc.exe /v:` one.
pub fn targetOf(command_line: []const u8) ?Target {
    const conn = terminals_import.parseCommand(command_line) orelse return null;
    if (conn.protocol != .rdp) return null;
    return conn;
}

/// What an RDP pane runs instead of mstsc.exe: a shell that says what to do
/// once the session is over and then waits, reading no keys (`timeout
/// /nobreak`), so what is typed while koreterm has the keyboard goes nowhere.
pub const placeholder_argv = [_][:0]const u8{
    "cmd.exe",
    "/d",
    "/q",
    "/c",
    "echo Remote Desktop session. When it ends, right-click this tab and pick Reconnect, or close it with Ctrl+Shift+W.& timeout /t -1 /nobreak >nul",
};

// --- COM ----------------------------------------------------------------

const IUnknownVtbl = extern struct {
    QueryInterface: *const fn (*IUnknown, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IUnknown) callconv(.winapi) u32,
    Release: *const fn (*IUnknown) callconv(.winapi) u32,
};
const IUnknown = extern struct { vtbl: *const IUnknownVtbl };

const DISPPARAMS = extern struct {
    rgvarg: ?[*]VARIANT = null,
    rgdispidNamedArgs: ?[*]i32 = null,
    cArgs: u32 = 0,
    cNamedArgs: u32 = 0,
};

const IDispatchVtbl = extern struct {
    QueryInterface: *const fn (*IDispatch, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*IDispatch) callconv(.winapi) u32,
    Release: *const fn (*IDispatch) callconv(.winapi) u32,
    GetTypeInfoCount: *const anyopaque,
    GetTypeInfo: *const anyopaque,
    GetIDsOfNames: *const fn (*IDispatch, *const GUID, [*]const [*:0]const u16, u32, u32, [*]i32) callconv(.winapi) HRESULT,
    Invoke: *const fn (*IDispatch, i32, *const GUID, u32, u16, *DISPPARAMS, ?*VARIANT, ?*anyopaque, ?*u32) callconv(.winapi) HRESULT,
};
const IDispatch = extern struct { vtbl: *const IDispatchVtbl };

/// IMsTscNonScriptable: IUnknown, then put_ClearTextPassword first.
const INonScriptableVtbl = extern struct {
    QueryInterface: *const anyopaque,
    AddRef: *const anyopaque,
    Release: *const fn (*INonScriptable) callconv(.winapi) u32,
    put_ClearTextPassword: *const fn (*INonScriptable, ?[*:0]const u16) callconv(.winapi) HRESULT,
};
const INonScriptable = extern struct { vtbl: *const INonScriptableVtbl };

/// IMsRdpClientNonScriptable (mstsax.idl): IMsTscNonScriptable's ten
/// methods, then NotifyRedirectDeviceChange and SendKeys. Only Release and
/// SendKeys are called; the slots before SendKeys are pinned by a test.
const IClientNonScriptableVtbl = extern struct {
    QueryInterface: *const anyopaque,
    AddRef: *const anyopaque,
    Release: *const fn (*IClientNonScriptable) callconv(.winapi) u32,
    put_ClearTextPassword: *const anyopaque,
    put_PortablePassword: *const anyopaque,
    get_PortablePassword: *const anyopaque,
    put_PortableSalt: *const anyopaque,
    get_PortableSalt: *const anyopaque,
    put_BinaryPassword: *const anyopaque,
    get_BinaryPassword: *const anyopaque,
    put_BinarySalt: *const anyopaque,
    get_BinarySalt: *const anyopaque,
    ResetPassword: *const anyopaque,
    NotifyRedirectDeviceChange: *const anyopaque,
    /// `numKeys`, then a VARIANT_BOOL per key (-1: released) and its key
    /// data (the scan code; 0x100 marks an extended key).
    SendKeys: *const fn (*IClientNonScriptable, i32, [*]const i16, [*]const i32) callconv(.winapi) HRESULT,
};
const IClientNonScriptable = extern struct { vtbl: *const IClientNonScriptableVtbl };

/// One key of a `SendKeys` batch.
const Key = struct {
    code: i32,
    up: bool,
};

fn press(code: i32) [2]Key {
    return .{ .{ .code = code, .up = false }, .{ .code = code, .up = true } };
}

// Set 1 scan codes; 0x100 marks an extended key (the left Windows key is
// E0 5B). Unmeasured against a server: the extended flag's encoding is the
// one the control's key data is documented to follow for WM_KEYDOWN's lParam.
const sc_win: i32 = 0x15B;
const sc_ctrl: i32 = 0x1D;
const sc_shift: i32 = 0x2A;
const sc_esc: i32 = 0x01;
const sc_r: i32 = 0x13;
const sc_v: i32 = 0x2F;
const sc_enter: i32 = 0x1C;

/// Win+R: the Run box.
const keys_run_box = [_]Key{ .{ .code = sc_win, .up = false }, .{ .code = sc_r, .up = false }, .{ .code = sc_r, .up = true }, .{ .code = sc_win, .up = true } };
/// Ctrl+V: what the clipboard holds, pasted.
const keys_paste = [_]Key{ .{ .code = sc_ctrl, .up = false }, .{ .code = sc_v, .up = false }, .{ .code = sc_v, .up = true }, .{ .code = sc_ctrl, .up = true } };
const keys_enter = press(sc_enter);
/// Ctrl+Shift+Esc: Task Manager, which opens without Explorer.
const keys_task_manager = [_]Key{
    .{ .code = sc_ctrl, .up = false }, .{ .code = sc_shift, .up = false }, .{ .code = sc_esc, .up = false },
    .{ .code = sc_esc, .up = true },   .{ .code = sc_shift, .up = true },  .{ .code = sc_ctrl, .up = true },
};

/// oaidl.h's VARIANT: 16 bytes on 32-bit targets, 24 on 64-bit ones.
const VARIANT = extern struct {
    vt: u16 = 0,
    r1: u16 = 0,
    r2: u16 = 0,
    r3: u16 = 0,
    data: extern union {
        lVal: i32,
        iVal: i16,
        boolVal: i16,
        bstrVal: ?[*:0]u16,
        pdispVal: ?*IDispatch,
        record: [2]usize,
    } = .{ .record = .{ 0, 0 } },
};

const VT_EMPTY: u16 = 0;
const VT_I2: u16 = 2;
const VT_I4: u16 = 3;
const VT_BSTR: u16 = 8;
const VT_DISPATCH: u16 = 9;
const VT_BOOL: u16 = 11;
const DISPATCH_METHOD: u16 = 1;
const DISPATCH_PROPERTYGET: u16 = 2;
const DISPATCH_PROPERTYPUT: u16 = 4;
const DISPID_PROPERTYPUT: i32 = -3;
const LOCALE_USER_DEFAULT: u32 = 0x0400;

const IID_NULL: GUID = std.mem.zeroes(GUID);
const IID_IDispatch: GUID = .{ .Data1 = 0x00020400, .Data2 = 0, .Data3 = 0, .Data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };
const IID_IMsTscNonScriptable: GUID = .{ .Data1 = 0xC1E6743A, .Data2 = 0x41C1, .Data3 = 0x4A74, .Data4 = .{ 0x83, 0x2A, 0x0D, 0xD0, 0x6C, 0x1C, 0x7A, 0x0E } };
const IID_IMsRdpClientNonScriptable: GUID = .{ .Data1 = 0x2F079C4C, .Data2 = 0x87B2, .Data3 = 0x4AFD, .Data4 = .{ 0x97, 0xAB, 0x20, 0xCD, 0xB4, 0x30, 0x38, 0xAE } };
const IID_IMsRdpClientNonScriptable3: GUID = .{ .Data1 = 0xB3378D90, .Data2 = 0x0728, .Data3 = 0x45C7, .Data4 = .{ 0x8E, 0xD7, 0xB6, 0x15, 0x9F, 0xB9, 0x22, 0x19 } };

/// Method `index` of a COM object's vtable, as `F`.
fn slot(comptime F: type, obj: *anyopaque, index: usize) F {
    const vtbl: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
    return @ptrCast(vtbl.*[index]);
}

fn releaseCom(obj: *anyopaque) void {
    _ = slot(*const fn (*anyopaque) callconv(.winapi) u32, obj, 2)(obj);
}

/// Redirect drive `letter` alone through the control's DriveCollection
/// (see `Pane.shareTransfer` for the slots). False when the drive is not
/// listed or the control refuses.
fn redirectDrive(unknown: *IUnknown, letter: u8) bool {
    const Hr1 = *const fn (*anyopaque, i16) callconv(.winapi) HRESULT;
    const GetPtr = *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT;
    var raw: ?*anyopaque = null;
    if (!succeeded(unknown.vtbl.QueryInterface(unknown, &IID_IMsRdpClientNonScriptable3, &raw)) or raw == null) return false;
    const ns = raw.?;
    defer releaseCom(ns);
    // No "this remote computer can use your drives" prompt: the person chose
    // the folder in the connection's window.
    _ = slot(Hr1, ns, 17)(ns, 0);
    var coll_raw: ?*anyopaque = null;
    if (!succeeded(slot(GetPtr, ns, 30)(ns, &coll_raw)) or coll_raw == null) return false;
    const coll = coll_raw.?;
    defer releaseCom(coll);
    _ = slot(Hr1, coll, 3)(coll, 0);
    var count: u32 = 0;
    if (!succeeded(slot(*const fn (*anyopaque, *u32) callconv(.winapi) HRESULT, coll, 5)(coll, &count))) return false;
    var shared = false;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var drive_raw: ?*anyopaque = null;
        if (!succeeded(slot(*const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT, coll, 4)(coll, i, &drive_raw)) or drive_raw == null) continue;
        const drive = drive_raw.?;
        defer releaseCom(drive);
        var name: ?[*:0]u16 = null;
        if (!succeeded(slot(*const fn (*anyopaque, *?[*:0]u16) callconv(.winapi) HRESULT, drive, 3)(drive, &name))) continue;
        defer SysFreeString(name);
        const ours = if (name) |text| namesDrive(std.mem.span(text), letter) else false;
        _ = slot(Hr1, drive, 4)(drive, if (ours) -1 else 0);
        if (ours) shared = true;
    }
    return shared;
}

/// Whether a DriveCollection name (`T:`, or `Label (T:)`) is drive `letter`.
fn namesDrive(name: []const u16, letter: u8) bool {
    var i: usize = 0;
    while (i + 1 < name.len) : (i += 1) {
        if (name[i + 1] != ':') continue;
        const at = name[i];
        if (at != letter and at != std.ascii.toLower(letter)) continue;
        // Not the tail of a longer word: `T:` alone, or after `(` or a space.
        if (i == 0 or name[i - 1] == '(' or name[i - 1] == ' ') return true;
    }
    return false;
}

/// The newest Remote Desktop clients first (`MsTscAx.MsTscAx.<n>`, the
/// not-safe-for-scripting classes, which take a password); the
/// version-independent ProgID last.
const control_names = [_][:0]const u16{
    L("MsTscAx.MsTscAx.13"),
    L("MsTscAx.MsTscAx.12"),
    L("MsTscAx.MsTscAx.11"),
    L("MsTscAx.MsTscAx.10"),
    L("MsTscAx.MsTscAx"),
};

extern "oleaut32" fn SysAllocString(text: ?[*:0]const u16) callconv(.winapi) ?[*:0]u16;
extern "oleaut32" fn SysFreeString(text: ?[*:0]u16) callconv(.winapi) void;
extern "oleaut32" fn VariantClear(v: *VARIANT) callconv(.winapi) HRESULT;
extern "kernel32" fn LoadLibraryW(name: LPCWSTR) callconv(.winapi) ?HINSTANCE;
extern "kernel32" fn GetProcAddress(module: HINSTANCE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn GetModuleHandleW(name: ?LPCWSTR) callconv(.winapi) ?HINSTANCE;
extern "user32" fn CreateWindowExW(ex: u32, class: LPCWSTR, name: LPCWSTR, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?*anyopaque, inst: ?HINSTANCE, param: ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DestroyWindow(hwnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn MoveWindow(hwnd: HWND, x: i32, y: i32, w: i32, h: i32, repaint: BOOL) callconv(.winapi) BOOL;
extern "user32" fn SetFocus(hwnd: HWND) callconv(.winapi) ?HWND;
extern "user32" fn SetTimer(hwnd: ?HWND, id: usize, ms: u32, proc: ?*const fn (?HWND, UINT, usize, u32) callconv(.winapi) void) callconv(.winapi) usize;
extern "user32" fn KillTimer(hwnd: ?HWND, id: usize) callconv(.winapi) BOOL;
extern "user32" fn SetPropW(hwnd: HWND, name: LPCWSTR, data: ?*anyopaque) callconv(.winapi) BOOL;
extern "user32" fn GetPropW(hwnd: HWND, name: LPCWSTR) callconv(.winapi) ?*anyopaque;
extern "user32" fn RemovePropW(hwnd: HWND, name: LPCWSTR) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetWindowLongPtrW(hwnd: HWND, index: i32) callconv(.winapi) isize;
extern "user32" fn SetParent(child: HWND, parent: HWND) callconv(.winapi) ?HWND;
extern "user32" fn EnableWindow(hwnd: HWND, enable: BOOL) callconv(.winapi) BOOL;
extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
extern "user32" fn IsChild(parent: HWND, hwnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) callconv(.winapi) isize;

extern "ole32" fn CLSIDFromProgID(progid: [*:0]const u16, clsid: *GUID) callconv(.winapi) HRESULT;
extern "ole32" fn StringFromGUID2(guid: *const GUID, buf: [*]u16, len: i32) callconv(.winapi) i32;
extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, context: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;

const IID_IUnknown: GUID = .{ .Data1 = 0, .Data2 = 0, .Data3 = 0, .Data4 = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 } };

/// Whether `unk` is the Remote Desktop control: only it answers
/// `IMsTscNonScriptable`.
fn isRemoteDesktop(unk: *IUnknown) bool {
    var raw: ?*anyopaque = null;
    if (!succeeded(unk.vtbl.QueryInterface(unk, &IID_IMsTscNonScriptable, &raw)) or raw == null) return false;
    const ns: *INonScriptable = @ptrCast(@alignCast(raw.?));
    _ = ns.vtbl.Release(ns);
    return true;
}

/// `progid`'s CLSID as `{...}` text in `buf`, when this machine serves that
/// class as the Remote Desktop control; null otherwise.
fn servedClass(progid: [:0]const u16, buf: *[40]u16) ?[:0]const u16 {
    var clsid: GUID = undefined;
    if (!succeeded(CLSIDFromProgID(progid.ptr, &clsid))) return null;
    const CLSCTX_INPROC_SERVER: u32 = 0x1;
    var raw: ?*anyopaque = null;
    if (!succeeded(CoCreateInstance(&clsid, null, CLSCTX_INPROC_SERVER, &IID_IUnknown, &raw)) or raw == null) return null;
    const unk: *IUnknown = @ptrCast(@alignCast(raw.?));
    defer _ = unk.vtbl.Release(unk);
    if (!isRemoteDesktop(unk)) return null;
    const len = StringFromGUID2(&clsid, buf, buf.len);
    if (len <= 1) return null;
    const end: usize = @intCast(len - 1);
    return buf[0..end :0];
}

const AtlAxWinInitFn = *const fn () callconv(.winapi) BOOL;
const AtlAxGetControlFn = *const fn (HWND, *?*IUnknown) callconv(.winapi) HRESULT;

const Atl = struct { get_control: AtlAxGetControlFn };
var atl: ?Atl = null;

fn loadAtl() ?Atl {
    if (atl) |loaded| return loaded;
    const module = LoadLibraryW(L("atl.dll")) orelse return null;
    const init: AtlAxWinInitFn = @ptrCast(GetProcAddress(module, "AtlAxWinInit") orelse return null);
    const get_control: AtlAxGetControlFn = @ptrCast(GetProcAddress(module, "AtlAxGetControl") orelse return null);
    if (init() == 0) return null;
    atl = .{ .get_control = get_control };
    return atl;
}

fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

// --- What the UI thread is doing in the control ------------------------
//
// The control runs on koreterm's UI thread, so a call into it that waits
// on its server freezes every window. The hang watch (`hang_watch.zig`)
// reads, from its own thread, which call is in flight and since when.

var in_flight_name = std.atomic.Value(usize).init(0);
var in_flight_since = std.atomic.Value(u64).init(0);
var live_panes = std.atomic.Value(u32).init(0);

/// A call into the control the UI thread has not come back from.
pub const InFlight = struct {
    name: [*:0]const u16,
    /// `GetTickCount64` when it started.
    since_ms: u64,

    /// The member's name in `buf` (names are ASCII).
    pub fn nameUtf8(self: InFlight, buf: []u8) []const u8 {
        var i: usize = 0;
        while (i < buf.len and self.name[i] != 0) : (i += 1) buf[i] = if (self.name[i] < 0x80) @intCast(self.name[i]) else '?';
        return buf[0..i];
    }
};

pub fn inFlight() ?InFlight {
    const name = in_flight_name.load(.acquire);
    if (name == 0) return null;
    return .{ .name = @ptrFromInt(name), .since_ms = in_flight_since.load(.acquire) };
}

/// Remote Desktop panes alive in this process.
pub fn liveCount() u32 {
    return live_panes.load(.acquire);
}

/// Mark `name` (a string literal, so its pointer outlives the call) as in
/// flight; `endCall` clears it. Nested calls keep the outer one's mark.
fn beginCall(name: [*:0]const u16) bool {
    if (in_flight_name.load(.acquire) != 0) return false;
    in_flight_since.store(GetTickCount64(), .release);
    in_flight_name.store(@intFromPtr(name), .release);
    return true;
}

fn endCall(began: bool) void {
    if (began) in_flight_name.store(0, .release);
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

/// Invoke `id` on `disp`, marked in flight as `name` for the hang watch.
fn invoke(disp: *IDispatch, name: [*:0]const u16, id: i32, flags: u16, params: *DISPPARAMS, result: ?*VARIANT) HRESULT {
    const began = beginCall(name);
    defer endCall(began);
    return disp.vtbl.Invoke(disp, id, &IID_NULL, LOCALE_USER_DEFAULT, flags, params, result, null, null);
}

fn dispid(disp: *IDispatch, name: [*:0]const u16) ?i32 {
    var names = [_][*:0]const u16{name};
    var id: [1]i32 = .{0};
    if (!succeeded(disp.vtbl.GetIDsOfNames(disp, &IID_NULL, &names, 1, LOCALE_USER_DEFAULT, &id))) return null;
    return id[0];
}

fn put(disp: *IDispatch, name: [*:0]const u16, value: *VARIANT) bool {
    const id = dispid(disp, name) orelse return false;
    var named = [_]i32{DISPID_PROPERTYPUT};
    var params: DISPPARAMS = .{ .rgvarg = @ptrCast(value), .rgdispidNamedArgs = &named, .cArgs = 1, .cNamedArgs = 1 };
    return succeeded(invoke(disp, name, id, DISPATCH_PROPERTYPUT, &params, null));
}

fn putI4(disp: *IDispatch, name: [*:0]const u16, value: i32) bool {
    var v: VARIANT = .{ .vt = VT_I4, .data = .{ .lVal = value } };
    return put(disp, name, &v);
}

fn putBool(disp: *IDispatch, name: [*:0]const u16, value: bool) bool {
    var v: VARIANT = .{ .vt = VT_BOOL, .data = .{ .boolVal = if (value) -1 else 0 } };
    return put(disp, name, &v);
}

fn putText(disp: *IDispatch, name: [*:0]const u16, alloc: Allocator, text: []const u8) bool {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, text) catch return false;
    defer alloc.free(wide);
    const bstr = SysAllocString(wide.ptr) orelse return false;
    var v: VARIANT = .{ .vt = VT_BSTR, .data = .{ .bstrVal = bstr } };
    defer _ = VariantClear(&v);
    return put(disp, name, &v);
}

fn get(disp: *IDispatch, name: [*:0]const u16) ?VARIANT {
    const id = dispid(disp, name) orelse return null;
    var params: DISPPARAMS = .{};
    var result: VARIANT = .{};
    if (!succeeded(invoke(disp, name, id, DISPATCH_PROPERTYGET, &params, &result))) return null;
    return result;
}

fn getDispatch(disp: *IDispatch, name: [*:0]const u16) ?*IDispatch {
    var v = get(disp, name) orelse return null;
    if (v.vt != VT_DISPATCH) {
        _ = VariantClear(&v);
        return null;
    }
    return v.data.pdispVal; // the reference is the caller's now
}

/// Call the method `name` with the 32-bit integer arguments `args`, in the
/// order the method declares them (`DISPPARAMS` takes them last first).
fn callI4s(disp: *IDispatch, name: [*:0]const u16, comptime n: usize, args: [n]i32) bool {
    const id = dispid(disp, name) orelse return false;
    var values: [n]VARIANT = undefined;
    for (args, 0..) |arg, i| values[n - 1 - i] = .{ .vt = VT_I4, .data = .{ .lVal = arg } };
    var params: DISPPARAMS = .{ .rgvarg = &values, .cArgs = n };
    return succeeded(invoke(disp, name, id, DISPATCH_METHOD, &params, null));
}

fn call(disp: *IDispatch, name: [*:0]const u16) bool {
    const id = dispid(disp, name) orelse return false;
    var params: DISPPARAMS = .{};
    return succeeded(invoke(disp, name, id, DISPATCH_METHOD, &params, null));
}

// --- The pane -----------------------------------------------------------

/// How the remote desktop fits the pane (`rdp-scaling`).
pub const Scaling = enum { proportional, fill };

/// Where the control goes in a `width` x `height` pane showing a
/// `desk_w` x `desk_h` desktop: the whole pane (`fill`), or the largest
/// rectangle of the desktop's proportions, centred (`proportional`).
pub fn fitRect(scaling: Scaling, width: i32, height: i32, desk_w: i32, desk_h: i32) RECT {
    const w = @max(1, width);
    const h = @max(1, height);
    if (scaling == .fill or desk_w <= 0 or desk_h <= 0) return .{ .left = 0, .top = 0, .right = w, .bottom = h };
    // Compare w/h with desk_w/desk_h without rounding.
    const wide = @as(i64, w) * desk_h > @as(i64, h) * desk_w;
    const fit_w: i32 = if (wide) @intCast(@divTrunc(@as(i64, h) * desk_w, desk_h)) else w;
    const fit_h: i32 = if (wide) h else @intCast(@divTrunc(@as(i64, w) * desk_h, desk_w));
    const x = @divTrunc(w - fit_w, 2);
    const y = @divTrunc(h - fit_h, 2);
    return .{ .left = x, .top = y, .right = x + @max(1, fit_w), .bottom = y + @max(1, fit_h) };
}

/// The `PerformanceFlags` (TS_PERF_*) of an `rdp-experience`: what the
/// server leaves out of the desktop it sends.
pub fn performanceFlags(experience: terminals_import.Experience) i32 {
    const disable_wallpaper: i32 = 0x1;
    const disable_full_window_drag: i32 = 0x2;
    const disable_menu_animations: i32 = 0x4;
    const disable_theming: i32 = 0x8;
    const disable_cursor_shadow: i32 = 0x20;
    const enable_font_smoothing: i32 = 0x80;
    const enable_desktop_composition: i32 = 0x100;
    return switch (experience) {
        .fast => disable_wallpaper | disable_full_window_drag | disable_menu_animations | disable_theming | disable_cursor_shadow,
        .balanced => disable_wallpaper | disable_full_window_drag | disable_menu_animations | enable_font_smoothing,
        .rich => enable_font_smoothing | enable_desktop_composition,
    };
}

/// What the pane tells its surface.
pub const Events = struct {
    ctx: *anyopaque,
    /// The session is over and the control has gone.
    ended: *const fn (ctx: *anyopaque) void,
    /// Ctrl+Alt+Home: the keyboard goes back to koreterm.
    released: *const fn (ctx: *anyopaque) void,
    /// The session connected: the pane may say how to leave it.
    connected: *const fn (ctx: *anyopaque) void,
    /// A line typed into the remote Run box (`Pane.typeRunLine`) is done.
    sent: *const fn (ctx: *anyopaque, outcome: Sent) void,
    /// The session dropped and the server's port does not answer: the pane
    /// waits for the network before it signs in again.
    waiting: ?*const fn (ctx: *anyopaque) void = null,
    /// A pane that keeps reconnecting (`Options.persistent_reconnect`)
    /// spent a burst of sign-ins: the next one is `minutes` away.
    paused: ?*const fn (ctx: *anyopaque, minutes: u32) void = null,
    /// The session's host stopped answering and was ended
    /// (`rdp_remote.zig`): as `ended`, the pane is gone. Null: `ended`.
    hung: ?*const fn (ctx: *anyopaque) void = null,
};

/// What `Pane.typeRunLine` came to. Keys reaching the session are all that
/// can be known: koreterm does not see the remote screen.
pub const Sent = enum {
    /// Win+R, the paste and Enter all went into the session.
    run_line,
    /// The control refused a batch, or the session went meanwhile.
    failed,
};

pub const SendError = error{
    /// The session is not connected (connecting, or gone).
    NotConnected,
    /// A line is still being typed.
    Busy,
    /// The clipboard would not take the line.
    ClipboardUnavailable,
    /// The control refused the keys.
    KeysRefused,
    OutOfMemory,
};

/// What PowerShell remoting signs in with: the pane's server and login,
/// borrowed from the pane (copy them before anything can end the session).
pub const Remoting = struct {
    server: []const u8,
    user: []const u8,
    password: ?[]const u8,
    /// The profile the connection is, when it is one: its administrator
    /// login (`profile_credentials.adminId`) is kept under it.
    profile_id: ?[]const u8 = null,
    /// The Remote Desktop port, which Prepare server finds this PC's
    /// address by on the server.
    port: u16 = 3389,
};

/// What the pane signs in with.
pub const Login = struct {
    /// The profile the credentials are kept for (`profile_credentials`),
    /// when the pane's command line is one profile's.
    profile_id: ?[]const u8 = null,
    user: []const u8 = "",
    /// Null when none is kept: the pane asks first.
    password: ?[]const u8 = null,
    /// The connection's transfer folder on this PC (`rdp_transfer.folder`),
    /// shared with the session as a drive; null for none.
    transfer_dir: ?[]const u8 = null,
};

pub const Options = struct {
    /// Bits per pixel the server is asked for (15, 16, 24 or 32).
    colors: i32 = 32,
    /// The server compresses what it sends.
    compression: bool = true,
    experience: terminals_import.Experience = .balanced,
    scaling: Scaling = .proportional,
    /// Connect to a server whose identity cannot be checked without asking
    /// (`rdp-trust-certificates`).
    trust_certificates: bool = false,
    /// The remote computer's sound plays here. Off in a group's grid
    /// (`rdp_group.zig`), where it is only watched.
    audio: bool = true,
    /// A session that drops keeps reconnecting: bursts of
    /// `persistent_burst` sign-ins, then longer and longer pauses
    /// (`persistent_pause_minutes`); one sign-in a burst once a whole burst
    /// was refused with the server answering (a changed password). Off:
    /// `max_reconnects`, then the tab says it ended.
    persistent_reconnect: bool = false,

    /// Whether `other` needs the session to connect again to take effect:
    /// what the control reads only when it connects.
    pub fn needsReconnect(self: Options, other: Options) bool {
        return self.colors != other.colors or self.compression != other.compression or
            self.experience != other.experience or self.audio != other.audio;
    }

    /// `self`, but with what only a reconnect could change (`needsReconnect`)
    /// kept as in `current`: options a session can take without being
    /// disconnected.
    pub fn withoutReconnect(self: Options, current: Options) Options {
        var out = self;
        out.colors = current.colors;
        out.compression = current.compression;
        out.experience = current.experience;
        out.audio = current.audio;
        return out;
    }
};

/// Appends one line to `rdp-events.log` in koreterm's state folder
/// (`%LOCALAPPDATA%\koreterm`, or the portable folder's): when a session
/// connected, dropped, ended, took new options or a new display size, and
/// why, so a session that ends unasked can be traced afterwards. Never a
/// server, user or password. The file starts again past 256 KiB. Best
/// effort: a failure is ignored.
fn noteEvent(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return;
    const alloc = std.heap.page_allocator;
    const dir_path = xdg.state(alloc, .{ .subdir = "koreterm" }) catch return;
    defer alloc.free(dir_path);
    std.fs.cwd().makePath(dir_path) catch {};
    var dir = std.fs.cwd().openDir(dir_path, .{}) catch return;
    defer dir.close();
    const file = dir.createFile("rdp-events.log", .{ .truncate = false }) catch return;
    defer file.close();
    const end = file.getEndPos() catch return;
    if (end > 256 * 1024) file.setEndPos(0) catch return;
    file.seekFromEnd(0) catch return;
    var line: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    writer.print("{d} ", .{std.time.timestamp()}) catch return;
    writer.print(fmt ++ "\n", args) catch return;
    file.writeAll(writer.buffered()) catch {};
}

/// Reconnects a dropped session gets before the tab says it ended. Each one
/// signs in again, so a password gone stale costs one failed logon per
/// attempt: kept well under an account lockout threshold.
const max_reconnects: u32 = 2;
/// Polls (seconds) between a drop and each reconnect.
const reconnect_delay_polls: u32 = 15;

/// How long a dropped session waits for its server's port to answer again
/// before the tab says it ended, in polls (seconds): 30 minutes. A wait
/// signs in nowhere, so it costs no logon: only the reconnects do.
const max_offline_polls: u32 = 30 * 60;
/// Polls between two checks of the server's port while it waits.
const probe_every_polls: u32 = 5;

/// One check, on its own thread, of whether the server's port takes a TCP
/// connection: a Windows sign-in is never tried, so a link that is down
/// costs no failed logon. The pane and the thread each hold a reference;
/// the last to let go frees it (the pane may be gone first).
const Probe = struct {
    host: []u8,
    port: u16,
    /// 0 still checking, 1 the port answered, 2 it did not.
    state: std.atomic.Value(u8) = .init(0),
    refs: std.atomic.Value(u8) = .init(2),

    const Result = enum { checking, answered, silent };

    fn start(host: []const u8, port: u16) ?*Probe {
        const alloc = std.heap.page_allocator;
        const probe = alloc.create(Probe) catch return null;
        const copy = alloc.dupe(u8, host) catch {
            alloc.destroy(probe);
            return null;
        };
        probe.* = .{ .host = copy, .port = port };
        const thread = std.Thread.spawn(.{}, run, .{probe}) catch {
            alloc.free(copy);
            alloc.destroy(probe);
            return null;
        };
        thread.detach();
        return probe;
    }

    fn run(self: *Probe) void {
        const answered = if (std.net.tcpConnectToHost(std.heap.page_allocator, self.host, self.port)) |stream| answered: {
            stream.close();
            break :answered true;
        } else |_| false;
        self.state.store(if (answered) 1 else 2, .release);
        self.release();
    }

    fn result(self: *Probe) Result {
        return switch (self.state.load(.acquire)) {
            0 => .checking,
            1 => .answered,
            else => .silent,
        };
    }

    fn release(self: *Probe) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.heap.page_allocator.free(self.host);
        std.heap.page_allocator.destroy(self);
    }
};

/// A keep-reconnecting pane's sign-ins in a row before it pauses
/// (`Options.persistent_reconnect`).
const persistent_burst: u32 = 3;
/// Its pauses after each spent burst, in minutes; the last repeats. At
/// most `persistent_burst` failed logons per pause, so a changed password
/// stays well under a lockout threshold (Windows' default: 10 in 10
/// minutes); after a refused burst, one per pause.
const persistent_pause_minutes = [_]u32{ 5, 15, 30, 60 };
/// Polls before the one automatic retry of a first connection that never
/// came up (`first_retry`).
const first_retry_delay_polls: u32 = 3;
/// Polls (seconds) a Disconnect for new options gets to wind down before
/// the session connects again (`Pane.applyOptions`).
const options_settle_polls: u32 = 3;
/// Polls a connect for new options gets to come up before it is tried again.
const options_wait_polls: u32 = 20;
/// Connects for new options before the session ends as any drop would: each
/// is a sign-in.
const max_options_attempts: u32 = 3;

/// `ExtendedDisconnectReason` values no reconnect can mend: the session was
/// ended on purpose (1 and 2 by this app, 12 the user signed out), taken by
/// another connection (5: reconnecting would take it back), refused for the
/// account (9 insufficient privileges, 10 fresh credentials required), or
/// refused a license (256 to 4095).
fn endsForGood(reason: i32) bool {
    return switch (reason) {
        1, 2, 5, 9, 10, 12 => true,
        256...4095 => true,
        else => false,
    };
}

fn pauseMinutes(pauses: u32) u32 {
    return persistent_pause_minutes[@min(pauses, persistent_pause_minutes.len - 1)];
}

const Drop = enum { wait, reconnect, pause, end };

/// Where a pane stands when the control reports no connection.
const DropState = struct {
    /// The session connected at least once.
    was_connected: bool,
    /// `ExtendedDisconnectReason` (0 nothing known, as for a dropped link;
    /// -1 unread).
    reason: i32,
    /// Sign-ins since the last connection (or the last pause).
    reconnects: u32,
    /// Polls since the drop or the last sign-in.
    idle_polls: u32,
    persistent: bool = false,
    /// Attempts in a row that ended unconnected with the server answering.
    refused: u32 = 0,
    /// The one automatic retry of a first connection was spent.
    first_retry_done: bool = true,
};

/// What the poll does once the control reports no connection.
///
/// A first connection that never came up gets one retry a few seconds
/// later (a server or link still waking up), unless its reason says it
/// cannot work: a wrong password costs two failed logons, as a manual
/// retry would. After that it is not retried.
///
/// A dropped session: by default `max_reconnects` sign-ins for a drop
/// with no reason (a lost link), none for one the server or the person
/// ended. A keep-reconnecting pane (`persistent`) retries any drop but
/// `endsForGood`'s, in bursts (`persistent_burst`, or 1 once a burst was
/// refused) with a `pause` between them.
fn afterDrop(state: DropState) Drop {
    if (!state.was_connected) {
        if (state.first_retry_done or endsForGood(state.reason)) return .end;
        if (state.idle_polls < first_retry_delay_polls) return .wait;
        return .reconnect;
    }
    if (state.persistent) {
        if (endsForGood(state.reason)) return .end;
        const burst: u32 = if (state.refused >= persistent_burst) 1 else persistent_burst;
        if (state.reconnects >= burst) return .pause;
    } else {
        if (state.reason != 0) return .end;
        if (state.reconnects >= max_reconnects) return .end;
    }
    if (state.idle_polls < reconnect_delay_polls) return .wait;
    return .reconnect;
}

/// A session as the tabs and groups hold it: a proxy for the control run
/// in a host process of its own (`rdp_remote.zig`), so a stuck control
/// ends alone instead of freezing koreterm. `Local` is the control itself,
/// which only a host runs.
pub const Pane = @import("rdp_remote.zig").Pane;

/// The Remote Desktop control in this process: what a session's host
/// process runs (`rdp_remote.hostMain`).
pub const Local = struct {
    alloc: Allocator,
    hwnd: HWND,
    control: *IDispatch,
    unknown: *IUnknown,
    events: Events,
    options: Options,
    /// Owned copies of the login, the password zeroed when freed.
    profile_id: ?[]u8 = null,
    /// The transfer folder shared with the session, and the drive letter it
    /// has in this logon session (`rdp_transfer.mapDrive`): on the server it
    /// is `\\tsclient\<letter>`. Null when the connection shares none.
    transfer_dir: ?[]u8 = null,
    transfer_letter: ?u8 = null,
    /// The server, without its port: PowerShell remoting's computer name.
    server: []u8 = &.{},
    /// The port it connects to, for the tab's hint.
    port: u16 = 3389,
    /// Where a line typed into the Run box is (`typeRunLine`): 0 none,
    /// 1 the Run box asked for, 2 the line pasted.
    send_step: u8 = 0,
    /// UTF-16 text for the clipboard once the typed line's Enter has gone
    /// (`typeRunLineThen`).
    clipboard_after: ?[]u16 = null,
    /// The check of the server's port under way while a dropped session
    /// waits for the network (`networkReady`), and the polls it has waited.
    probe: ?*Probe = null,
    offline_polls: u32 = 0,
    /// The wait for the network was said (`Events.waiting`) and logged.
    told_waiting: bool = false,
    user: []u8 = &.{},
    password: ?[]u8 = null,
    started: bool = false,
    /// Timer ticks since `Connect`.
    ticks: u32 = 0,
    /// The control reported a connection (or one under way) at least once.
    seen_connecting: bool = false,
    /// It reported a full connection, and the surface was told.
    told_connected: bool = false,
    /// Polls in a row that found the session dropped, waiting for the
    /// next reconnect.
    idle_polls: u32 = 0,
    /// Reconnects tried since the session was last connected.
    reconnects: u32 = 0,
    /// The remote desktop's resolution: the pane's when it connects, and
    /// again after the pane settles at another size (`resizeTick`).
    desk_w: i32,
    desk_h: i32,
    /// The pane's last size (`resize`), which the session is asked to take.
    pane_w: i32 = 0,
    pane_h: i32 = 0,
    /// Where the pane's area starts in its parent: 0, 0 in a tab, a cell's
    /// corner in a group's grid (`placeIn`).
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    /// The remote desktop's size as a percentage of the pane's: below 100
    /// the server draws fewer pixels and the control scales them up
    /// (`SmartSizing`). A group lowers it under load (`rdp_group.zig`).
    desk_scale_pct: u8 = 100,
    /// The session keeps its desktop's size whatever the pane's (a group's
    /// cell, `keepDesktop`): the control scales it down (`SmartSizing`).
    /// Asking the server for a cell-sized desktop rearranged the windows
    /// open in it.
    keep_desktop: bool = false,
    /// The session is being connected again to take new options
    /// (`applyOptions`): the poll connects it, not ends it.
    options_reconnect: bool = false,
    /// Polls left in which a session connecting again for new options may
    /// still show no connection without ending: the Disconnect before it
    /// winds down late, and its last report (1, ours; 5, replaced by the new
    /// sign-in) is not this connection's end. Measured 2026-11-19: tabs
    /// that left a group ended 4 to 7 s after "disconnect to take new
    /// options" with reason 5 or 1.
    options_wait: u32 = 0,
    /// Connects made for new options since the session was last up; after
    /// `max_options_attempts` it ends as any drop would.
    options_attempts: u32 = 0,
    /// A first connection that never came up was retried once
    /// (`afterDrop`). Set for a pane with no kept password: its retry would
    /// ask again.
    first_retry_done: bool = false,
    /// A sign-in is under way and has not connected yet: it counts as
    /// refused when the session is found unconnected (`refused`).
    attempt_open: bool = false,
    /// Sign-ins in a row that ended unconnected after the server's port
    /// answered: likely a refused login. A keep-reconnecting pane then tries
    /// once a pause.
    refused: u32 = 0,
    /// A keep-reconnecting pane's pause: polls left, and how many pauses
    /// since it last connected (each longer, `pauseMinutes`).
    pause_left: u32 = 0,
    pauses: u32 = 0,

    const prop_name = L("koreterm.rdp_pane");
    const poll_timer: usize = 0x5244; // "RD"
    const start_timer: usize = 0x5253; // "RS"
    const send_timer: usize = 0x5258; // "RX"
    const resize_timer: usize = 0x525A; // "RZ"
    /// How long the pane keeps one size before the session is asked to
    /// take it: a drag between monitors or a live resize sends many.
    const resize_settle_ms: u32 = 400;
    /// The Run box's time to open before the paste, and the paste's to land
    /// (the clipboard reaches the server through its own channel).
    const run_box_wait_ms: u32 = 900;
    const paste_wait_ms: u32 = 500;
    const GWL_STYLE: i32 = -16;

    /// Cover `parent`'s client area (`width` x `height`) with the Remote
    /// Desktop control for `target`. It connects from the message loop
    /// (`start`), after asking for the credentials when none are kept. Null
    /// when the control cannot be made (no atl.dll or no Remote Desktop
    /// client); the pane then shows its placeholder shell.
    pub fn create(alloc: Allocator, parent: HWND, target: Target, login: Login, width: i32, height: i32, options: Options, events: Events) ?*Local {
        const loaded = loadAtl() orelse {
            log.warn("rdp pane: atl.dll could not host the control", .{});
            return null;
        };
        // The terminal's renderer must not paint over the control.
        const WS_CLIPCHILDREN: isize = 0x02000000;
        _ = SetWindowLongPtrW(parent, GWL_STYLE, GetWindowLongPtrW(parent, GWL_STYLE) | WS_CLIPCHILDREN);

        const WS_CHILD: u32 = 0x40000000;
        const WS_VISIBLE: u32 = 0x10000000;
        const WS_CLIPSIBLINGS: u32 = 0x04000000;
        const style = WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | @as(u32, @intCast(WS_CLIPCHILDREN));
        var hwnd: ?HWND = null;
        var unknown: ?*IUnknown = null;
        for (control_names) |name| {
            // A ProgID can be registered while mstscax.dll does not serve its
            // class (`MsTscAx.MsTscAx.13` answers CLASS_E_CLASSNOTAVAILABLE),
            // and AtlAxWin then hosts a web browser for the text instead. So
            // the class is made once here first, and AtlAxWin gets its CLSID.
            var clsid_buf: [40]u16 = undefined;
            const clsid_text = servedClass(name, &clsid_buf) orelse continue;
            const began = beginCall(L("CreateControl"));
            const made_or_null = CreateWindowExW(0, L("AtlAxWin"), clsid_text.ptr, style, 0, 0, @max(1, width), @max(1, height), parent, null, GetModuleHandleW(null), null);
            endCall(began);
            const made = made_or_null orelse continue;
            var unk: ?*IUnknown = null;
            if (succeeded(loaded.get_control(made, &unk)) and unk != null) {
                if (isRemoteDesktop(unk.?)) {
                    hwnd = made;
                    unknown = unk;
                    break;
                }
                _ = unk.?.vtbl.Release(unk.?);
            }
            _ = DestroyWindow(made);
        }
        const window = hwnd orelse {
            log.warn("rdp pane: no Remote Desktop control could be made", .{});
            return null;
        };
        const unk = unknown.?;
        var disp_raw: ?*anyopaque = null;
        if (!succeeded(unk.vtbl.QueryInterface(unk, &IID_IDispatch, &disp_raw)) or disp_raw == null) {
            _ = unk.vtbl.Release(unk);
            _ = DestroyWindow(window);
            return null;
        }
        const disp: *IDispatch = @ptrCast(@alignCast(disp_raw.?));

        const self = alloc.create(Local) catch {
            _ = disp.vtbl.Release(disp);
            _ = unk.vtbl.Release(unk);
            _ = DestroyWindow(window);
            return null;
        };
        const desk_w = std.math.clamp(width, 200, 8192);
        const desk_h = std.math.clamp(height, 200, 8192);
        _ = live_panes.fetchAdd(1, .acq_rel);
        self.* = .{
            .alloc = alloc,
            .hwnd = window,
            .control = disp,
            .unknown = unk,
            .events = events,
            .options = options,
            .desk_w = desk_w,
            .desk_h = desk_h,
        };
        self.profile_id = if (login.profile_id) |id| alloc.dupe(u8, id) catch null else null;
        self.server = alloc.dupe(u8, target.server) catch &.{};
        self.port = target.port;
        self.user = alloc.dupe(u8, login.user) catch &.{};
        self.password = if (login.password) |text| alloc.dupe(u8, text) catch null else null;

        _ = putText(disp, L("Server"), alloc, target.server);
        _ = putI4(disp, L("DesktopWidth"), desk_w);
        _ = putI4(disp, L("DesktopHeight"), desk_h);
        _ = putI4(disp, L("ColorDepth"), options.colors);
        const advanced = getDispatch(disp, L("AdvancedSettings9")) orelse getDispatch(disp, L("AdvancedSettings2"));
        if (advanced) |adv| {
            defer _ = adv.vtbl.Release(adv);
            _ = putI4(adv, L("RDPPort"), target.port);
            _ = putBool(adv, L("SmartSizing"), true);
            _ = putBool(adv, L("EnableCredSspSupport"), true);
            _ = putBool(adv, L("RedirectClipboard"), true);
            _ = putI4(adv, L("Compress"), @intFromBool(options.compression));
            _ = putI4(adv, L("PerformanceFlags"), performanceFlags(options.experience));
            // 0: connect without asking about a server whose identity
            // cannot be checked. 2: warn and let the person decide, as
            // mstsc.exe does.
            _ = putI4(adv, L("AuthenticationLevel"), if (options.trust_certificates) 0 else 2);
            // Keys go to the remote desktop only while it has the focus,
            // so Ctrl+Alt+Home can give them back.
            _ = putI4(adv, L("KeyboardHookMode"), 0);
            // The control sends no keep-alive by default (mstsc.exe does):
            // an idle session, as in a tab in the background, then loses
            // its NAT or firewall state and drops. One a minute keeps it.
            _ = putI4(adv, L("keepAliveInterval"), 60_000);
            // The control's own auto-reconnect stays off: with CredSSP each
            // of its attempts signs in again, and with a password that has
            // gone stale 20 of them locked the account. The pane reconnects
            // itself instead, a few times at most (`afterDrop`).
            _ = putBool(adv, L("EnableAutoReconnect"), false);
            _ = putI4(adv, L("MaxReconnectAttempts"), 0);
            // No client-side idle disconnect.
            _ = putI4(adv, L("MinutesToIdleTimeout"), 0);
        }

        if (login.transfer_dir) |dir| self.shareTransfer(dir);
        self.writeQuality();
        _ = SetPropW(window, prop_name, self);
        // Connect once the tab is made: the credential prompt is modal.
        _ = SetTimer(window, start_timer, 50, &startTick);
        return self;
    }

    /// Share `dir`, and only it, with the session: a drive letter for it
    /// (`rdp_transfer.mapDrive`), then the control redirects that drive
    /// alone (IMsRdpClientNonScriptable3's DriveCollection). Slots read from
    /// mstscax.dll's type library on 2026-11-19: DriveCollection 30,
    /// ShowRedirectionWarningDialog 17; the collection's RescanDrives,
    /// DriveByIndex, DriveCount 3 to 5; a drive's Name 3 and
    /// RedirectionState 4.
    fn shareTransfer(self: *Local, dir: []const u8) void {
        if (getDispatch(self.control, L("AdvancedSettings9")) orelse getDispatch(self.control, L("AdvancedSettings2"))) |adv| {
            defer _ = adv.vtbl.Release(adv);
            // Every other drive stays on this PC.
            _ = putBool(adv, L("RedirectDrives"), false);
        }
        const letter = rdp_transfer.mapDrive(dir) orelse return;
        self.transfer_dir = self.alloc.dupe(u8, dir) catch {
            rdp_transfer.unmapDrive(letter);
            return;
        };
        self.transfer_letter = letter;
        if (!redirectDrive(self.unknown, letter)) log.warn("rdp pane: the transfer drive could not be shared", .{});
    }

    /// The transfer folder and its name on the server, when the
    /// connection shares one.
    pub fn transfer(self: *const Local) ?struct { dir: []const u8, letter: u8 } {
        const dir = self.transfer_dir orelse return null;
        return .{ .dir = dir, .letter = self.transfer_letter orelse return null };
    }

    fn setPassword(self: *Local, text: []const u8) void {
        var raw: ?*anyopaque = null;
        if (!succeeded(self.unknown.vtbl.QueryInterface(self.unknown, &IID_IMsTscNonScriptable, &raw)) or raw == null) return;
        const ns: *INonScriptable = @ptrCast(@alignCast(raw.?));
        defer _ = ns.vtbl.Release(ns);
        const wide = std.unicode.utf8ToUtf16LeAllocZ(self.alloc, text) catch return;
        defer {
            @memset(wide, 0);
            self.alloc.free(wide);
        }
        const bstr = SysAllocString(wide.ptr) orelse return;
        defer {
            @memset(std.mem.span(bstr), 0);
            SysFreeString(bstr);
        }
        _ = ns.vtbl.put_ClearTextPassword(ns, bstr);
    }

    fn startTick(hwnd: ?HWND, _: UINT, _: usize, _: u32) callconv(.winapi) void {
        const window = hwnd orelse return;
        _ = KillTimer(window, start_timer);
        const raw = GetPropW(window, prop_name) orelse return;
        const self: *Local = @ptrCast(@alignCast(raw));
        self.start();
    }

    /// Sign in and connect: with the kept credentials, or with the ones the
    /// person types into Windows' credential prompt, kept when they check
    /// "Remember".
    fn start(self: *Local) void {
        if (self.started) return;
        self.started = true;
        if (self.password == null) self.askCredentials();
        // Without a kept password a retry would ask again.
        if (self.password == null) self.first_retry_done = true;
        self.connect();
        _ = SetTimer(self.hwnd, poll_timer, 1000, &tick);
    }

    /// Hand the control the login and connect.
    fn connect(self: *Local) void {
        if (self.user.len != 0) _ = putText(self.control, L("UserName"), self.alloc, self.user);
        if (self.password) |text| if (text.len != 0) self.setPassword(text);
        if (!call(self.control, L("Connect"))) log.warn("rdp pane: Connect failed", .{});
    }

    fn askCredentials(self: *Local) void {
        const typed = promptCredentials(self.alloc, self.hwnd, self.user) orelse return;
        self.alloc.free(self.user);
        self.user = typed.user;
        self.password = typed.password;
        if (typed.save) if (self.profile_id) |id| {
            profile_credentials.store(id, typed.user, typed.password) catch
                log.warn("rdp pane: the credentials could not be kept", .{});
        };
    }

    /// The pane's new size. The control fits it at once, keeping the
    /// remote desktop's proportions; once the size settles the session is
    /// asked to take it (`resizeTick`), so a pane whose proportions changed
    /// (a move to a monitor of another DPI, a resized window) is covered
    /// again instead of showing bands of the terminal behind it.
    pub fn resize(self: *Local, width: i32, height: i32) void {
        self.placeIn(self.origin_x, self.origin_y, width, height);
    }

    /// The pane's area is `width` x `height` at `x`, `y` in its parent (a
    /// cell of a group's grid). As `resize`, the session follows once the
    /// size settles.
    pub fn placeIn(self: *Local, x: i32, y: i32, width: i32, height: i32) void {
        // A minimized window or a hidden pane reports no area: the session
        // keeps its size (asking for one would shrink it to the 200 x 200
        // floor, a display change the server makes every time).
        if (width <= 0 or height <= 0) return;
        self.origin_x = x;
        self.origin_y = y;
        self.pane_w = width;
        self.pane_h = height;
        self.place();
        if (self.keep_desktop) return;
        const wanted = self.wantedDesktop();
        if (wanted[0] != self.desk_w or wanted[1] != self.desk_h)
            _ = SetTimer(self.hwnd, resize_timer, resize_settle_ms, &resizeTick);
    }

    /// While `on`, the session keeps its desktop's size and the pane only
    /// scales it (`keep_desktop`); off, it follows the pane's size again
    /// from the next `resize` (the tab it moves to gives one).
    pub fn keepDesktop(self: *Local, on: bool) void {
        self.keep_desktop = on;
        if (on) _ = KillTimer(self.hwnd, resize_timer);
    }

    /// The remote desktop's size as a percentage of the pane's
    /// (`desk_scale_pct`); the session follows once the size settles.
    pub fn setDesktopScale(self: *Local, pct: u8) void {
        const clamped = std.math.clamp(pct, 25, 100);
        if (clamped == self.desk_scale_pct) return;
        self.desk_scale_pct = clamped;
        if (self.keep_desktop) return;
        _ = SetTimer(self.hwnd, resize_timer, resize_settle_ms, &resizeTick);
    }

    /// The desktop size the session is asked for: the pane's, scaled.
    fn wantedDesktop(self: *const Local) [2]i32 {
        const pct: i32 = self.desk_scale_pct;
        const w = @divTrunc(self.pane_w * pct, 100);
        const h = @divTrunc(self.pane_h * pct, 100);
        return .{ std.math.clamp(w, 200, 8192), std.math.clamp(h, 200, 8192) };
    }

    fn place(self: *Local) void {
        const rect = fitRect(self.options.scaling, self.pane_w, self.pane_h, self.desk_w, self.desk_h);
        _ = MoveWindow(self.hwnd, self.origin_x + rect.left, self.origin_y + rect.top, rect.right - rect.left, rect.bottom - rect.top, 1);
    }

    fn resizeTick(hwnd: ?HWND, _: UINT, _: usize, _: u32) callconv(.winapi) void {
        const window = hwnd orelse return;
        _ = KillTimer(window, resize_timer);
        const raw = GetPropW(window, prop_name) orelse return;
        const self: *Local = @ptrCast(@alignCast(raw));
        self.fitSession();
    }

    /// Ask a connected session to make its desktop the size the pane wants
    /// (`wantedDesktop`, through
    /// `IMsRdpClient9::UpdateSessionDisplaySettings`, at 100% scale), and
    /// fit the control to it. A server or client without that (before
    /// Windows 8.1 / Server 2012 R2) keeps the old size, fitted as before.
    /// Not connected yet: the next connect takes it.
    fn fitSession(self: *Local) void {
        if (self.keep_desktop) return;
        const wanted = self.wantedDesktop();
        self.askDesktop(wanted[0], wanted[1]);
    }

    /// The remote desktop's size now.
    pub fn desktopSize(self: *const Local) [2]i32 {
        return .{ self.desk_w, self.desk_h };
    }

    /// Ask the session for a `width` x `height` desktop even while it keeps
    /// its size (`keep_desktop`): a group's "Fit all" and its way back.
    /// The control scales it into the pane (`SmartSizing`).
    pub fn setDesktopSize(self: *Local, width: i32, height: i32) void {
        self.askDesktop(std.math.clamp(width, 200, 8192), std.math.clamp(height, 200, 8192));
    }

    fn askDesktop(self: *Local, w: i32, h: i32) void {
        if (w == self.desk_w and h == self.desk_h) return;
        if (!self.isConnected()) {
            if (self.started and !self.options_reconnect) return;
            // Before the connect: it starts at this size.
            self.desk_w = w;
            self.desk_h = h;
            _ = putI4(self.control, L("DesktopWidth"), w);
            _ = putI4(self.control, L("DesktopHeight"), h);
            return self.place();
        }
        // Width, height, physical width and height (mm, 0: unknown),
        // orientation, desktop scale (%), device scale (%).
        noteEvent("pane={x} display {d}x{d} -> {d}x{d}", .{ @intFromPtr(self), self.desk_w, self.desk_h, w, h });
        if (!callI4s(self.control, L("UpdateSessionDisplaySettings"), 7, .{ w, h, 0, 0, 0, 100, 100 })) {
            log.info("rdp pane: the session keeps its size (no UpdateSessionDisplaySettings)", .{});
            return;
        }
        self.desk_w = w;
        self.desk_h = h;
        self.place();
    }

    /// Move the control under `parent` (a group's grid, or a tab's pane),
    /// telling `events` from now on. The session goes on as it was.
    pub fn reparent(self: *Local, parent: HWND, events: Events) void {
        // The parent's own painting must not cover the control.
        const WS_CLIPCHILDREN: isize = 0x02000000;
        _ = SetWindowLongPtrW(parent, GWL_STYLE, GetWindowLongPtrW(parent, GWL_STYLE) | WS_CLIPCHILDREN);
        _ = SetParent(self.hwnd, parent);
        self.events = events;
        self.origin_x = 0;
        self.origin_y = 0;
    }

    /// Whether the mouse and keyboard reach the session. Off, it is only
    /// watched (a group's grid); the control still draws.
    pub fn setInteractive(self: *Local, on: bool) void {
        // Disabling the control does not take the focus from its input
        // child (the session's own window inside it): a watched session
        // that had the focus (the tab it came from, or Interact) kept
        // getting every key typed in koreterm, and a Windows key opened
        // the remote Start menu (reported 2026-11-23, CND03 in a group).
        // The focus goes to the parent (the group's grid) first.
        if (!on) {
            if (GetFocus()) |focused| {
                if (focused == self.hwnd or IsChild(self.hwnd, focused) != 0) {
                    if (GetParent(self.hwnd)) |parent| _ = SetFocus(parent);
                }
            }
        }
        _ = EnableWindow(self.hwnd, @intFromBool(on));
    }

    /// A keep-reconnecting pane waiting out a pause between bursts of
    /// sign-ins (`Options.persistent_reconnect`).
    pub fn isPaused(self: *const Local) bool {
        return self.pause_left != 0;
    }

    /// The tab menu's Reconnect during a pause: the next sign-in now, with
    /// a new burst.
    pub fn reconnectNow(self: *Local) void {
        if (self.pause_left == 0) return;
        self.pause_left = 0;
        self.reconnects = 0;
        self.idle_polls = reconnect_delay_polls;
        noteEvent("pane={x} reconnect asked during a pause", .{@intFromPtr(self)});
    }

    /// Take `options`. What the control reads only when it connects
    /// (`Options.needsReconnect`) makes a connected session connect again,
    /// once, from the poll: one more sign-in with the kept login.
    pub fn applyOptions(self: *Local, options: Options) void {
        const reconnect = self.options.needsReconnect(options);
        self.options = options;
        self.place();
        if (!reconnect) return;
        if (!self.started or !self.isConnected()) {
            // Not connected yet, or dropped: the next connect takes them.
            self.writeQuality();
            return;
        }
        self.options_reconnect = true;
        noteEvent("pane={x} disconnect to take new options", .{@intFromPtr(self)});
        _ = call(self.control, L("Disconnect"));
    }

    /// The options the control reads when it connects.
    fn writeQuality(self: *Local) void {
        _ = putI4(self.control, L("ColorDepth"), self.options.colors);
        if (getDispatch(self.control, L("AdvancedSettings9")) orelse getDispatch(self.control, L("AdvancedSettings2"))) |adv| {
            defer _ = adv.vtbl.Release(adv);
            _ = putI4(adv, L("Compress"), @intFromBool(self.options.compression));
            _ = putI4(adv, L("PerformanceFlags"), performanceFlags(self.options.experience));
            // A bitmap cache on disk: what a watched desktop draws again
            // (the same windows) is not sent again. (The property's name
            // is misspelled in the control.)
            _ = putI4(adv, L("BitmapPeristence"), 1);
        }
        // 0: play the remote sound here; 2: play it nowhere.
        if (getDispatch(self.control, L("SecuredSettings2"))) |secured| {
            defer _ = secured.vtbl.Release(secured);
            _ = putI4(secured, L("AudioRedirectionMode"), if (self.options.audio) 0 else 2);
        }
    }

    pub fn focus(self: *Local) void {
        _ = SetFocus(self.hwnd);
    }

    /// The session is connected (not connecting, not dropped).
    pub fn isConnected(self: *Local) bool {
        return connectedState(self.control) == 1;
    }

    /// The server and login, for PowerShell remoting. Borrowed.
    pub fn remoting(self: *const Local) Remoting {
        return .{ .server = self.server, .user = self.user, .password = self.password, .profile_id = self.profile_id, .port = self.port };
    }

    /// Type `line` into the remote desktop's Run box: the line goes on the
    /// clipboard (which the session shares), then Win+R, and from the
    /// message loop Ctrl+V and Enter (`sendTick`). `Events.sent` says how it
    /// went. The line stays on this PC's clipboard.
    pub fn typeRunLine(self: *Local, line: []const u8) SendError!void {
        return self.typeRunLineThen(line, null);
    }

    /// `typeRunLine`, then, once Enter has gone, `clipboard_after` on the
    /// clipboard (which the session shares): what the line's program reads
    /// from it (Prepare server, `rdp_command_dialog.prepareLine`).
    pub fn typeRunLineThen(self: *Local, line: []const u8, clipboard_after: ?[]const u8) SendError!void {
        if (!self.isConnected()) return error.NotConnected;
        if (self.send_step != 0) return error.Busy;
        if (self.clipboard_after) |text| self.alloc.free(text);
        self.clipboard_after = null;
        if (clipboard_after) |text| self.clipboard_after = std.unicode.utf8ToUtf16LeAlloc(self.alloc, text) catch return error.OutOfMemory;
        const wide = std.unicode.utf8ToUtf16LeAlloc(self.alloc, line) catch return error.OutOfMemory;
        defer self.alloc.free(wide);
        clipboard_write.write(.{}, self.hwnd, &.{clipboard_write.unicodeText(wide)}) catch return error.ClipboardUnavailable;
        self.focus();
        if (!self.sendKeys(&keys_run_box)) return error.KeysRefused;
        self.send_step = 1;
        _ = SetTimer(self.hwnd, send_timer, run_box_wait_ms, &sendTick);
    }

    /// Ctrl+Shift+Esc into the session: Task Manager, which opens even when
    /// Explorer (and with it the Run box) is gone.
    pub fn openTaskManager(self: *Local) SendError!void {
        if (!self.isConnected()) return error.NotConnected;
        if (self.send_step != 0) return error.Busy;
        self.focus();
        if (!self.sendKeys(&keys_task_manager)) return error.KeysRefused;
    }

    /// One batch of keys into the session, as `SendKeys` takes them.
    fn sendKeys(self: *Local, keys: []const Key) bool {
        var up: [8]i16 = undefined;
        var data: [8]i32 = undefined;
        if (keys.len > up.len) return false;
        var raw: ?*anyopaque = null;
        if (!succeeded(self.unknown.vtbl.QueryInterface(self.unknown, &IID_IMsRdpClientNonScriptable, &raw)) or raw == null) return false;
        const ns: *IClientNonScriptable = @ptrCast(@alignCast(raw.?));
        defer _ = ns.vtbl.Release(ns);
        for (keys, 0..) |key, i| {
            up[i] = if (key.up) -1 else 0;
            data[i] = key.code;
        }
        const began = beginCall(L("SendKeys"));
        const hr = ns.vtbl.SendKeys(ns, @intCast(keys.len), &up, &data);
        endCall(began);
        if (!succeeded(hr)) log.warn("rdp pane: SendKeys refused hr=0x{x}", .{@as(u32, @bitCast(hr))});
        return succeeded(hr);
    }

    fn sendTick(hwnd: ?HWND, _: UINT, _: usize, _: u32) callconv(.winapi) void {
        const window = hwnd orelse return;
        const raw = GetPropW(window, prop_name) orelse {
            _ = KillTimer(window, send_timer);
            return;
        };
        const self: *Local = @ptrCast(@alignCast(raw));
        switch (self.send_step) {
            1 => {
                if (!self.isConnected() or !self.sendKeys(&keys_paste)) return self.sendDone(.failed);
                self.send_step = 2;
                // Its next tick, after the paste has landed.
                _ = SetTimer(window, send_timer, paste_wait_ms, &sendTick);
            },
            2 => {
                if (!self.isConnected() or !self.sendKeys(&keys_enter)) return self.sendDone(.failed);
                if (self.clipboard_after) |text| {
                    self.clipboard_after = null;
                    defer self.alloc.free(text);
                    clipboard_write.write(.{}, self.hwnd, &.{clipboard_write.unicodeText(text)}) catch return self.sendDone(.failed);
                }
                self.sendDone(.run_line);
            },
            else => _ = KillTimer(window, send_timer),
        }
    }

    fn sendDone(self: *Local, outcome: Sent) void {
        _ = KillTimer(self.hwnd, send_timer);
        self.send_step = 0;
        self.events.sent(self.events.ctx, outcome);
    }

    /// End the session and the control (the pane goes, or the session ended).
    pub fn destroy(self: *Local) void {
        noteEvent("pane={x} destroyed connected_state={d}", .{ @intFromPtr(self), connectedState(self.control) });
        _ = KillTimer(self.hwnd, poll_timer);
        _ = KillTimer(self.hwnd, start_timer);
        _ = KillTimer(self.hwnd, send_timer);
        _ = KillTimer(self.hwnd, resize_timer);
        if (self.clipboard_after) |text| self.alloc.free(text);
        self.clipboard_after = null;
        // A check still under way frees itself when it ends.
        if (self.probe) |probe| probe.release();
        self.probe = null;
        _ = RemovePropW(self.hwnd, prop_name);
        if (connectedState(self.control) != 0) _ = call(self.control, L("Disconnect"));
        _ = self.control.vtbl.Release(self.control);
        _ = self.unknown.vtbl.Release(self.unknown);
        {
            const began = beginCall(L("DestroyWindow"));
            defer endCall(began);
            _ = DestroyWindow(self.hwnd);
        }
        _ = live_panes.fetchSub(1, .acq_rel);
        if (self.password) |text| {
            @memset(text, 0);
            self.alloc.free(text);
        }
        self.alloc.free(self.user);
        self.alloc.free(self.server);
        if (self.profile_id) |id| self.alloc.free(id);
        if (self.transfer_letter) |letter| rdp_transfer.unmapDrive(letter);
        if (self.transfer_dir) |dir| self.alloc.free(dir);
        self.alloc.destroy(self);
    }

    /// The control's `Connected`: 0 not connected, 1 connected, 2 connecting.
    fn connectedState(disp: *IDispatch) i32 {
        var v = get(disp, L("Connected")) orelse return 0;
        defer _ = VariantClear(&v);
        return switch (v.vt) {
            VT_I2 => v.data.iVal,
            VT_I4 => v.data.lVal,
            else => 0,
        };
    }

    fn tick(hwnd: ?HWND, _: UINT, _: usize, _: u32) callconv(.winapi) void {
        const window = hwnd orelse return;
        const raw = GetPropW(window, prop_name) orelse return;
        const self: *Local = @ptrCast(@alignCast(raw));
        self.ticks +|= 1;
        const state = connectedState(self.control);
        if (state != 0) {
            self.idle_polls = 0;
            self.seen_connecting = true;
            if (state == 1) {
                self.reconnects = 0;
                self.offline_polls = 0;
                self.told_waiting = false;
                self.attempt_open = false;
                self.refused = 0;
                self.pauses = 0;
                self.pause_left = 0;
                self.first_retry_done = true;
                self.options_wait = 0;
                self.options_attempts = 0;
                if (!self.told_connected) {
                    self.told_connected = true;
                    noteEvent("pane={x} connected", .{@intFromPtr(self)});
                    self.events.connected(self.events.ctx);
                    // A size the pane took while it connected.
                    if (self.pane_w != 0) self.fitSession();
                }
            }
            return;
        }
        // Disconnected to take new options (`applyOptions`): connect again
        // with them, at the size the pane wants now.
        if (self.options_reconnect) {
            // Let the Disconnect wind down first: a Connect while it still
            // tears down was ended with the old connection's report.
            if (self.idle_polls < options_settle_polls) {
                self.idle_polls += 1;
                return;
            }
            self.options_reconnect = false;
            self.idle_polls = 0;
            self.options_attempts += 1;
            self.options_wait = options_wait_polls;
            self.writeQuality();
            const wanted = self.wantedDesktop();
            self.desk_w = wanted[0];
            self.desk_h = wanted[1];
            _ = putI4(self.control, L("DesktopWidth"), wanted[0]);
            _ = putI4(self.control, L("DesktopHeight"), wanted[1]);
            self.place();
            log.info("rdp pane: connecting again with new options", .{});
            self.connect();
            return;
        }
        // Connecting again for new options: no report of the old
        // connection ends it. Once the wait is spent it tries again, up to
        // `max_options_attempts` sign-ins, then ends as any drop would.
        if (self.options_wait != 0) {
            self.options_wait -= 1;
            if (self.options_wait != 0) return;
            if (self.options_attempts < max_options_attempts) {
                noteEvent("pane={x} new options: connect attempt={d} did not come up, trying again", .{ @intFromPtr(self), self.options_attempts });
                self.options_reconnect = true;
                self.idle_polls = 0;
                return;
            }
        }
        // Not connected. A bad server name fails before Connect returns, so
        // a session never under way gets a few polls first.
        if (!self.seen_connecting and self.ticks < 5) return;
        // A sign-in that ended without connecting.
        if (self.attempt_open) {
            self.attempt_open = false;
            self.refused +|= 1;
        }
        // A keep-reconnecting pane between bursts.
        if (self.pause_left != 0) {
            self.pause_left -= 1;
            return;
        }
        const reason = disconnectReason(self.control);
        end: {
            switch (afterDrop(.{
                .was_connected = self.told_connected,
                .reason = reason,
                .reconnects = self.reconnects,
                .idle_polls = self.idle_polls,
                .persistent = self.options.persistent_reconnect,
                .refused = self.refused,
                .first_retry_done = self.first_retry_done,
            })) {
                .wait => {
                    self.idle_polls +|= 1;
                    return;
                },
                .pause => {
                    const minutes = pauseMinutes(self.pauses);
                    self.pause_left = minutes * 60;
                    self.pauses +|= 1;
                    self.reconnects = 0;
                    self.idle_polls = 0;
                    log.info("rdp pane: reconnects spent, pausing minutes={d} refused={d}", .{ minutes, self.refused });
                    noteEvent("pane={x} reconnects spent (refused={d}): next try in {d} min", .{ @intFromPtr(self), self.refused, minutes });
                    if (self.events.paused) |paused| paused(self.events.ctx, minutes);
                    return;
                },
                .reconnect => {
                    if (!self.told_connected) {
                        // The one retry of a first connection: no wait for
                        // the network, which the first try just reached.
                        self.first_retry_done = true;
                        self.idle_polls = 0;
                        log.info("rdp pane: first connection failed reason={d}, retrying once", .{reason});
                        noteEvent("pane={x} first connection failed reason={d}, retrying once", .{ @intFromPtr(self), reason });
                        self.connect();
                        return;
                    }
                    switch (self.networkReady()) {
                        // The port does not answer yet: no sign-in is tried.
                        .waiting => return,
                        .gave_up => break :end,
                        .ready => {
                            self.idle_polls = 0;
                            self.reconnects += 1;
                            self.attempt_open = true;
                            log.info("rdp pane: reconnecting attempt={d} reason={d}", .{ self.reconnects, reason });
                            noteEvent("pane={x} dropped reason={d}, reconnect attempt={d}", .{ @intFromPtr(self), reason, self.reconnects });
                            self.connect();
                            return;
                        },
                    }
                },
                .end => break :end,
            }
        }
        log.info("rdp pane: session ended extended_reason={d} reconnects={d}", .{ reason, self.reconnects });
        noteEvent("pane={x} ended reason={d} was_connected={} reconnects={d}", .{ @intFromPtr(self), reason, self.told_connected, self.reconnects });
        const events = self.events;
        self.destroy();
        events.ended(events.ctx);
    }

    /// Before a dropped session signs in again: whether its server's port
    /// answers (`Probe`), checked every `probe_every_polls` on a thread of
    /// its own. A link that is down waits, up to `max_offline_polls`,
    /// without a sign-in, so the reconnects (`max_reconnects`, each a
    /// logon) are spent only on a server that can be reached.
    fn networkReady(self: *Local) enum { ready, waiting, gave_up } {
        if (self.probe) |probe| switch (probe.result()) {
            .checking => {
                self.offline_polls +|= 1;
                return if (self.offline_polls > max_offline_polls and !self.options.persistent_reconnect) .gave_up else .waiting;
            },
            .answered => {
                probe.release();
                self.probe = null;
                if (self.told_waiting) noteEvent("pane={x} server answers again after {d} s", .{ @intFromPtr(self), self.offline_polls });
                self.offline_polls = 0;
                self.told_waiting = false;
                return .ready;
            },
            .silent => {
                probe.release();
                self.probe = null;
                if (!self.told_waiting) {
                    self.told_waiting = true;
                    noteEvent("pane={x} server does not answer: waiting for the network", .{@intFromPtr(self)});
                    if (self.events.waiting) |waiting| waiting(self.events.ctx);
                }
            },
        };
        self.offline_polls +|= 1;
        // A keep-reconnecting pane waits for the network as long as it
        // takes, checking less often after the usual wait.
        const keeps = self.options.persistent_reconnect;
        if (self.offline_polls > max_offline_polls and !keeps) {
            noteEvent("pane={x} gave up waiting for the network", .{@intFromPtr(self)});
            return .gave_up;
        }
        const every: u32 = if (self.offline_polls > max_offline_polls) 30 else probe_every_polls;
        // The first check at once; then one every few polls.
        if (self.offline_polls == 1 or self.offline_polls % every == 0) {
            // No thread for the check: sign in as before, without waiting.
            self.probe = Probe.start(self.server, self.port) orelse return .ready;
        }
        return .waiting;
    }

    /// Why the session ended (`ExtendedDisconnectReason`, 0 when the
    /// control knows nothing more, as for a dropped link), -1 unread.
    fn disconnectReason(disp: *IDispatch) i32 {
        var v = get(disp, L("ExtendedDisconnectReason")) orelse return -1;
        defer _ = VariantClear(&v);
        return switch (v.vt) {
            VT_I2 => v.data.iVal,
            VT_I4 => v.data.lVal,
            else => -1,
        };
    }

    /// The pane whose control holds `hwnd` (the control's own windows are
    /// its descendants), if any.
    fn owning(hwnd: ?HWND) ?*Local {
        var at = hwnd;
        var depth: usize = 0;
        while (at) |window| : (depth += 1) {
            if (depth > 16) return null;
            if (GetPropW(window, prop_name)) |raw| return @ptrCast(@alignCast(raw));
            at = GetParent(window);
        }
        return null;
    }
};

/// Ctrl+Alt+Home pressed in a Remote Desktop pane, as the loop reads it
/// before translation: the keyboard goes back to koreterm (`Events.released`),
/// and the key reaches neither the remote desktop nor a terminal. Returns
/// whether it took the message.
pub fn takeReleaseKey(hwnd: ?HWND, message: UINT, wparam: usize) bool {
    const WM_KEYDOWN: UINT = 0x0100;
    const WM_SYSKEYDOWN: UINT = 0x0104;
    const VK_HOME: usize = 0x24;
    if (message != WM_KEYDOWN and message != WM_SYSKEYDOWN) return false;
    if (wparam != VK_HOME) return false;
    const VK_CONTROL: i32 = 0x11;
    const VK_MENU: i32 = 0x12;
    if (GetKeyState(VK_CONTROL) >= 0 or GetKeyState(VK_MENU) >= 0) return false;
    const pane = Local.owning(hwnd) orelse return false;
    pane.events.released(pane.events.ctx);
    return true;
}

// --- Windows' credential prompt -----------------------------------------

const CREDUI_INFOW = extern struct {
    cbSize: u32,
    hwndParent: ?HWND,
    pszMessageText: ?LPCWSTR,
    pszCaptionText: ?LPCWSTR,
    hbmBanner: ?*anyopaque,
};
const CREDUIWIN_GENERIC: u32 = 0x1;
const CREDUIWIN_CHECKBOX: u32 = 0x2;
const CRED_PACK_GENERIC_CREDENTIALS: u32 = 0x4;

extern "credui" fn CredUIPromptForWindowsCredentialsW(info: *const CREDUI_INFOW, auth_error: u32, package: *u32, in_buf: ?*const anyopaque, in_size: u32, out_buf: *?*anyopaque, out_size: *u32, save: *BOOL, flags: u32) callconv(.winapi) u32;
extern "credui" fn CredPackAuthenticationBufferW(flags: u32, user: LPCWSTR, password: LPCWSTR, buf: ?[*]u8, size: *u32) callconv(.winapi) BOOL;
extern "credui" fn CredUnPackAuthenticationBufferW(flags: u32, buf: *const anyopaque, size: u32, user: ?[*]u16, user_len: *u32, domain: ?[*]u16, domain_len: *u32, password: ?[*]u16, password_len: *u32) callconv(.winapi) BOOL;
extern "ole32" fn CoTaskMemFree(ptr: ?*anyopaque) callconv(.winapi) void;
extern "user32" fn GetParent(hwnd: HWND) callconv(.winapi) ?HWND;
extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;

const Typed = struct { user: []u8, password: []u8, save: bool };

/// Windows' own credential prompt, the user name filled in with `user`,
/// with "Remember my credentials". Null when cancelled.
fn promptCredentials(alloc: Allocator, owner: HWND, user: []const u8) ?Typed {
    var in_buf: ?[]u8 = null;
    defer if (in_buf) |buf| {
        @memset(buf, 0);
        alloc.free(buf);
    };
    if (user.len != 0) pack: {
        const user_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, user) catch break :pack;
        defer alloc.free(user_w);
        var size: u32 = 0;
        _ = CredPackAuthenticationBufferW(CRED_PACK_GENERIC_CREDENTIALS, user_w.ptr, L(""), null, &size);
        if (size == 0) break :pack;
        const buf = alloc.alloc(u8, size) catch break :pack;
        if (CredPackAuthenticationBufferW(CRED_PACK_GENERIC_CREDENTIALS, user_w.ptr, L(""), buf.ptr, &size) == 0) {
            alloc.free(buf);
            break :pack;
        }
        in_buf = buf[0..size];
    }
    const info: CREDUI_INFOW = .{
        .cbSize = @sizeOf(CREDUI_INFOW),
        .hwndParent = owner,
        .pszMessageText = L("Sign in to the remote computer. Check Remember to keep the credentials in the Windows Credential Manager for this profile."),
        .pszCaptionText = L("koreterm Remote Desktop"),
        .hbmBanner = null,
    };
    var package: u32 = 0;
    var out: ?*anyopaque = null;
    var out_size: u32 = 0;
    var save: BOOL = 0;
    const in_ptr: ?*const anyopaque = if (in_buf) |buf| buf.ptr else null;
    const in_len: u32 = if (in_buf) |buf| @intCast(buf.len) else 0;
    if (CredUIPromptForWindowsCredentialsW(&info, 0, &package, in_ptr, in_len, &out, &out_size, &save, CREDUIWIN_GENERIC | CREDUIWIN_CHECKBOX) != 0) return null;
    const out_buf = out orelse return null;
    defer {
        @memset(@as([*]u8, @ptrCast(out_buf))[0..out_size], 0);
        CoTaskMemFree(out_buf);
    }
    var user_w: [514]u16 = undefined;
    var domain_w: [256]u16 = undefined;
    var password_w: [514]u16 = undefined;
    defer @memset(&password_w, 0);
    var user_len: u32 = user_w.len;
    var domain_len: u32 = domain_w.len;
    var password_len: u32 = password_w.len;
    if (CredUnPackAuthenticationBufferW(0, out_buf, out_size, &user_w, &user_len, &domain_w, &domain_len, &password_w, &password_len) == 0) return null;
    // The lengths count the terminating NUL.
    const user_text = std.unicode.utf16LeToUtf8Alloc(alloc, user_w[0..@min(user_len, user_w.len) -| 1]) catch return null;
    const password_text = std.unicode.utf16LeToUtf8Alloc(alloc, password_w[0..@min(password_len, password_w.len) -| 1]) catch {
        alloc.free(user_text);
        return null;
    };
    return .{ .user = user_text, .password = password_text, .save = save != 0 };
}

test "rdp pane: a drop reconnects a few times at most, and a failed first login once" {
    const d = struct {
        fn of(was_connected: bool, reason: i32, reconnects: u32, idle_polls: u32) Drop {
            return afterDrop(.{ .was_connected = was_connected, .reason = reason, .reconnects = reconnects, .idle_polls = idle_polls });
        }
    }.of;
    // Never connected, its one retry spent: the login or the server
    // failed; retrying a wrong password locks the account.
    try std.testing.expectEqual(Drop.end, d(false, 0, 0, 100));
    // Ended by the server or the person.
    try std.testing.expectEqual(Drop.end, d(true, 12, 0, 100));
    try std.testing.expectEqual(Drop.wait, d(true, 0, 0, 0));
    try std.testing.expectEqual(Drop.reconnect, d(true, 0, 0, reconnect_delay_polls));
    try std.testing.expectEqual(Drop.reconnect, d(true, 0, max_reconnects - 1, reconnect_delay_polls));
    try std.testing.expectEqual(Drop.end, d(true, 0, max_reconnects, reconnect_delay_polls));
}

test "rdp pane: a first connection that never came up is retried once" {
    const first: DropState = .{ .was_connected = false, .reason = 0, .reconnects = 0, .idle_polls = 0, .first_retry_done = false };
    try std.testing.expectEqual(Drop.wait, afterDrop(first));
    var later = first;
    later.idle_polls = first_retry_delay_polls;
    try std.testing.expectEqual(Drop.reconnect, afterDrop(later));
    // A reason no retry mends.
    later.reason = 9;
    try std.testing.expectEqual(Drop.end, afterDrop(later));
}

test "rdp pane: keep reconnecting goes in bursts, pauses, and ends only for good reasons" {
    var state: DropState = .{ .was_connected = true, .reason = 0, .reconnects = 0, .idle_polls = reconnect_delay_polls, .persistent = true };
    // A reason the default ends on (a server-side timeout) still retries.
    state.reason = 3;
    try std.testing.expectEqual(Drop.reconnect, afterDrop(state));
    state.reconnects = persistent_burst - 1;
    try std.testing.expectEqual(Drop.reconnect, afterDrop(state));
    state.reconnects = persistent_burst;
    try std.testing.expectEqual(Drop.pause, afterDrop(state));
    // Past the network wait the default gives up on, it does not.
    state.reconnects = 0;
    try std.testing.expectEqual(Drop.reconnect, afterDrop(state));
    // A refused burst (a changed password): one sign-in a pause.
    state.refused = persistent_burst;
    state.reconnects = 1;
    try std.testing.expectEqual(Drop.pause, afterDrop(state));
    // Signed out, taken by another connection, or the account refused.
    for ([_]i32{ 2, 5, 9, 10, 12, 256 }) |reason| {
        state.reason = reason;
        try std.testing.expectEqual(Drop.end, afterDrop(state));
    }
    try std.testing.expectEqual(@as(u32, 5), pauseMinutes(0));
    try std.testing.expectEqual(@as(u32, 60), pauseMinutes(3));
    try std.testing.expectEqual(@as(u32, 60), pauseMinutes(40));
}

test "rdp pane: targetOf takes mstsc /v: command lines only" {
    const t = targetOf("mstsc.exe /v:38.210.212.220:5589").?;
    try std.testing.expectEqualStrings("38.210.212.220", t.server);
    try std.testing.expectEqual(@as(u16, 5589), t.port);
    try std.testing.expectEqual(@as(u16, 3389), targetOf("mstsc /v:srv").?.port);
    try std.testing.expect(targetOf("ssh host") == null);
    try std.testing.expect(targetOf("mstsc.exe") == null);
    try std.testing.expect(targetOf("pwsh.exe") == null);
}

test "rdp pane: fitRect fills, or keeps the desktop's proportions centred" {
    const fill = fitRect(.fill, 1000, 500, 800, 600);
    try std.testing.expectEqual(@as(i32, 1000), fill.right);
    try std.testing.expectEqual(@as(i32, 500), fill.bottom);
    // A wide pane: bars left and right.
    const wide = fitRect(.proportional, 1000, 600, 800, 600);
    try std.testing.expectEqual(@as(i32, 100), wide.left);
    try std.testing.expectEqual(@as(i32, 900), wide.right);
    try std.testing.expectEqual(@as(i32, 0), wide.top);
    // A tall pane: bars above and below.
    const tall = fitRect(.proportional, 800, 1000, 800, 600);
    try std.testing.expectEqual(@as(i32, 0), tall.left);
    try std.testing.expectEqual(@as(i32, 200), tall.top);
    try std.testing.expectEqual(@as(i32, 800), tall.bottom);
}

test "rdp pane: COM structs match the SDK" {
    if (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(VARIANT));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(VARIANT, "data"));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(DISPPARAMS));
}

test "rdp pane: SendKeys is the fifteenth slot of IMsRdpClientNonScriptable" {
    try std.testing.expectEqual(@as(usize, 2 * @sizeOf(usize)), @offsetOf(IClientNonScriptableVtbl, "Release"));
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(usize)), @offsetOf(IClientNonScriptableVtbl, "put_ClearTextPassword"));
    try std.testing.expectEqual(@as(usize, 14 * @sizeOf(usize)), @offsetOf(IClientNonScriptableVtbl, "SendKeys"));
}

test "rdp pane: each key batch releases every key it presses, in reverse" {
    for ([_][]const Key{ &keys_run_box, &keys_paste, &keys_enter, &keys_task_manager }) |batch| {
        try std.testing.expect(batch.len % 2 == 0 and batch.len <= 8);
        const half = batch.len / 2;
        for (batch[0..half], 0..) |key, i| {
            try std.testing.expect(!key.up);
            const release = batch[batch.len - 1 - i];
            try std.testing.expect(release.up);
            try std.testing.expectEqual(key.code, release.code);
        }
    }
}

test "rdp options: withoutReconnect keeps what only a reconnect changes" {
    const current: Options = .{ .colors = 32, .compression = false, .experience = .rich, .audio = true, .scaling = .fill };
    const wanted: Options = .{ .colors = 16, .compression = true, .experience = .fast, .audio = false, .scaling = .proportional };
    const taken = wanted.withoutReconnect(current);
    try std.testing.expect(!current.needsReconnect(taken));
    try std.testing.expectEqual(Scaling.proportional, taken.scaling);
}

test "namesDrive: a drive's name in the collection" {
    const L8 = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(namesDrive(L8("T:"), 'T'));
    try std.testing.expect(namesDrive(L8("Local Disk (T:)"), 'T'));
    try std.testing.expect(namesDrive(L8("t:"), 'T'));
    try std.testing.expect(!namesDrive(L8("Local Disk (C:)"), 'T'));
    try std.testing.expect(!namesDrive(L8("NET:"), 'T'));
}
