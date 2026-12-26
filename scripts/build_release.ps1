# 构建 Android 发布产物并生成校验文件。
#
# 用法（在仓库根目录执行）：
#   pwsh -File scripts/build_release.ps1             # 分析 + 测试 + 构建 release APK
#   pwsh -File scripts/build_release.ps1 -SkipTests  # 跳过测试，仅构建
#
# 产物：build/release/zfvoice-<version>-<build>.apk 与同名 .sha256。
param(
  [switch]$SkipAnalyze,
  [switch]$SkipTests,
  [string]$Flutter = $env:FLUTTER_BIN
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$clientDir = Join-Path $repoRoot 'client'
if (-not (Test-Path -LiteralPath $clientDir)) {
  throw "找不到客户端目录：$clientDir"
}
if ([string]::IsNullOrWhiteSpace($Flutter)) {
  $Flutter = 'flutter'
}

Push-Location $clientDir
try {
  if (-not $SkipAnalyze) {
    & $Flutter analyze
    if ($LASTEXITCODE -ne 0) { throw 'flutter analyze 失败' }
  }
  if (-not $SkipTests) {
    & $Flutter test --concurrency=4
    if ($LASTEXITCODE -ne 0) { throw 'flutter test 失败' }
  }

  & $Flutter build apk --release --no-pub
  if ($LASTEXITCODE -ne 0) { throw 'flutter build apk 失败' }

  # 从 pubspec.yaml 读取版本号（形如 0.1.0+1）。
  $pubspec = Get-Content -LiteralPath (Join-Path $clientDir 'pubspec.yaml') -Raw
  $versionLine = ($pubspec -split "`n" | Where-Object { $_ -match '^version:\s*(.+)$' } |
    Select-Object -First 1)
  if (-not $versionLine) { throw 'pubspec.yaml 缺少 version 字段' }
  $version = ($versionLine -replace '^version:\s*', '').Trim()
  $safeVersion = $version.Replace('+', '-')

  $apk = Join-Path $clientDir 'build\app\outputs\flutter-apk\app-release.apk'
  if (-not (Test-Path -LiteralPath $apk)) { throw "未找到 APK：$apk" }

  $outDir = Join-Path $repoRoot 'build\release'
  New-Item -ItemType Directory -Path $outDir -Force | Out-Null
  $target = Join-Path $outDir "zfvoice-$safeVersion.apk"
  Copy-Item -LiteralPath $apk -Destination $target -Force

  $hash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
  $size = (Get-Item -LiteralPath $target).Length
  "$hash  zfvoice-$safeVersion.apk" |
    Set-Content -LiteralPath "$target.sha256" -Encoding ascii

  Write-Output "产物：$target"
  Write-Output "大小：$([math]::Round($size / 1MB, 1)) MB"
  Write-Output "SHA-256：$hash"
}
finally {
  Pop-Location
}