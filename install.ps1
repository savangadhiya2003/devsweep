# DevSweep installer - Made By Savan Gadhiya (github.com/savangadhiya2003)
#
#   irm https://raw.githubusercontent.com/savangadhiya2003/devsweep/main/install.ps1 | iex
#
# Installs for the current user only (no admin needed):
#   %LOCALAPPDATA%\DevSweep\devsweep.ps1      the tool
#   %LOCALAPPDATA%\DevSweep\bin\devsweep.cmd  launcher, added to your user PATH
# Run it from a cloned repo to install the local copy instead of downloading.

$ErrorActionPreference = 'Stop'
$repo = 'savangadhiya2003/devsweep'
$branch = 'main'
$dir = Join-Path $env:LOCALAPPDATA 'DevSweep'
$bin = Join-Path $dir 'bin'
$target = Join-Path $dir 'devsweep.ps1'

Write-Host ''
Write-Host '  Installing ' -NoNewline
Write-Host 'DevSweep' -ForegroundColor Cyan -NoNewline
Write-Host '  ' -NoNewline
Write-Host ' Made By Savan Gadhiya ' -ForegroundColor Black -BackgroundColor Yellow -NoNewline
Write-Host '  ' -NoNewline
Write-Host ' GitHub @savangadhiya2003 ' -ForegroundColor White -BackgroundColor DarkMagenta
Write-Host ''

New-Item -ItemType Directory -Force -Path $dir, $bin | Out-Null

$local = $null
if ($PSScriptRoot) { $local = Join-Path $PSScriptRoot 'devsweep.ps1' }
if ($local -and (Test-Path -LiteralPath $local)) {
    Copy-Item -LiteralPath $local -Destination $target -Force
    Write-Host "  Copied $local"
}
else {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $url = "https://raw.githubusercontent.com/$repo/$branch/devsweep.ps1"
    $tmp = "$target.download"
    (New-Object Net.WebClient).DownloadFile($url, $tmp)
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errors)
    if ($errors) { Remove-Item $tmp -Force; throw "Downloaded file is not a valid PowerShell script - try again later." }
    Move-Item -LiteralPath $tmp -Destination $target -Force
    Write-Host "  Downloaded $url"
}
try { Unblock-File -LiteralPath $target } catch { }

# Launcher: works from cmd, PowerShell and Windows Terminal; prefers PowerShell 7 if present.
$cmd = @'
@echo off
setlocal
set "DEVSWEEP_PS1=%~dp0..\devsweep.ps1"
where pwsh >nul 2>nul
if %errorlevel%==0 (
  pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%DEVSWEEP_PS1%" %*
) else (
  powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%DEVSWEEP_PS1%" %*
)
exit /b %errorlevel%
'@
Set-Content -LiteralPath (Join-Path $bin 'devsweep.cmd') -Value $cmd -Encoding Ascii

# Add bin to the user PATH (registry value kept as REG_EXPAND_SZ so %VARS% survive).
$key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
$cur = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
$parts = @($cur.Split(';') | Where-Object { $_ })
if (-not ($parts | Where-Object { $_.TrimEnd('\') -ieq $bin.TrimEnd('\') })) {
    $key.SetValue('Path', (($parts + $bin) -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
    Write-Host "  Added $bin to your PATH"
}
$key.Close()
# Setting a user variable also broadcasts the change so new terminals pick up PATH.
[Environment]::SetEnvironmentVariable('DEVSWEEP_HOME', $dir, 'User')
if (($env:Path.Split(';') | Where-Object { $_.TrimEnd('\') -ieq $bin.TrimEnd('\') }).Count -eq 0) { $env:Path = "$env:Path;$bin" }

Write-Host ''
Write-Host '  Done! ' -ForegroundColor Green -NoNewline
Write-Host 'Run ' -NoNewline
Write-Host 'devsweep' -ForegroundColor Cyan -NoNewline
Write-Host ' (open a new terminal if the command is not found yet).'
Write-Host '  Try ' -NoNewline
Write-Host 'devsweep -DryRun' -ForegroundColor Cyan -NoNewline
Write-Host ' first to preview without deleting anything.'
Write-Host ''
