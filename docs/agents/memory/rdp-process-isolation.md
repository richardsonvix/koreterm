---
name: rdp-process-isolation
description: Each RDP session runs in its own koreterm.exe host process (rdp_remote.zig) plus a UI-thread hang watch with dumps; built 2026-12-07, unverified on real sessions
metadata:
  node_type: memory
  type: project
  originSessionId: 6243b555-fbd3-4d87-afd6-25c732693d63
  modified: 2026-12-07T12:14:18.161Z
---

On 2026-12-07 the user reported frequent whole-app freezes. They had to end koreterm and lost every tab. They suspected an RDP tab and asked that a stuck part be killable on its own.

Evidence then: one WER `AppHangB1` (2026-11-29, 1.3.154) with no dump. The cause is not proven.

Written and built 2026-12-07 (Debug `zig build` OK; filters `rdp` 111/112, `minidump` 76/77, `facade` 74/75, 1 skipped each; full suite not run; packaged as 1.3.156 update.zip, pushed as dcba8f2ac, not published as a release):
- `src/apprt/win32/hang_watch.zig`: a thread pings the App message window. After 6 s it writes `koreterm-hang-*.dmp` and a line in `hangs.log`. Both go in the crash folder, which is `<portable>\crash` for the user's portable install.
- `src/apprt/win32/rdp_remote.zig`: each session runs in `koreterm.exe --koreterm-rdp-host`. `rdp_pane.Pane` is now a proxy; the old in-process struct is `rdp_pane.Local`. A host that does not answer for 10 s is dumped (`koreterm-rdphost-*.dmp`) and ended. The tab then shows the `Events.hung` notice.
- Log entry: RDP-HOST-01 in `docs/agents/log/app-lifecycle.md`.

**Why:** the mstscax control ran on the single UI thread. Isolating it on a thread would not allow killing it.

**How to apply:**
- The packaged exe takes host mode before start-up (`--koreterm-rdp-host x 1` exits 3).
- Verify on real sessions: focus/input, Ctrl+Alt+Home, group zoom, detach/dock, Run Command, clipboard.
- If the freezes come back, read `hangs.log` and the dumps first.

Related: [[rdp-groups]], [[rdp-clipboard-release]], [[no-build-unless-asked]].
