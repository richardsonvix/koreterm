---
name: rdp-clipboard-release
description: An open RDP tab froze pastes in other tabs; rdp_clipboard.zig keeps the session's clipboard only while it has the focus (2026-11-16, built, not verified on a real session)
metadata:
  type: project
---

2026-11-16: the user reported that, with an RDP tab open, PowerShell tabs would not paste (Ctrl+V, the context menu). The user's idea, which was adopted: the session holds the clipboard only while it is in focus.

`src/apprt/win32/rdp_clipboard.zig`:
- `release` runs when a non-RDP pane takes the focus or the app is deactivated. It copies text, DIB, HTML and RTF on a worker thread into a local copy with no owner. Files stay with the session.
- A terminal paste that still finds the session as owner reads on a worker (`readText`, then `WM_WINHOSTTY_CLIPBOARD_TEXT`).

Built, and the `clipboard` test filter passes. In the 1.3.146 update.zip (commit b7b138d29). Not tested on a real RDP session.

**Why:** the hosted RDP control renders delayed clipboard data on koreterm's UI thread.

**How to apply:** if pastes still fail, check whether `sessionOwner` sees the control's clipboard window class (log `win32_rdp_clipboard`). See [[rdp-groups]].

2026-11-24 follow-up (built into 1.3.155, filters pass, not verified on a real session; user reported pastes still failing and `[200~`/`[201~` around pastes in PowerShell):
- A paste whose UI-thread open fails (5 ms) now reads on a worker (`readText`), which waits up to 5 s for a `release` in progress. `release` takes the focused pane's hwnd as the local copy's owner instead of a null owner.
- The prompt integrations (PowerShell, cmd, Clink) now also send `ESC[?2004l`: the fences came from a TUI that left bracketed paste on.

2026-12-08: the user reported failed text and image pastes in WSL Ubuntu tabs with an RDP tab open. The installed exe (`D:\_Arquivos\OneDrive\Ferramentas\Koreterm\koreterm.exe`) was still 1.3.154, so the 1.3.155 fix and the 1.3.156 host processes were not installed. Advised installing the 1.3.156 update.zip before changing any code. If pastes still fail on 1.3.156, look at the crash folder's `hangs.log` and dumps. Then check `GetClipboardOwner` while a paste fails, to see if a `--koreterm-rdp-host` process owns the clipboard. Note that the worker read is text only, so an image paste is not covered by it.

2026-12-08 (later): the user said Claude Code often sees neither a copied image nor text, and Alt+V is sometimes needed. Cause found: Ctrl+V was unbound in koreterm, so programs read the clipboard themselves (blocked by an RDP copy; bash does not paste at all). Built and packaged as 1.3.157 (filters `default Windows keybinds`, `clipboard` 140/141, `keybind` 84/85, the Windows default keymap golden; full suite not run): Ctrl+V is now a default performable paste on Windows; with only an image on the clipboard the key passes to the program (`Surface.paste_key_performable`). Log entry 2026-12-08 in `docs/agents/log/clipboard.md`. Next: the user installs it (they were still on 1.3.154).
