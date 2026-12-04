# DevSweep safety tests - no Pester needed.
#   powershell -ExecutionPolicy Bypass -File tests\Safety.Tests.ps1
# Builds a sandbox of fake projects in %TEMP%, runs DevSweep against it, and checks that
# exactly the regenerable folders are removed and every protected file survives.

$ErrorActionPreference = 'Stop'
$ps = (Get-Process -Id $PID).Path   # run the tool under the same PowerShell as the tests
$tool = Join-Path $PSScriptRoot '..\devsweep.ps1' | Resolve-Path
$box = Join-Path ([IO.Path]::GetTempPath()) ("devsweep-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$outside = "$box-outside"
$script:fail = 0

function New-File([string]$P, [string]$Text = 'x') {
    New-Item -ItemType Directory -Force -Path (Split-Path $P) | Out-Null
    Set-Content -LiteralPath $P -Value $Text -Encoding Ascii
}
function Check([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Host "  PASS  $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL  $Name" -ForegroundColor Red; $script:fail++ }
}
function Invoke-Git { $ErrorActionPreference = 'Continue'; & git.exe -c user.email=t@t -c user.name=t -c core.autocrlf=false @args 2>&1 | Out-Null }

try {
    # ---- a git repo with typical projects ----------------------------------------------
    $repo = "$box\repo"
    New-File "$repo\.gitignore" "node_modules/`nbuild/`n.dart_tool/`n"
    New-File "$repo\app\pubspec.yaml"; New-File "$repo\app\lib\main.dart"
    New-File "$repo\app\build\out.bin" ('y' * 5000); New-File "$repo\app\.dart_tool\cache.json"
    New-File "$repo\web\package.json"; New-File "$repo\web\node_modules\left-pad\index.js"
    New-File "$repo\web\dist\bundle.js"                               # dist NOT git-ignored -> protected
    New-File "$repo\tracked\pubspec.yaml"; New-File "$repo\tracked\build\keep.txt"
    Push-Location $repo
    Invoke-Git init -q; Invoke-Git add -A; Invoke-Git add -f tracked/build/keep.txt; Invoke-Git commit -q -m init
    Pop-Location

    # ---- plain folders (no git) -----------------------------------------------------------
    New-File "$box\plainNode\package.json"; New-File "$box\plainNode\node_modules\a\index.js"
    New-File "$box\plainJs\package.json"; New-File "$box\plainJs\dist\app.js"   # generic name outside git -> protected
    New-File "$box\random\build\notes.txt"                                     # no marker -> ignored
    New-File "$box\orphan\node_modules\x.js"                                   # no package.json -> ignored
    New-File "$box\secret\pubspec.yaml"; New-File "$box\secret\build\.env" 'API_KEY=only-copy'
    New-File "$box\copy\pubspec.yaml"; New-File "$box\copy\assets\.env" 'K=1'; New-File "$box\copy\build\flutter_assets\assets\.env" 'K=1'
    New-File "$box\ignored\.devsweepignore"; New-File "$box\ignored\package.json"; New-File "$box\ignored\node_modules\a.js"
    New-File "$box\rust\Cargo.toml"; New-File "$box\rust\target\CACHEDIR.TAG"; New-File "$box\rust\target\debug\app.exe"
    New-File "$box\rustish\Cargo.toml"; New-File "$box\rustish\target\my-notes.txt"   # no rust markers inside -> ignored
    New-File "$box\py\__pycache__\m.cpython-311.pyc"
    New-File "$box\py2\__pycache__\notes.txt"                                  # not only .pyc -> ignored
    New-File "$box\android\build.gradle"; New-File "$box\android\build\outputs\app-release.apk"
    New-File "$box\venvproj\.venv\pyvenv.cfg"

    # junction inside node_modules pointing at precious data elsewhere
    New-File "$outside\precious.txt" 'do not delete'
    cmd /c mklink /J "$box\plainNode\node_modules\linked" "$outside" | Out-Null

    # ---- scan ---------------------------------------------------------------------------
    $json = & $ps -NoProfile -ExecutionPolicy Bypass -File $tool -Path $box -Projects -Json | Out-String
    $r = $json | ConvertFrom-Json
    $found = @($r.items | ForEach-Object { $_.path.Substring($box.Length + 1) })
    $prot = @{}; foreach ($p in $r.protected) { $prot[$p.path.Substring($box.Length + 1)] = $p.reason }

    Write-Host "`n  Scan" -ForegroundColor Cyan
    Check ($found -contains 'repo\app\build') 'flutter build in git repo (ignored) is found'
    Check ($found -contains 'repo\app\.dart_tool') '.dart_tool is found'
    Check ($found -contains 'repo\web\node_modules') 'node_modules in git repo is found'
    Check ($prot.ContainsKey('repo\web\dist')) 'dist not in .gitignore is protected'
    Check ($prot['repo\tracked\build'] -like '*tracked*') 'build with a tracked file is protected'
    Check ($found -contains 'plainNode\node_modules') 'node_modules outside git is found'
    Check ($prot.ContainsKey('plainJs\dist')) 'generic dist outside git is protected'
    Check (-not ($found -like 'random*')) 'build without marker is ignored'
    Check (-not ($found -like 'orphan*')) 'node_modules without package.json is ignored'
    Check ($prot['secret\build'] -like '*private*') 'build holding the only copy of .env is protected'
    Check ($found -contains 'copy\build') 'build holding a copy of an existing .env is allowed'
    Check (-not ($found -like 'ignored*')) '.devsweepignore protects a folder'
    Check ($found -contains 'rust\target') 'rust target with CACHEDIR.TAG is found'
    Check (-not ($found -like 'rustish*')) 'target without rust markers is ignored'
    Check ($found -contains 'py\__pycache__') '__pycache__ with only .pyc is found'
    Check (-not ($found -like 'py2*')) '__pycache__ with other files is ignored'
    $apk = $r.items | Where-Object { $_.path -like '*android\build' }
    Check ($apk -and -not $apk.selected -and $apk.flag) 'build with release apk is listed but not pre-selected'
    $venv = $r.items | Where-Object { $_.path -like '*venvproj\.venv' }
    Check ($venv -and -not $venv.selected) 'venv is caution (not pre-selected)'

    # ---- clean --------------------------------------------------------------------------
    & $ps -NoProfile -ExecutionPolicy Bypass -File $tool -Path $box -Projects -Yes -NoBanner -NoColor | Out-Null
    Write-Host "`n  Clean" -ForegroundColor Cyan
    Check (-not (Test-Path "$repo\app\build")) 'flutter build removed'
    Check (-not (Test-Path "$repo\web\node_modules")) 'node_modules removed'
    Check (-not (Test-Path "$box\plainNode\node_modules")) 'node_modules with junction removed'
    Check (Test-Path "$outside\precious.txt") 'junction target untouched'
    Check (Test-Path "$repo\app\lib\main.dart") 'source code untouched'
    Check (Test-Path "$repo\app\pubspec.yaml") 'project marker untouched'
    Check (Test-Path "$repo\web\dist\bundle.js") 'un-ignored dist untouched'
    Check (Test-Path "$repo\tracked\build\keep.txt") 'tracked build file untouched'
    Check (Test-Path "$box\plainJs\dist\app.js") 'generic dist outside git untouched'
    Check (Test-Path "$box\random\build\notes.txt") 'unmarked build untouched'
    Check (Test-Path "$box\secret\build\.env") 'private .env untouched'
    Check (Test-Path "$box\copy\assets\.env") 'original .env untouched'
    Check (Test-Path "$box\ignored\node_modules\a.js") 'devsweepignore folder untouched'
    Check (Test-Path "$box\rustish\target\my-notes.txt") 'non-rust target untouched'
    Check (Test-Path "$box\py2\__pycache__\notes.txt") 'mixed __pycache__ untouched'
    Check (Test-Path "$box\android\build\outputs\app-release.apk") 'release apk untouched (not pre-selected)'
    Check (Test-Path "$box\venvproj\.venv\pyvenv.cfg") 'venv untouched (caution)'
    Check (Test-Path "$repo\.git") '.git untouched'
    Push-Location $repo
    $status = & git status --porcelain 2>$null
    Pop-Location
    Check (-not $status) 'git status is clean after cleaning'
}
finally {
    if (Test-Path "$box\plainNode\node_modules\linked") { cmd /c rmdir "$box\plainNode\node_modules\linked" | Out-Null }
    Remove-Item -Recurse -Force $box, $outside -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:fail) { Write-Host "  $script:fail test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host '  All safety tests passed' -ForegroundColor Green
