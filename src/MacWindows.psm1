# SPDX-License-Identifier: MIT
#
# The dialogs of a REAPER on macOS, for the watchdog in Host.psm1. A dialog holds REAPER up until somebody answers it, so
# it is looked for from outside, by the process ID alone. This only looks: nothing is clicked, closed or sent, and nothing
# is said about the windows of another process.
#   Get-HarnessMacPanels    the dialogs of a process that are on the screen: a row each, the number of the window TAB its
#                           level TAB told or untold TAB its title. Refused when the windows cannot be listed
# The main window of REAPER is at level 0, a few small ones it keeps are at 1, and dialogs are at 8, that of modal panels,
# as are the windows that show progress (docs/validation/2026-12-25-reaper-on-macos.md). Menus and tooltips are no dialogs:
# they are at 101, that of pop-up menus, and above. The title of a window is told only to a program that may record the
# screen (System Settings, Privacy & Security), which here is the terminal: without that a dialog is seen, but not which
# one it is. Asking brings up no question to the user.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:PanelLevel = 8
$script:MenuLevel = 101
$script:WindowSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class HarnessMacWin
{
    const string Graphics = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics";
    const string Foundation = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    [StructLayout(LayoutKind.Sequential)] struct Span { public nint Start; public nint Length; }
    [DllImport(Graphics)] static extern IntPtr CGWindowListCopyWindowInfo(uint option, uint relativeTo);
    [DllImport(Graphics)] static extern byte CGPreflightScreenCaptureAccess();
    [DllImport(Foundation)] static extern nint CFArrayGetCount(IntPtr array);
    [DllImport(Foundation)] static extern IntPtr CFArrayGetValueAtIndex(IntPtr array, nint index);
    [DllImport(Foundation)] static extern IntPtr CFDictionaryGetValue(IntPtr row, IntPtr key);
    [DllImport(Foundation)] static extern byte CFNumberGetValue(IntPtr number, nint type, out long value);
    [DllImport(Foundation)] static extern IntPtr CFStringCreateWithCString(IntPtr allocator, byte[] text, uint encoding);
    [DllImport(Foundation)] static extern nint CFStringGetLength(IntPtr text);
    [DllImport(Foundation)] static extern void CFStringGetCharacters(IntPtr text, Span span, [Out] ushort[] to);
    [DllImport(Foundation)] static extern void CFRelease(IntPtr thing);

    static IntPtr Key(string name) { return CFStringCreateWithCString(IntPtr.Zero, Encoding.ASCII.GetBytes(name + "\0"), 0x0600); } // ASCII

    static long Number(IntPtr row, IntPtr key)
    {
        long value = -1;
        IntPtr number = CFDictionaryGetValue(row, key);
        return number != IntPtr.Zero && CFNumberGetValue(number, 4, out value) != 0 ? value : -1; // 4: a signed number of 64 bits
    }

    static string Text(IntPtr row, IntPtr key)
    {
        IntPtr text = CFDictionaryGetValue(row, key);
        if (text == IntPtr.Zero) return "";
        var units = new ushort[(int)CFStringGetLength(text)];
        CFStringGetCharacters(text, new Span { Start = 0, Length = units.Length }, units);
        var shown = new StringBuilder();
        foreach (ushort unit in units) shown.Append(char.IsControl((char)unit) ? ' ' : (char)unit);
        return shown.ToString();
    }

    // The windows of pid that are on the screen. An InvalidOperationException when macOS has no list for this process
    public static string[] Windows(int pid)
    {
        IntPtr list = CGWindowListCopyWindowInfo(1 | 16, 0); // those on the screen, without the desktop
        if (list == IntPtr.Zero) throw new InvalidOperationException("no list");
        IntPtr owner = Key("kCGWindowOwnerPID"), layer = Key("kCGWindowLayer"), number = Key("kCGWindowNumber"), name = Key("kCGWindowName");
        try
        {
            string told = CGPreflightScreenCaptureAccess() != 0 ? "told" : "untold";
            var rows = new List<string>();
            for (nint i = 0; i < CFArrayGetCount(list); i++)
            {
                IntPtr row = CFArrayGetValueAtIndex(list, i);
                if (Number(row, owner) == pid) rows.Add(Number(row, number) + "\t" + Number(row, layer) + "\t" + told + "\t" + Text(row, name));
            }
            return rows.ToArray();
        }
        finally { foreach (IntPtr thing in new[] { owner, layer, number, name, list }) CFRelease(thing); }
    }
}
'@

# A function of its own so that the self-test can stand in for it. Compiled when it is first asked: only a Mac does
function Get-WindowRows([int]$Id) {
    if (-not ('HarnessMacWin' -as [type])) { Add-Type -TypeDefinition $script:WindowSource }
    [HarnessMacWin]::Windows($Id)
}

function Get-HarnessMacPanels([int]$Id) {
    try { @(Get-WindowRows $Id).Where({ $level = [long]($_ -split "`t", 3)[1]; $level -ge $script:PanelLevel -and $level -lt $script:MenuLevel }) }
    catch {
        $cause = $_.Exception.GetBaseException()
        $why = $cause -is [InvalidOperationException] ? 'macOS lists no windows to this process (run this from a terminal on the desktop of the Mac, not over a remote login)' : "the windows on the screen could not be listed ($($cause.GetType().Name))"
        throw [System.InvalidOperationException]::new("REFUSED: $why, so a dialog that holds up REAPER would not be seen")
    }
}

Export-ModuleMember -Function Get-HarnessMacPanels
