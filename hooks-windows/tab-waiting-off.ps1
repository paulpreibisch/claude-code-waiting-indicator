# Claude Code UserPromptSubmit hook. Undoes tab-waiting-on.ps1: clears the
# taskbar/tab progress ring (OSC 9;4;0) and strips the title prefix if it's
# still there. See tab-waiting-on.ps1 for the full rationale - same cached
# native DLL, same Toolhelp32 ancestor lookup, same CONOUT$ write approach.
$ErrorActionPreference = 'SilentlyContinue'
if ($env:TMUX) { exit 0 }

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
        // Must say Unicode explicitly - see tab-waiting-on.ps1 for why.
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
    # OSC 9;4;0;0 ST = clear the taskbar/tab progress ring.
    Write-ToRealConsole "$ESC]9;4;0;0$ESC\"

    $title = [Console]::Title
    if ($title -and $title.StartsWith($prefix)) {
        [Console]::Title = $title.Substring($prefix.Length)
    }
} finally {
    [ClaudeHooks.Win32Console]::FreeConsole() | Out-Null
}

exit 0
