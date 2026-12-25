# Claude Code Notification hook. Marks THIS tab as waiting on the user:
#   - sets Windows Terminal's taskbar/tab progress indicator to the "error"
#     (red) state via OSC 9;4 - the same channel Claude Code's own
#     terminalProgressBarEnabled setting uses for the animated spinner while
#     it is WORKING, which is why that spinner disappears instead of turning
#     into a waiting indicator: Claude clears it (state 0) rather than
#     flipping it to a waiting state. This fills that gap on the same channel.
#   - prefixes the tab title with a waiting indicator, best-effort (Claude
#     Code also writes its own title, so this can be clobbered - the progress
#     ring above is the reliable signal).
#   - rings the bell, for taskbar-flash (needs bellStyle: taskbar, already
#     set in Windows Terminal's LocalState\settings.json).
#
# Plain WT tab only - tmux panes use the pane-title skill's @pane_label system
# instead (see pane-title-from-prompt.ps1).
#
# This hook's own process has no console of its own - Claude Code pipes hook
# stdout to parse its JSON reply, and the hook runs several bash-wrapper hops
# below the real console - so writing escape codes to our own stdout, or
# calling SetConsoleTitle, would hit a disconnected phantom console, not the
# visible tab, unless we explicitly steal the console of the ancestor process
# that actually owns it: Claude Code's own claude.exe. We find it by NAME via
# a Toolhelp32 process snapshot (microseconds) rather than WMI (each
# Get-CimInstance call is a slow RPC-ish round trip - walking even 4 hops
# that way cost seconds) and rather than stopping at the first ancestor
# AttachConsole succeeds on - intermediate bash.exe wrappers in the chain
# often get their own real (but hidden, auto-allocated) console too, so
# "first success" would latch onto one of those instead of claude.exe.
#
# [Console]::Out is no good for the escape-code writes even after attaching:
# PowerShell's host touches System.Console during its own startup, before
# this script runs, so .NET has already cached a TextWriter bound to OUR
# original piped stdout (the one Claude Code's hook runner reads to parse a
# JSON reply) - writes to it never reach the newly-attached console at all.
# Worse, Claude Code then echoes unrecognised hook stdout back to the user as
# a "hook success" message, so those escape bytes showed up as visible junk
# text in the transcript instead of silently doing anything. CreateFile on
# CONOUT$ opens a fresh handle straight to the attached console's screen
# buffer, bypassing the cached stdout entirely - no leak, no cached handle.
#
# The P/Invoke declarations are compiled to a DLL once and cached next to
# this script - Add-Type -TypeDefinition invokes csc.exe fresh every single
# run otherwise, which was most of this hook's latency. Add-Type -Path just
# loads the cached assembly.
$ErrorActionPreference = 'SilentlyContinue'

if ($env:TMUX) { exit 0 }

# Astral-plane emoji via ConvertFromUtf32, not a literal character - this file
# has no BOM and Windows PowerShell 5.1 (what runs hooks) falls back to the
# ANSI code page without one, mangling any literal non-ASCII on save.
$prefix = [char]::ConvertFromUtf32(0x1F534) + ' WAITING: '
$ESC = [char]27

$dllPath = Join-Path $PSScriptRoot 'claude-tab-waiting-native.dll'
$source = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace ClaudeHooks {
    public class Win32Console {
        [DllImport("kernel32.dll", SetLastError=true)] public static extern bool FreeConsole();
        [DllImport("kernel32.dll", SetLastError=true)] public static extern bool AttachConsole(uint dwProcessId);
        [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Auto)]
        public static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
            IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct PROCESSENTRY32 {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int priClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    public class ProcessTree {
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);
        // Must say Unicode explicitly - PROCESSENTRY32 above is laid out as
        // Unicode (WCHAR szExeFile), but DllImport defaults to CharSet.Ansi
        // when not specified, which resolves to the ANSI entry points
        // (no W suffix). Those fill an ANSI-shaped struct (CHAR szExeFile)
        // into memory my Unicode struct then misreads - every other byte
        // comes out as garbage, producing mangled process names instead of
        // a clean string compare failure.
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32FirstW")]
        public static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "Process32NextW")]
        public static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern bool CloseHandle(IntPtr hObject);

        public static uint FindAncestorByName(uint startPid, string targetNameLower, int maxHops) {
            const uint TH32CS_SNAPPROCESS = 0x00000002;
            IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if (snap == IntPtr.Zero || snap.ToInt64() == -1) return 0;
            try {
                Dictionary<uint, PROCESSENTRY32> byPid = new Dictionary<uint, PROCESSENTRY32>();
                PROCESSENTRY32 pe = new PROCESSENTRY32();
                pe.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
                if (Process32First(snap, ref pe)) {
                    do { byPid[pe.th32ProcessID] = pe; } while (Process32Next(snap, ref pe));
                }
                uint cur = startPid;
                for (int i = 0; i < maxHops; i++) {
                    PROCESSENTRY32 entry;
                    if (!byPid.TryGetValue(cur, out entry)) return 0;
                    if (entry.szExeFile != null && entry.szExeFile.ToLower() == targetNameLower) return cur;
                    if (entry.th32ParentProcessID == 0) return 0;
                    cur = entry.th32ParentProcessID;
                }
                return 0;
            } finally {
                CloseHandle(snap);
            }
        }
    }
}
'@

if (-not (Test-Path $dllPath)) {
    try { Add-Type -OutputAssembly $dllPath -OutputType Library -TypeDefinition $source } catch {}
}
if (Test-Path $dllPath) {
    try { Add-Type -Path $dllPath -ErrorAction Stop } catch { Add-Type -TypeDefinition $source }
} else {
    Add-Type -TypeDefinition $source
}

function Write-ToRealConsole([string]$text) {
    $GENERIC_WRITE = 0x40000000
    $FILE_SHARE_RW = 0x3
    $OPEN_EXISTING = 0x3
    try {
        $handle = [ClaudeHooks.Win32Console]::CreateFile('CONOUT$', $GENERIC_WRITE, $FILE_SHARE_RW, [IntPtr]::Zero, $OPEN_EXISTING, 0, [IntPtr]::Zero)
        if ($handle -eq [IntPtr]::Zero -or $handle.ToInt64() -eq -1) { return }
        $safeHandle = New-Object Microsoft.Win32.SafeHandles.SafeFileHandle($handle, $true)
        $fs = New-Object System.IO.FileStream($safeHandle, [System.IO.FileAccess]::Write)
        $sw = New-Object System.IO.StreamWriter($fs, [System.Text.Encoding]::ASCII)
        $sw.Write($text)
        $sw.Flush()
        $sw.Dispose()
    } catch {}
}

$claudePid = [ClaudeHooks.ProcessTree]::FindAncestorByName([uint32]$PID, 'claude.exe', 20)
if ($claudePid -eq 0) { exit 0 }

[ClaudeHooks.Win32Console]::FreeConsole() | Out-Null
if (-not [ClaudeHooks.Win32Console]::AttachConsole([uint32]$claudePid)) { exit 0 }

try {
    # OSC 9;4;2;0 ST = taskbar/tab progress ring, "error" (red) state, then a
    # bell for the taskbar flash. Claude Code never puts the ring in this
    # state itself, so there's nothing to race against - write it right away.
    Write-ToRealConsole "$ESC]9;4;2;0$ESC\$([char]7)"

    $title = [Console]::Title
    if ([string]::IsNullOrEmpty($title)) { $title = '' }
    if (-not $title.StartsWith($prefix)) {
        [Console]::Title = "$prefix$title"
    }
} finally {
    # Detach before this process exits - exiting while still attached makes
    # Windows broadcast a CTRL_CLOSE_EVENT to every process sharing that
    # console, which could reach and disrupt Claude Code's own process.
    [ClaudeHooks.Win32Console]::FreeConsole() | Out-Null
}

exit 0
