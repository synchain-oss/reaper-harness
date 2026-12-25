#!/usr/bin/env pwsh
# SPDX-License-Identifier: MIT
#
# Writes luna-tools.lock.json from a git checkout of luna-tools: every file of the commit under bin/ and src/, and
# package.json. Refuses when the files of the checkout are not those of the commit, or when the harness would refuse them;
# the old lock file stays then. Look at the diff before you commit it.
#   pwsh scripts/pin-luna-tools.ps1 -Checkout <directory> -Commit <40 hex digits>
# -LockFile is for the self-test: another file than that of the repository.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Checkout, [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{40}\z')][string]$Commit,
    [string]$LockFile = (Join-Path $PSScriptRoot '../luna-tools.lock.json'))
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Json', 'LunaTools') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }
# git and .NET each have a current directory of their own
$Checkout = (Get-Item -LiteralPath $Checkout -Force).FullName
$LockFile = [IO.Path]::GetFullPath($LockFile, (Get-Location -PSProvider FileSystem).ProviderPath)
$parts = 'bin', 'src', 'package.json'
git -C $Checkout diff --quiet $Commit -- @parts
if ($LASTEXITCODE -ne 0) { Write-Host 'the checkout differs from the commit, or git does not know it'; exit 64 }
$names = git -C $Checkout ls-tree -r --name-only $Commit -- @parts
if ($LASTEXITCODE -ne 0) { Write-Host 'git could not list the files of the commit'; exit 64 }

$files = [ordered]@{}
foreach ($n in $names) { $files[$n] = Get-HarnessLunaFileHash (Join-Path $Checkout $n) }
$version = (ConvertFrom-HarnessJson ([IO.File]::ReadAllText((Join-Path $Checkout 'package.json'))))['version']
$lock = [ordered]@{ schema = 1; repository = 'https://github.com/synchain-oss/luna-tools'; version = $version; commit = $Commit; files = $files }
$draft = "$LockFile.new"
try {
    [IO.File]::WriteAllText($draft, (ConvertTo-HarnessJsonText -Value $lock -Indent 2) + "`n")
    $null = Assert-HarnessLunaTools -Directory $Checkout -Lock (Get-HarnessLunaToolsLock $draft) # both refuse what the harness would refuse
    [IO.File]::Move($draft, $LockFile, $true)
} finally { [IO.File]::Delete($draft) }
Write-Host "luna-tools.lock.json: luna-tools $version, $($files.get_Count()) files"
