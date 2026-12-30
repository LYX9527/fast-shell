#Requires -Version 5.1
<#
.SYNOPSIS
  Builds the complete FastShell Windows release deliverables:
  1. Go native plugins (`sql.fsplugin` protocol v4 + `kafka.fsplugin` protocol v1 + `mongo.fsplugin` protocol v1) as `.exe` bundles & `.tar.gz` release assets,
     plus the Rust/DuckDB `duckdb.fsplugin` (protocol v1, `fastshell-plugin-duckdb.exe`) on-demand federated SQL plugin
     (released as a `.tar.gz` asset; only pre-bundled into the installer with `-EmbedDuckdb`)
  2. Bilingual i18n catalog (`desktop/src/i18n/catalog.json`) & Windows `.ico` icons
  3. Audited `russh-0.65.4` rekey security patch (`build/russh-patched/russh-0.65.4`)
  4. IronRDP bridge library (`fastshell_rdp.dll`)
  5. Tauri v2 Windows WebView2 installers (`NSIS -setup.exe` and `WiX .msi` with pre-bundled plugins) + `SHA256SUMS-windows-*.txt`
#>
param(
  [ValidateSet("amd64", "arm64")]
  [string]$Arch = "amd64",
  [string]$Version = "1.1.1",
  [switch]$SkipInstaller,
  [switch]$EmbedDuckdb
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$RustTarget = if ($Arch -eq "arm64") { "aarch64-pc-windows-msvc" } else { "x86_64-pc-windows-msvc" }
$DistDir = Join-Path $Root "build\windows-dist"
$PluginRoot = Join-Path $Root "build\windows-plugins\$Arch"
if (Test-Path $DistDir) { Remove-Item -Recurse -Force $DistDir }
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
New-Item -ItemType Directory -Force -Path $PluginRoot | Out-Null

Write-Host "==> [1/5] Building FastShell Windows Go .fsplugin packages ($Arch)..." -ForegroundColor Cyan
Push-Location (Join-Path $Root "plugins")
try {
  $env:CGO_ENABLED = "0"
  $env:GOOS = "windows"
  $env:GOARCH = $Arch

  $SqlBundle = Join-Path $PluginRoot "sql.fsplugin"
  $SqlBinDir = Join-Path $SqlBundle "bin"
  if (Test-Path $SqlBundle) { Remove-Item -Recurse -Force $SqlBundle }
  New-Item -ItemType Directory -Force -Path $SqlBinDir | Out-Null

  $SqlExe = Join-Path $SqlBinDir "fastshell-plugin-sql.exe"
  go build -trimpath -ldflags="-s -w" -o $SqlExe ./cmd/fastshell-plugin-sql
  if ($LASTEXITCODE -ne 0) { throw "go build fastshell-plugin-sql.exe failed" }

  $SqlSize = (Get-Item $SqlExe).Length
  $SqlSha = (Get-FileHash -Algorithm SHA256 $SqlExe).Hash.ToLowerInvariant()
  $SqlManifest = [ordered]@{
    version       = 1
    id            = "sql"
    pluginVersion = $Version
    protocol      = 4
    platform      = "windows-$Arch"
    executable    = "bin/fastshell-plugin-sql.exe"
    engines       = @("postgres", "mysql", "mariadb", "sqlserver", "oracle", "dm", "kingbase")
    size          = $SqlSize
    sha256        = $SqlSha
  } | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText((Join-Path $SqlBundle "manifest.json"), $SqlManifest)

  $KafkaBundle = Join-Path $PluginRoot "kafka.fsplugin"
  $KafkaBinDir = Join-Path $KafkaBundle "bin"
  if (Test-Path $KafkaBundle) { Remove-Item -Recurse -Force $KafkaBundle }
  New-Item -ItemType Directory -Force -Path $KafkaBinDir | Out-Null

  $KafkaExe = Join-Path $KafkaBinDir "fastshell-plugin-kafka.exe"
  go build -trimpath -ldflags="-s -w" -o $KafkaExe ./cmd/fastshell-plugin-kafka
  if ($LASTEXITCODE -ne 0) { throw "go build fastshell-plugin-kafka.exe failed" }

  $KafkaSize = (Get-Item $KafkaExe).Length
  $KafkaSha = (Get-FileHash -Algorithm SHA256 $KafkaExe).Hash.ToLowerInvariant()
  $KafkaManifest = [ordered]@{
    version       = 1
    id            = "kafka"
    pluginVersion = $Version
    protocol      = 1
    platform      = "windows-$Arch"
    executable    = "bin/fastshell-plugin-kafka.exe"
    engines       = @("kafka")
    size          = $KafkaSize
    sha256        = $KafkaSha
  } | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText((Join-Path $KafkaBundle "manifest.json"), $KafkaManifest)

  $MongoBundle = Join-Path $PluginRoot "mongo.fsplugin"
  $MongoBinDir = Join-Path $MongoBundle "bin"
  if (Test-Path $MongoBundle) { Remove-Item -Recurse -Force $MongoBundle }
  New-Item -ItemType Directory -Force -Path $MongoBinDir | Out-Null

  $MongoExe = Join-Path $MongoBinDir "fastshell-plugin-mongo.exe"
  go build -trimpath -ldflags="-s -w" -o $MongoExe ./cmd/fastshell-plugin-mongo
  if ($LASTEXITCODE -ne 0) { throw "go build fastshell-plugin-mongo.exe failed" }

  $MongoSize = (Get-Item $MongoExe).Length
  $MongoSha = (Get-FileHash -Algorithm SHA256 $MongoExe).Hash.ToLowerInvariant()
  $MongoManifest = [ordered]@{
    version       = 1
    id            = "mongo"
    pluginVersion = $Version
    protocol      = 1
    platform      = "windows-$Arch"
    executable    = "bin/fastshell-plugin-mongo.exe"
    engines       = @("mongodb")
    size          = $MongoSize
    sha256        = $MongoSha
  } | ConvertTo-Json -Depth 4
  [System.IO.File]::WriteAllText((Join-Path $MongoBundle "manifest.json"), $MongoManifest)
} finally {
  Pop-Location
  Remove-Item Env:\GOOS -ErrorAction SilentlyContinue
  Remove-Item Env:\GOARCH -ErrorAction SilentlyContinue
}

Write-Host "==> [1b/5] Building DuckDB federated SQL plugin (duckdb.fsplugin for $RustTarget)..." -ForegroundColor Cyan
$DuckTargetDir = Join-Path $Root "build\rust-duckdb-plugin-windows"
cargo build --release --locked --manifest-path core/crates/filesql/Cargo.toml --bin fastshell-plugin-duckdb --target $RustTarget --target-dir $DuckTargetDir
if ($LASTEXITCODE -ne 0) { throw "cargo build fastshell-plugin-duckdb.exe ($RustTarget) failed" }
$DuckBundle = Join-Path $PluginRoot "duckdb.fsplugin"
$DuckBinDir = Join-Path $DuckBundle "bin"
if (Test-Path $DuckBundle) { Remove-Item -Recurse -Force $DuckBundle }
New-Item -ItemType Directory -Force -Path $DuckBinDir | Out-Null
$DuckExe = Join-Path $DuckBinDir "fastshell-plugin-duckdb.exe"
Copy-Item -Force (Join-Path $DuckTargetDir "$RustTarget\release\fastshell-plugin-duckdb.exe") $DuckExe
$DuckSize = (Get-Item $DuckExe).Length
$DuckSha = (Get-FileHash -Algorithm SHA256 $DuckExe).Hash.ToLowerInvariant()
$DuckManifest = [ordered]@{
  version       = 1
  id            = "duckdb"
  pluginVersion = $Version
  protocol      = 1
  platform      = "windows-$Arch"
  executable    = "bin/fastshell-plugin-duckdb.exe"
  engines       = @("duckdb", "parquet", "csv", "json", "excel")
  size          = $DuckSize
  sha256        = $DuckSha
} | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText((Join-Path $DuckBundle "manifest.json"), $DuckManifest)

$SysTar = Join-Path $env:SystemRoot "System32\tar.exe"
if (-not (Test-Path $SysTar)) { $SysTar = "tar" }
$SqlArchive = Join-Path $DistDir "FastShell-Plugin-sql-$Version-windows-$Arch.tar.gz"
$KafkaArchive = Join-Path $DistDir "FastShell-Plugin-kafka-$Version-windows-$Arch.tar.gz"
$MongoArchive = Join-Path $DistDir "FastShell-Plugin-mongo-$Version-windows-$Arch.tar.gz"
& $SysTar -czf $SqlArchive -C $PluginRoot "sql.fsplugin"
if ($LASTEXITCODE -ne 0) { throw "tar sql.fsplugin failed" }
& $SysTar -czf $KafkaArchive -C $PluginRoot "kafka.fsplugin"
if ($LASTEXITCODE -ne 0) { throw "tar kafka.fsplugin failed" }
& $SysTar -czf $MongoArchive -C $PluginRoot "mongo.fsplugin"
if ($LASTEXITCODE -ne 0) { throw "tar mongo.fsplugin failed" }
$DuckArchive = Join-Path $DistDir "FastShell-Plugin-duckdb-$Version-windows-$Arch.tar.gz"
& $SysTar -czf $DuckArchive -C $PluginRoot "duckdb.fsplugin"
if ($LASTEXITCODE -ne 0) { throw "tar duckdb.fsplugin failed" }

Write-Host "==> [2/5] Exporting bilingual i18n catalog & Windows icons..." -ForegroundColor Cyan
python scripts/export-web-i18n.py
if ($LASTEXITCODE -ne 0) { throw "export-web-i18n.py failed" }
python scripts/generate-desktop-icons.py
if ($LASTEXITCODE -ne 0) { throw "generate-desktop-icons.py failed" }

Write-Host "==> [3/5] Preparing audited russh-0.65.4 rekey patch..." -ForegroundColor Cyan
node scripts/prepare-russh.mjs
if ($LASTEXITCODE -ne 0) { throw "prepare-russh.mjs failed" }

Write-Host "==> [4/5] Building IronRDP bridge library (fastshell_rdp.dll for $RustTarget)..." -ForegroundColor Cyan
cargo build --release --manifest-path desktop/rdp-cdylib/Cargo.toml --target $RustTarget --locked
if ($LASTEXITCODE -ne 0) { throw "cargo build rdp-cdylib ($RustTarget) failed" }

Write-Host "==> [4b/5] Building FastShell MCP & CLI gateway (fs.exe for $RustTarget)..." -ForegroundColor Cyan
$FsTargetDir = Join-Path $Root "build\rust-core-windows"
cargo build --release --locked --manifest-path core/Cargo.toml --bin fs --target $RustTarget --target-dir $FsTargetDir
if ($LASTEXITCODE -ne 0) { throw "cargo build fs.exe ($RustTarget) failed" }
$FsExe = Join-Path $FsTargetDir "$RustTarget\release\fs.exe"
if (-not (Test-Path $FsExe)) { throw "Expected fs.exe at $FsExe" }

if (-not $SkipInstaller) {
  Write-Host "==> [5/5] Building Tauri v2 Windows installers ($Arch / $RustTarget)..." -ForegroundColor Cyan

  # Stage native .fsplugin bundles into desktop/src-tauri/Plugins so the installer works 100% out-of-the-box!
  $TauriPluginsDir = Join-Path $Root "desktop\src-tauri\Plugins"
  if (Test-Path $TauriPluginsDir) { Remove-Item -Recurse -Force $TauriPluginsDir }
  New-Item -ItemType Directory -Force -Path $TauriPluginsDir | Out-Null
  Copy-Item -Recurse -Force (Join-Path $PluginRoot "sql.fsplugin") $TauriPluginsDir
  Copy-Item -Recurse -Force (Join-Path $PluginRoot "kafka.fsplugin") $TauriPluginsDir
  Copy-Item -Recurse -Force (Join-Path $PluginRoot "mongo.fsplugin") $TauriPluginsDir
  if ($EmbedDuckdb) {
    Copy-Item -Recurse -Force (Join-Path $PluginRoot "duckdb.fsplugin") $TauriPluginsDir
  }
  Copy-Item -Force $FsExe (Join-Path $TauriPluginsDir "fs.exe")
  $RdpDll = Join-Path $Root "desktop\rdp-cdylib\target\$RustTarget\release\fastshell_rdp.dll"
  if (Test-Path $RdpDll) {
    Copy-Item -Force $RdpDll (Join-Path $TauriPluginsDir "fastshell_rdp.dll")
  } else {
    throw "Expected fastshell_rdp.dll at $RdpDll"
  }

  $ResOverlay = Join-Path $Root "build\tauri.windows.resources.json"
  $ResMap = [ordered]@{
    "Plugins/sql.fsplugin"      = "Plugins/sql.fsplugin"
    "Plugins/kafka.fsplugin"    = "Plugins/kafka.fsplugin"
    "Plugins/mongo.fsplugin"    = "Plugins/mongo.fsplugin"
    "Plugins/fastshell_rdp.dll" = "Plugins/fastshell_rdp.dll"
    "Plugins/fs.exe"            = "Plugins/fs.exe"
  }
  if ($EmbedDuckdb) { $ResMap["Plugins/duckdb.fsplugin"] = "Plugins/duckdb.fsplugin" }
  $ResJson = @{
    bundle = @{
      resources = $ResMap
    }
  } | ConvertTo-Json -Depth 5
  [System.IO.File]::WriteAllText($ResOverlay, $ResJson)

  # WiX v3 MSI only supports x86/x64; NSIS natively supports both x64 and ARM64 installers.
  $Bundles = if ($Arch -eq "arm64") { "nsis" } else { "nsis,msi" }

  Push-Location (Join-Path $Root "desktop")
  try {
    if (-not (Test-Path "node_modules")) {
      npm ci --no-audit --no-fund
      if ($LASTEXITCODE -ne 0) { throw "npm ci failed" }
    }
    npx tauri build --target $RustTarget --bundles $Bundles --config $ResOverlay
    if ($LASTEXITCODE -ne 0) { throw "tauri build ($RustTarget) failed" }
  } finally {
    Pop-Location
  }

  $BundleRoot = Join-Path $Root "desktop\src-tauri\target\$RustTarget\release\bundle"
  Get-ChildItem -Path (Join-Path $BundleRoot "nsis\*.exe"), (Join-Path $BundleRoot "msi\*.msi") -ErrorAction SilentlyContinue |
    ForEach-Object {
      Copy-Item $_.FullName -Destination (Join-Path $DistDir $_.Name) -Force
    }
}

$SumsFile = Join-Path $DistDir "SHA256SUMS-windows-$Arch.txt"
$Lines = Get-ChildItem -Path $DistDir -File | Where-Object { $_.Name -notlike "SHA256SUMS*" } | Sort-Object Name | ForEach-Object {
  $h = (Get-FileHash -Algorithm SHA256 $_.FullName).Hash.ToLowerInvariant()
  "$h  $($_.Name)"
}
$SumsText = ($Lines -join "`n") + "`n"
[System.IO.File]::WriteAllText($SumsFile, $SumsText, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "==> Completed Windows distribution artifacts in $DistDir" -ForegroundColor Green
Get-ChildItem -Path $DistDir | Select-Object Name, Length
