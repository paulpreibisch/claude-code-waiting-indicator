# Claude Code waiting indicator (Windows Terminal)

Two Claude Code hooks that make a Windows Terminal tab visibly flag itself
when [Claude Code](https://claude.com/claude-code) is waiting on you for a
real blocking prompt - a tool-permission approval or an `AskUserQuestion`
dialog - so an unfocused tab in a wall of tabs is easy to spot.

While waiting: the tab/taskbar icon turns into a red progress indicator and
the bell rings (flashing the taskbar if the window isn't focused). It clears
back to normal as soon as you answer.

## How it works

Windows Terminal supports the ConEmu-style `OSC 9;4` escape sequence for a
taskbar/tab progress ring. Claude Code already drives that same channel with
an **indeterminate** (spinner) state while it's actively working, and clears
it when idle - which is why you see an animated icon while Claude is *busy*,
but nothing at all while it's *waiting*. These two hooks fill that gap by
putting the ring into its **error** (red) state for exactly the window where
Claude is waiting on you:

- `tab-waiting-on.ps1` runs on Claude Code's `Notification` hook, matched to
  the `permission_prompt` notification type only, and turns the ring red.
  Claude Code's `Notification` event actually fires for over a dozen
  sub-types (listed in its
  [hooks reference](https://code.claude.com/docs/en/hooks.md)) - critically
  including `idle_prompt`, which fires ~60s after *any* turn ends with no
  real prompt pending, not just one with a question open. Leaving the
  matcher off turns the ring red after plain idle silence too; both a
  genuine tool-permission approval and an open `AskUserQuestion` dialog were
  confirmed (by logging the hook's own stdin payload) to report as
  `permission_prompt`, so that's the one to match.
- `tab-waiting-off.ps1` runs on `UserPromptSubmit` (fired once you actually
  respond) and clears it.

The tricky part: a hook script's own process has no console connection to
the visible terminal tab at all - Claude Code pipes a hook's stdout to parse
its JSON reply, and the hook runs several shell-wrapper hops below the real
console. Writing escape codes to the hook's own stdout, or calling
`SetConsoleTitle`, hits a disconnected console, not the tab you're looking
at - and if you do write unrecognized escape bytes to stdout, Claude Code
echoes them back into the chat as a "hook output" message, which is its own
kind of mess.

Both scripts work around this by walking their own process ancestry with a
`Toolhelp32Snapshot` (not WMI - WMI queries are slow and occasionally stall
for seconds) to find the ancestor process actually named `claude.exe`, then
use `AttachConsole` to steal that process's real console, then open a fresh
handle to `CONOUT$` via `CreateFile` to write the escape codes directly to
the terminal's screen buffer - bypassing the hook's own (piped, disconnected)
stdout entirely. The P/Invoke declarations are compiled to a small DLL once
and cached next to the scripts, so `Add-Type` doesn't re-invoke the C#
compiler on every single hook firing.

Only acts on a plain Windows Terminal tab (checks `$env:TMUX` is unset) -
inside tmux, use a tmux-level pane label/border format instead, which
survives Claude Code's own title writes in a way a bare tab title can't.

## Install

1. Copy `hooks-windows/tab-waiting-on.ps1` and `tab-waiting-off.ps1`
   somewhere on disk (anywhere - they resolve their own cached DLL path
   relative to their own location via `$PSScriptRoot`).

2. Add these two hook entries to your Claude Code `settings.json` (global
   `~/.claude/settings.json`, or project-level `.claude/settings.json`),
   merging into whatever `hooks.Notification` / `hooks.UserPromptSubmit`
   arrays you already have - see `settings-snippet.json` for the exact
   shape, and swap in your own path to the scripts:

   ```json
   {
     "hooks": {
       "Notification": [
         {
           "matcher": "permission_prompt",
           "hooks": [
             { "type": "command", "command": "powershell -NoProfile -ExecutionPolicy Bypass -File \"C:\\path\\to\\tab-waiting-on.ps1\"" }
           ]
         }
       ],
       "UserPromptSubmit": [
         {
           "hooks": [
             { "type": "command", "command": "powershell -NoProfile -ExecutionPolicy Bypass -File \"C:\\path\\to\\tab-waiting-off.ps1\"" }
           ]
         }
       ]
     }
   }
   ```

3. In Windows Terminal's `settings.json` (Store install:
   `%LOCALAPPDATA%\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json`),
   add `"bellStyle": ["audible", "window", "taskbar"]` to `profiles.defaults`
   (or a specific profile) so the bell actually flashes the taskbar icon.

4. If this is a brand new terminal tab, it picks the hooks up automatically.
   An **already-open** tab needs `/hooks` run once inside it (reopens and
   reloads the hook config) before it'll fire.

## Notes / limitations

- Windows Terminal + Windows PowerShell 5.1 specific. Not tested on other
  terminals or on macOS/Linux.
- The title-prefix part of `tab-waiting-on.ps1` is best-effort - Claude Code
  writes its own title too, so that can get clobbered. The progress-ring and
  bell are the reliable signal.
- First run per machine pays a one-time cost to compile the cached DLL (a
  second or so); after that it's fast.
