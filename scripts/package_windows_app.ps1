[CmdletBinding()]
param(
    [switch]$RebuildAll,
    [string]$VExe = "v",
    [string]$Compiler = "clang-cl",
    [ValidatePattern('^v[0-9]+\.[0-9]+\.[0-9]+$')]
    [string]$ReleaseTag
)

$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $RootDir

$AppName = "PollyDB"
$BuildDir = Join-Path $RootDir "build"
$StageDir = Join-Path $BuildDir ".PollyDB-win64.staging"
$OutDir = Join-Path $BuildDir "PollyDB-win64"
$ZipPath = Join-Path $BuildDir "PollyDB-windows-x64.zip"
$AppFlags = @('-prod')
if ($ReleaseTag) {
    $Version = $ReleaseTag.Substring(1)
    $AppFlags += @('-d', "pollyapp_version=$Version")
    $DistDir = Join-Path $RootDir 'dist'
    New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
    $ZipPath = Join-Path $DistDir "pollydb-desktop-$ReleaseTag-windows-x86_64.zip"
    foreach ($Name in @('polly.exe', 'pollyd.exe')) {
        if (-not (Test-Path -PathType Leaf (Join-Path $BuildDir $Name))) {
            throw "Build the tagged $Name before packaging the desktop release."
        }
    }
}

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

# Ensure native runtime DLLs (sqlite3/xxhash/etc.) are visible during build if present.
$NativeBinDir = Join-Path $RootDir "thirdparty\native\bin"
if (Test-Path $NativeBinDir) {
    $env:PATH = "$NativeBinDir;$env:PATH"
}

function Test-NeedsRebuild {
    param([string]$BinaryPath, [string]$SourceDir)
    if ($RebuildAll -or -not (Test-Path $BinaryPath)) {
        return $true
    }
    $binTime = (Get-Item $BinaryPath).LastWriteTimeUtc
    $newer = Get-ChildItem -Path $SourceDir -Recurse -Filter "*.v" | Where-Object { $_.LastWriteTimeUtc -gt $binTime } | Select-Object -First 1
    return $null -ne $newer
}

# 1. Compile optional Windows resource (.rc -> .res) to embed PollyDB.ico & version metadata into PollyDB.exe
$ResPath = Join-Path $BuildDir "pollyapp.res"
$RcPath = Join-Path $RootDir "cmd\pollyapp\pollyapp.rc"
$RcTool = Get-Command "rc.exe" -ErrorAction SilentlyContinue
if (-not $RcTool) {
    $RcTool = Get-Command "llvm-rc.exe" -ErrorAction SilentlyContinue
}
# V selects the GUI entry point and subsystem when linking the native UI.
$ExtraLink = ''
if ($RcTool -and (Test-Path $RcPath)) {
    Write-Host "==> Compiling Windows icon/version resource ($($RcTool.Name))..."
    $ResourceDir = Split-Path -Parent $RcPath
    if ($ReleaseTag) {
        $ResourceVersion = ($Version -replace '\.', ',') + ',0'
        $Resource = (Get-Content -Raw $RcPath).Replace('0,2,0,0', $ResourceVersion).Replace('0.2.0', $Version)
        $RcPath = Join-Path $BuildDir 'pollyapp-release.rc'
        Set-Content -Path $RcPath -Value $Resource -Encoding ascii
    }
    Push-Location $ResourceDir
    try {
        & $RcTool.Source /nologo /i $ResourceDir /fo $ResPath $RcPath
        $RcExitCode = $LASTEXITCODE
    } finally { Pop-Location }
    if ($RcExitCode -eq 0 -and (Test-Path $ResPath)) {
        $ExtraLink = "`"$ResPath`""
    } elseif ($ReleaseTag) {
        throw 'Could not compile the Windows release resource.'
    }
} elseif ($ReleaseTag) {
    throw 'The Windows release requires rc.exe or llvm-rc.exe.'
}

# 2. Build pollyapp.exe (GUI subsystem, no console window), plus pollyd.exe & polly.exe
Write-Host "==> Building pollyapp.exe..."
$OrigLink = $env:_LINK_
try {
    $env:_LINK_ = "$OrigLink $ExtraLink".Trim()
    & $VExe -cc $Compiler run scripts/build.v pollyapp -cc $Compiler @AppFlags
    if ($LASTEXITCODE -ne 0) { throw "Failed to build pollyapp.exe" }
} finally {
    $env:_LINK_ = $OrigLink
}

$PollydBin = Join-Path $BuildDir "pollyd.exe"
if (-not $ReleaseTag -and (Test-NeedsRebuild -BinaryPath $PollydBin -SourceDir (Join-Path $RootDir "cmd\pollyd"))) {
    Write-Host "==> Building pollyd.exe..."
    & $VExe -cc $Compiler run scripts/build.v pollyd -prod
    if ($LASTEXITCODE -ne 0) { throw "Failed to build pollyd.exe" }
}

$PollyBin = Join-Path $BuildDir "polly.exe"
if (-not $ReleaseTag -and (Test-NeedsRebuild -BinaryPath $PollyBin -SourceDir (Join-Path $RootDir "cmd\polly"))) {
    Write-Host "==> Building polly.exe..."
    & $VExe -cc $Compiler run scripts/build.v polly -prod
    if ($LASTEXITCODE -ne 0) { throw "Failed to build polly.exe" }
}

# 3. Assemble self-contained portable Windows bundle atomically
Write-Host "==> Assembling $OutDir..."
if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

Copy-Item (Join-Path $BuildDir "pollyapp.exe") (Join-Path $StageDir "$AppName.exe")
Copy-Item $PollydBin (Join-Path $StageDir "pollyd.exe")
Copy-Item $PollyBin (Join-Path $StageDir "polly.exe")
Copy-Item (Join-Path $RootDir "cmd\pollyapp\assets\PollyDB.ico") (Join-Path $StageDir "PollyDB.ico")

if ($ReleaseTag) {
    foreach ($Name in @('sqlite3.dll', 'xxhash.dll')) {
        Copy-Item (Join-Path $NativeBinDir $Name) (Join-Path $StageDir $Name)
    }
    $Notices = Join-Path $BuildDir 'release-notices'
    if (Test-Path -PathType Container $Notices) {
        Copy-Item -Recurse $Notices (Join-Path $StageDir 'licenses')
    }
} elseif (Test-Path $NativeBinDir) {
    Get-ChildItem -Path $NativeBinDir -Filter "*.dll" | ForEach-Object {
        Copy-Item $_.FullName (Join-Path $StageDir $_.Name)
    }
}

function Test-BundledApp([string]$BinDir) {
    Write-Host "==> Running bundled UI self-test..."
    $App = Start-Process -FilePath (Join-Path $BinDir "$AppName.exe") -ArgumentList '--self-test' -NoNewWindow -Wait -PassThru
    if ($App.ExitCode -ne 0) { throw "Bundled PollyDB.exe --self-test failed" }
    $Result = & (Join-Path $BinDir 'polly.exe') sql --engine memory --json 'VALUES (42)'
    if ($LASTEXITCODE -ne 0) { throw 'Bundled polly SQL smoke test failed.' }
    $Statements = @(ConvertFrom-Json -InputObject ($Result -join "`n"))
    if ($Statements.Count -ne 1 -or $Statements[0].rows.Count -ne 1 -or $Statements[0].rows[0][0] -ne '42') {
        throw 'Bundled polly returned an unexpected SQL result.'
    }
    $DaemonVersion = & (Join-Path $BinDir 'pollyd.exe') --version
    if ($LASTEXITCODE -ne 0) { throw 'Bundled pollyd failed to start.' }
    if ($ReleaseTag -and ($DaemonVersion -join "`n") -cne "pollyd $Version") {
        throw "Unexpected bundled pollyd version: $DaemonVersion"
    }
}

if (-not $ReleaseTag) { Test-BundledApp $StageDir }

if (Test-Path $OutDir) { Remove-Item -Recurse -Force $OutDir }
Move-Item $StageDir $OutDir

Write-Host "==> Creating portable archive $ZipPath..."
if ($ReleaseTag) {
    $VerifyDir = Join-Path $BuildDir ('.verify-desktop-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $VerifyDir | Out-Null
    $OldPath = $env:PATH
    $OldAppData = $env:AppData
    $OldMeta = $env:POLLYTREE_META_DIR
    try {
        $PendingZip = Join-Path $VerifyDir 'desktop.zip'
        $Extracted = Join-Path $VerifyDir 'extracted'
        Compress-Archive -Path "$OutDir\*" -DestinationPath $PendingZip
        Expand-Archive -Path $PendingZip -DestinationPath $Extracted
        if ((Get-Item (Join-Path $Extracted 'PollyDB.exe')).VersionInfo.ProductVersion -ne $Version) {
            throw 'Bundled PollyDB.exe does not match the requested release version.'
        }
        $env:PATH = ($OldPath -split ';' | Where-Object { $_.TrimEnd('\') -ne $NativeBinDir }) -join ';'
        $env:AppData = Join-Path $VerifyDir 'appdata'
        $env:POLLYTREE_META_DIR = Join-Path $VerifyDir 'meta'
        Push-Location $VerifyDir
        try { Test-BundledApp $Extracted } finally { Pop-Location }
        Move-Item -Force $PendingZip $ZipPath
    } finally {
        $env:PATH = $OldPath
        $env:AppData = $OldAppData
        $env:POLLYTREE_META_DIR = $OldMeta
        Remove-Item -Recurse -Force $VerifyDir
    }
} else {
    Compress-Archive -Path "$OutDir\*" -DestinationPath $ZipPath -Force
}

Write-Host ""
Write-Host "Done: $OutDir"
Write-Host "Zip:  $ZipPath"
Write-Host "Bundled: PollyDB.exe, pollyd.exe, polly.exe (+ runtime DLLs)"
