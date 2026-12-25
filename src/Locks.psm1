# SPDX-License-Identifier: MIT
#
# Machine-local GUI locks. Every lock is owned by the kernel: when the holder is killed or crashes it is always released
# and the next waiter takes it over. There are no owner files and no "steal the lock after waiting long enough": if a lock
# cannot be taken in time the caller gets $null and decides what that means (the harness records INCOMPLETE). The harness
# never runs without its locks. The names are the same everywhere, Local\ and a word; what stands behind one is not:
#   Windows    a Local\ named mutex. It only excludes within one logon session. Runs started from SSH, a scheduled task or
#              another user's session get a different set of locks and are not excluded, so do not run the harness that way.
#   elsewhere  an open file in .reaper-harness/locks of the user's home directory, locked for as long as it is open (flock).
#              A Local\ mutex of .NET is no use there: it only excludes within one terminal window, two of them would each
#              get "the" lock. Runs of another user, or with another HOME, get other files and are not excluded. The files
#              stay: deleting one that is locked would let the next run lock a new one of the same name.
#   Local\ReaperHarness-gui   the default lock, always taken before REAPER (or a self-test dialog) starts
#   -ExtraGuiLock <name>      more full mutex names to take as well (for example the GUI lock another tool on this
#                             machine uses), so the harness also waits for that tool. Locks can only be added; the
#                             default lock cannot be removed.
# All locks of a set are taken in one fixed order (ordinal sort of the full names), all or nothing: if a later one
# cannot be taken before the shared deadline, the ones already held are released again. Two harness processes with
# different extra sets therefore cannot deadlock each other.
# Mutexes have thread affinity: take and release on the same thread, which sequential calls in one pwsh process do.
# Taking the same mutex again on the same thread succeeds (re-entrant), so exclusion only holds between processes. A file
# is taken once: a second time in the same process waits like any other. Do not count on either.
# The default name, the kind of lock and the directory of the files can only be changed from inside the module (the
# self-test uses its own so it never waits for, or blocks, a real run); there is no environment variable or parameter.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:DefaultGui = 'Local\ReaperHarness-gui'
$script:UseFiles = -not $IsWindows
$script:FileFolder = '' # '' stands for the one in the home directory

function Get-HarnessDefaultGuiLock { $script:DefaultGui }

# A full mutex name the harness accepts for -ExtraGuiLock: Local\ followed by 1..100 of [A-Za-z0-9._-].
# Global\ is not accepted: an existing Global\ object that denies the current token cannot be opened, and silently
# falling back to some other name would mean thinking a lock is held when it is not. \z and not $: in .NET $ also matches
# right before a final line end, and a name with one in it is a different mutex.
function Test-HarnessLockName([string]$Name) { $Name -cmatch '\ALocal\\[A-Za-z0-9._-]{1,100}\z' }

# The lock set for one REAPER launch: the default lock plus the extras, de-duplicated (mutex names are case
# sensitive, names of files need not be) and sorted ordinally. A bad name is a usage error.
function Get-HarnessGuiLockSet {
    param([string[]]$Extra = @())
    $set = [Collections.Generic.SortedSet[string]]::new($script:UseFiles ? [StringComparer]::OrdinalIgnoreCase : [StringComparer]::Ordinal)
    $null = $set.Add($script:DefaultGui)
    foreach ($Name in $Extra) {
        if (-not (Test-HarnessLockName $Name)) { throw [System.InvalidOperationException]::new("USAGE: -ExtraGuiLock '$Name' is not a full Local\ mutex name (Local\ followed by 1 to 100 of A-Z a-z 0-9 . _ -)") }
        $null = $set.Add($Name)
    }
    , @($set)
}

function Write-Abandoned([string]$Full) {
    Write-Host "  [lock] the previous holder exited without releasing $Full; taken over (its processes and temporary files may still be around)"
}

# ---- one lock: opened, waited for, closed. Closing gives it back when it was got. Got is set in here, next to the taking:
# what happens in between is a few instructions
function Open-OneLock([string]$Full) {
    if (-not $script:UseFiles) { return [pscustomobject]@{ Name = $Full; Mutex = [System.Threading.Mutex]::new($false, $Full); File = $null; Got = $false } }
    [pscustomobject]@{ Name = $Full; Mutex = $null; File = $null; Got = $false }
}

function Get-LockHome { [Environment]::GetFolderPath('UserProfile') } # of its own so that the self-test can stand in for it

function Get-LockFilePath([string]$Full) {
    if (-not (Test-HarnessLockName $Full)) { throw [System.InvalidOperationException]::new("USAGE: '$Full' is no name of a lock, so there is no file for it") }
    $folder = $script:FileFolder
    if (-not $folder) {
        $own = Get-LockHome
        if (-not $own -or -not [IO.Path]::IsPathFullyQualified($own)) { throw [System.InvalidOperationException]::new('REFUSED: there is no home directory to keep the lock files in (is HOME set?)') }
        $folder = Join-Path $own '.reaper-harness/locks'
    }
    # One spelling for names that differ only by case: on macOS they would be the same file anyway
    Join-Path $folder ($Full.Substring('Local\'.Length).ToLowerInvariant() + '.lock')
}

# The open and locked file, or $null while somebody else has it. Every other error is one: "cannot tell" is not "free".
function Open-LockFile([string]$Path) {
    try {
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        [IO.FileStream]::new($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1) # 1: no buffer, so a write fails at once and not when it is closed
    } catch {
        $why = $_.Exception.GetBaseException()
        # What .NET hands on for a file that is locked: the number of the system, and it is another one on each
        $busy = $IsWindows ? -2147024864 : $IsMacOS ? 35 : 11
        if ($why.GetType() -ne [IO.IOException] -or $why.HResult -ne $busy) { throw [System.InvalidOperationException]::new("REFUSED: a lock file cannot be opened ($($why.GetType().Name))") }
    }
}

# The same, and proven to keep others out. A lock that keeps nobody out is none: file locks can be switched off for .NET, a
# network drive may not have them, and the file may have been deleted and made again since. So it is opened once more, and
# that has to be refused.
function Open-ProvenLockFile([string]$Path) {
    $first = Open-LockFile $Path
    if (-not $first) { return }
    $second = $null; $proven = $false
    try {
        $second = Open-LockFile $Path
        if ($second) { throw [System.InvalidOperationException]::new('REFUSED: a lock file can be opened twice, so it locks nothing (a home directory on a network drive, or file locking switched off for .NET)') }
        $proven = $true
    } finally {
        if ($second) { $second.Dispose() }
        if (-not $proven) { $first.Dispose() }
    }
    $first
}

function Wait-OneLock($Single, [TimeSpan]$Span) {
    if ($Single.Mutex) {
        try { $Single.Got = $Single.Mutex.WaitOne($Span) }
        catch [System.Threading.AbandonedMutexException] { $Single.Got = $true; Write-Abandoned $Single.Name }
        return $Single.Got
    }
    $place = Get-LockFilePath $Single.Name
    $Single.File = Open-ProvenLockFile $place
    if (-not $Single.File) { [System.Threading.Thread]::Sleep($Span); $Single.File = Open-ProvenLockFile $place }
    if (-not $Single.File) { return $false }
    $Single.Got = $true
    # What is written here is wiped when the lock is given back: found by the next one, its holder never got that far
    if ($Single.File.Length -gt 0) { Write-Abandoned $Single.Name }
    try {
        $Single.File.SetLength(0)
        $Single.File.Write([Text.Encoding]::ASCII.GetBytes("$PID`n"))
        $Single.File.Flush()
    } catch { throw [System.InvalidOperationException]::new("REFUSED: a lock file cannot be written ($($_.Exception.GetBaseException().GetType().Name))") }
    $true
}

function Close-OneLock($Single) {
    if ($Single.Mutex) { try { if ($Single.Got) { $Single.Mutex.ReleaseMutex() } } finally { $Single.Mutex.Dispose() } }
    elseif ($Single.File) {
        # A mark that cannot be wiped (a full disk) does no harm: the next one is told that this one did not get here
        try { if ($Single.Got) { $Single.File.SetLength(0) } } catch { } finally { $Single.File.Dispose() }
    }
}

# Takes every lock of the set in the given order; if the shared deadline passes before all are held, releases the
# ones already taken and returns $null. The returned object goes to Exit-HarnessLocks.
function Enter-HarnessLocks {
    param([Parameter(Mandatory)][string[]]$Names, [double]$TimeoutSeconds = 1800, [switch]$Quiet)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $held = [Collections.Generic.List[object]]::new()
    $next = $null; $all = $false
    try {
        foreach ($Full in $Names) {
            $told = $false
            $next = Open-OneLock $Full
            # In short waits: Ctrl+C cannot end one that is under way, and nobody would know that this waits, and for what
            while ($true) {
                $left = [Math]::Max(0.0, $TimeoutSeconds - $sw.Elapsed.TotalSeconds)
                if ((Wait-OneLock $next ([TimeSpan]::FromSeconds([Math]::Min(0.25, $left)))) -or $left -le 0.25) { break }
                if (-not $Quiet -and -not $told) { $told = $true; Write-Host ('  [lock] another test holds {0}; waiting for it, at most {1:N0} min' -f $Full, [Math]::Ceiling($left / 60)) }
            }
            if (-not $next.Got) { return $null }
            $held.Add($next)
            $next = $null
        }
        # Said in here: a stopped pipeline ends with this line, which then still gives the locks back
        if (-not $Quiet -and $sw.Elapsed.TotalSeconds -ge 1) { Write-Host ('  [lock] waited {0:N1} s for {1}' -f $sw.Elapsed.TotalSeconds, ($Names -join ', ')) }
        $all = $true
    } finally {
        # Not all of them, for whatever reason, Ctrl+C included: none is kept. From here to the caller's own try nobody
        # sees to that; it is a few instructions
        if (-not $all) {
            try { if ($next) { Close-OneLock $next } }
            finally { Exit-HarnessLocks ([pscustomobject]@{ Names = @(); Held = $held.ToArray(); Waited = 0 }) }
        }
    }
    [pscustomobject]@{ Names = $Names; Held = $held.ToArray(); Waited = $sw.Elapsed.TotalSeconds }
}

# Releases in reverse order of taking.
function Exit-HarnessLocks {
    param([Parameter(Position = 0)]$Lock)
    if ($null -eq $Lock) { return }
    $list = @($Lock.Held)
    for ($i = $list.Count - 1; $i -ge 0; $i--) {
        try { Close-OneLock $list[$i] } catch { Write-Host "  [lock] error releasing $($list[$i].Name) ($($_.Exception.GetBaseException().GetType().Name))" } # its message can have a path in it
    }
}

# Whether a lock object from Enter-HarnessLocks holds this exact name right now: anything else (no object, an object of
# another shape, a name it does not hold, a set already released) is false.
function Test-HarnessLockHeld {
    param($Lock, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Lock -or -not $Lock.PSObject.Properties['Held']) { return $false }
    foreach ($entry in @($Lock.Held)) {
        if ($null -eq $entry -or @('Name', 'Mutex', 'File', 'Got' | Where-Object { -not $entry.PSObject.Properties[$_] }) -or $entry.Name -cne $Name -or $entry.Got -isnot [bool] -or -not $entry.Got) { continue }
        if ($script:UseFiles ? ($entry.File -is [IO.FileStream] -and $entry.File.CanWrite) : ($entry.Mutex -is [System.Threading.Mutex] -and -not $entry.Mutex.SafeWaitHandle.IsClosed)) { return $true }
    }
    $false
}

# Runs the script block while holding the set, handing it the lock object; always releases afterwards (including on
# errors and Ctrl-C). Throws a TimeoutException and does not run the block when the locks cannot be taken.
# Because it always releases, a caller that can start REAPER must not use it: when a launch reports StillRunning the
# window may still be on the desktop and the locks have to stay held, which a block has no way to arrange. Such a caller
# takes and releases them itself with Enter-HarnessLocks and Exit-HarnessLocks.
function Invoke-WithHarnessLocks {
    param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][scriptblock]$ScriptBlock, [double]$TimeoutSeconds = 1800)
    $Lock = Enter-HarnessLocks -Names $Names -TimeoutSeconds $TimeoutSeconds
    if (-not $Lock) { throw [System.TimeoutException]::new("waited more than $TimeoutSeconds s for $($Names -join ', ')") }
    try { & $ScriptBlock $Lock } finally { Exit-HarnessLocks $Lock }
}

# Whether nobody holds one exact name, this process included: tried without waiting, and given back at once. Mutexes have
# thread affinity, so for them "held" cannot be observed inside this process, and a pwsh child tries.
function Test-HarnessLockFree([Parameter(Mandatory)][string]$FullName) {
    # The name goes into a command line of the child, so only a name of the accepted form gets that far
    if (-not (Test-HarnessLockName $FullName)) { throw [System.InvalidOperationException]::new("USAGE: '$FullName' is not a full Local\ mutex name (Local\ followed by 1 to 100 of A-Z a-z 0-9 . _ -)") }
    if ($script:UseFiles) {
        $file = Open-ProvenLockFile (Get-LockFilePath $FullName)
        if ($file) { $file.Dispose() }
        return $null -ne $file
    }
    $cmd = "`$m = [Threading.Mutex]::new(`$false, '$($FullName -replace "'", "''")'); try { `$got = `$m.WaitOne(0) } catch [Threading.AbandonedMutexException] { `$got = `$true }; if (`$got) { `$m.ReleaseMutex(); exit 0 } else { exit 1 }"
    $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($a in '-NoProfile', '-NonInteractive', '-Command', $cmd) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $null = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $p.ExitCode -eq 0
}

# Starts a pwsh child that imports this module, switches to the same default lock name, kind of lock and directory as this
# process, then runs Command; returns the Process. For the self-test only.
function Start-HarnessLockChild([string]$Command) {
    $psi = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $prelude = "Import-Module '$($PSCommandPath -replace "'", "''")'; & (Get-Module Locks) { `$script:DefaultGui = '$($script:DefaultGui -replace "'", "''")'; `$script:UseFiles = `$$($script:UseFiles); `$script:FileFolder = '$($script:FileFolder -replace "'", "''")' }; "
    foreach ($a in '-NoProfile', '-NonInteractive', '-Command', ($prelude + $Command)) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    [System.Diagnostics.Process]::Start($psi)
}

Export-ModuleMember -Function Get-HarnessDefaultGuiLock, Test-HarnessLockName, Get-HarnessGuiLockSet, Enter-HarnessLocks, Exit-HarnessLocks, Test-HarnessLockHeld, Invoke-WithHarnessLocks,
    Test-HarnessLockFree, Start-HarnessLockChild
