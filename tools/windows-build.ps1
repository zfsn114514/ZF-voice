<#
.SYNOPSIS
  一键构建 ZFVoice 的 Windows Release 包（Ninja 生成器），并同步到 dist\ZFVoice-Windows-Cloud。

.DESCRIPTION
  本机（Windows 10/11 + VS 2022 BuildTools）用 VS 生成器会在 MSBuild 的 tracker/link 环节卡死，
  因此固定走 Ninja。脚本会把这条链路上所有踩过的坑都自动处理掉：

    1. VS C++ 工具链检测；缺 ATL 组件（atlstr.h，flutter_secure_storage_windows 必需）时自动静默安装；
    2. flutter pub get；
    3. 重建 Flutter 插件符号链接（本机创建符号链接会失败，改用 mklink /D）；
    4. 预置 media_kit 的两个原生依赖包（libmpv / ANGLE）：下载 → MD5 校验 → 解压 → 补齐 mpv 头文件。
       这一步以前要手工做三次（下载被截断、解压出空目录、头文件在 include/mpv 而插件找 include/client.h）；
    5. 把 audioplayers_windows 对 WIL 的 .targets 依赖换成 include 目录（Ninja 不支持前者）；
    6. 按需把控制平面地址以 DART_DEFINES 注入 CMake 生成配置；
    7. CMake 配置 + flutter_assemble；
    8. 编译安装，并把产物同步到 dist\ZFVoice-Windows-Cloud（去掉 CMake 中间文件）。

.EXAMPLE
  .\tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev
  生产包：注入控制平面地址，产物同步到 dist。

.EXAMPLE
  .\tools\windows-build.ps1 -ApiBaseUrl http://127.0.0.1:8791 -Proxy http://127.0.0.1:7890
  联调包：下载 media_kit 依赖时走本地代理（国内网络常见需要）。

.EXAMPLE
  .\tools\windows-build.ps1 -SkipDistSync
  只编译，不同步 dist（CI 或只想验证编译时用）。
#>
[CmdletBinding()]
param(
  [string]$FlutterRoot = 'D:\Tools\flutter',
  [string]$ApiBaseUrl = '',
  [int]$Jobs = 8,
  # 可选：下载 media_kit 原生依赖时使用的 HTTP 代理（例如 http://127.0.0.1:7890）。
  [string]$Proxy = '',
  # 可选：产物同步目录，默认 <repo>\dist\ZFVoice-Windows-Cloud。
  [string]$DistDir = '',
  # 只编译，不同步 dist。
  [switch]$SkipDistSync
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$client = Join-Path $repo 'client'
$buildDir = Join-Path $client 'build\windows_ninja'
$flutter = Join-Path $FlutterRoot 'bin\flutter.bat'

if (-not (Test-Path $flutter)) { throw "找不到 Flutter SDK：$flutter" }

$vsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vsPath = & $vsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) { throw '未检测到完整的 Visual Studio C++ 工具链（需要 BuildTools + 「使用 C++ 的桌面开发」+ CMake 组件）' }

$cmake = Join-Path $vsPath 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
$ninja = Join-Path $vsPath 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe'
$vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'

# vcvars 通过 `reg query` 读注册表定位 Windows SDK 根目录；若本机安全策略禁用了 reg.exe，
# 初始化后 INCLUDE/LIB 里只会剩 MSVC 路径，cl 会报 dxgi.h / stddef.h 找不到。
# 这里按文件系统探测已安装的完整 SDK，并生成一个包装批处理在 vcvars 之后补上路径。
$winSdkRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10'
$winSdkVer = $null
$sdkIncludeRoot = Join-Path $winSdkRoot 'Include'
if (Test-Path -LiteralPath $sdkIncludeRoot) {
  $candidates = Get-ChildItem -LiteralPath $sdkIncludeRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^10\.' } | Sort-Object Name -Descending
  foreach ($cand in $candidates) {
    $ok = (Test-Path -LiteralPath (Join-Path $cand.FullName 'um\windows.h')) -and
      (Test-Path -LiteralPath (Join-Path $cand.FullName 'shared\dxgi.h')) -and
      (Test-Path -LiteralPath (Join-Path $cand.FullName 'ucrt\assert.h')) -and
      (Test-Path -LiteralPath (Join-Path $winSdkRoot "Lib\$($cand.Name)\um\x64\dxgi.lib"))
    if ($ok) { $winSdkVer = $cand.Name; break }
  }
}
if ($winSdkVer) {
  $sdkInclude = Join-Path $winSdkRoot "Include\$winSdkVer"
  $sdkLib = Join-Path $winSdkRoot "Lib\$winSdkVer"
  $sdkBin = Join-Path $winSdkRoot "bin\$winSdkVer\x64"
  $vcvarsWrapper = Join-Path $buildDir 'vcvars-sdk.cmd'
  New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
  $wrapperLines = @(
    '@echo off',
    "call `"$vcvars`" >nul",
    'echo %INCLUDE% | findstr /I /C:"cppwinrt" >nul && goto :sdk_ready',
    "set `"INCLUDE=%INCLUDE%;$sdkInclude\ucrt;$sdkInclude\um;$sdkInclude\shared;$sdkInclude\winrt;$sdkInclude\cppwinrt`"",
    "set `"LIB=%LIB%;$sdkLib\um\x64;$sdkLib\ucrt\x64`"",
    "set `"PATH=%PATH%;$sdkBin`"",
    ':sdk_ready'
  )
  Set-Content -LiteralPath $vcvarsWrapper -Value $wrapperLines -Encoding ASCII
  $vcvars = $vcvarsWrapper
  Write-Host "  → 使用文件系统探测的 Windows SDK $winSdkVer（规避 vcvars 的注册表查询）" -ForegroundColor DarkGray
}

function Test-Atl {
  param([string]$VsPath)
  $root = Join-Path $VsPath 'VC\Tools\MSVC'
  if (-not (Test-Path $root)) { return $null }
  foreach ($v in (Get-ChildItem $root -Directory -ErrorAction SilentlyContinue)) {
    $h = Join-Path $v.FullName 'atlmfc\include\atlstr.h'
    if (Test-Path -LiteralPath $h) { return $h }
  }
  return $null
}

function Get-RemoteVerifiedFile {
  param(
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][string]$Dest,
    [Parameter(Mandatory = $true)][string]$Md5,
    [string]$ProxyUrl = ''
  )
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Dest) | Out-Null

  function Test-Md5 {
    param([string]$Path, [string]$Expect)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if ((Get-Item -LiteralPath $Path).Length -le 0) { return $false }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash.ToLower()
    return ($actual -eq $Expect.ToLower())
  }

  if (Test-Md5 -Path $Dest -Expect $Md5) {
    Write-Host "  → 已就绪（MD5 匹配）：$(Split-Path -Leaf $Dest)" -ForegroundColor DarkGray
    return
  }
  if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force }

  $attempts = @()
  if ($ProxyUrl) {
    $attempts += @{ Name = "curl+proxy($ProxyUrl)"; Run = { & curl.exe -fsSL -x $ProxyUrl --retry 3 --retry-delay 2 --max-time 900 -o $Dest $Url 2>$null } }
  }
  $attempts += @{ Name = 'curl（直连/系统代理）'; Run = { & curl.exe -fsSL --retry 3 --retry-delay 2 --max-time 900 -o $Dest $Url 2>$null } }
  $attempts += @{ Name = 'Invoke-WebRequest'; Run = { Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing -TimeoutSec 900 } }

  foreach ($a in $attempts) {
    for ($i = 1; $i -le 2; $i++) {
      try {
        Write-Host "  → 下载（$($a.Name) 第 $i 次）：$Url" -ForegroundColor DarkGray
        & $a.Run | Out-Null
      } catch {
        Write-Host "    下载失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
      }
      if (Test-Md5 -Path $Dest -Expect $Md5) {
        Write-Host "  → 校验通过：$(Split-Path -Leaf $Dest)" -ForegroundColor Green
        return
      }
      if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Force }
    }
  }
  throw "下载失败或 MD5 不匹配：$Url`n期望 MD5=$Md5`n可从浏览器手动下载后放到：$Dest"
}

function Expand-IfMissing {
  param(
    [Parameter(Mandatory = $true)][string]$Archive,
    [Parameter(Mandatory = $true)][string]$Target,
    [Parameter(Mandatory = $true)][string]$Probe   # 已存在则跳过解压的探针文件
  )
  if (Test-Path -LiteralPath $Probe) { return }
  New-Item -ItemType Directory -Force -Path $Target | Out-Null
  Write-Host "  → 解压 $(Split-Path -Leaf $Archive) → $Target" -ForegroundColor DarkGray
  Push-Location $Target
  try {
    & $cmake -E tar xf "$Archive"
    if ($LASTEXITCODE -ne 0) { throw "解压失败：$Archive" }
  } finally {
    Pop-Location
  }
}

# ─────────────────────────────────────────────────────────────
Write-Host "[1/8] 检查 VS C++ 工具链与 ATL 组件" -ForegroundColor Cyan
$atlHeader = Test-Atl -VsPath $vsPath
if ($atlHeader) {
  Write-Host "  → ATL 已就绪：$atlHeader" -ForegroundColor DarkGray
} else {
  Write-Host "  → 未检测到 ATL（atlstr.h）：flutter_secure_storage_windows 的 Windows 实现依赖它" -ForegroundColor Yellow
  $installer = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vs_installer.exe'
  if (-not (Test-Path $installer)) {
    throw "缺少 ATL 且找不到 VS 安装器（$installer）。请打开 Visual Studio Installer → 修改 → 单个组件 → 勾选「C++ ATL for latest v143 build tools」，然后重跑本脚本。"
  }
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $isAdmin) {
    throw '缺少 ATL，自动安装需要管理员权限。请用管理员 PowerShell 重跑，或在 Visual Studio Installer 里手动勾选「C++ ATL for latest v143 build tools」。'
  }
  Write-Host '  → 正在静默安装 Microsoft.VisualStudio.Component.VC.ATL（可能需要数分钟）' -ForegroundColor Yellow
  Start-Process -FilePath $installer -ArgumentList @(
    'modify',
    '--installPath', "`"$vsPath`"",
    '--add', 'Microsoft.VisualStudio.Component.VC.ATL',
    '--quiet', '--norestart'
  ) | Out-Null
  for ($i = 0; $i -lt 90; $i++) {
    Start-Sleep -Seconds 10
    $atlHeader = Test-Atl -VsPath $vsPath
    if ($atlHeader) { break }
    if (-not (Get-Process vs_installer -ErrorAction SilentlyContinue)) {
      Start-Sleep -Seconds 3
      $atlHeader = Test-Atl -VsPath $vsPath
      break
    }
  }
  if (-not $atlHeader) {
    throw 'ATL 自动安装未完成。请在 Visual Studio Installer 里手动勾选「C++ ATL for latest v143 build tools」后重跑，日志见 %TEMP%\dd_installer_*.log。'
  }
  Write-Host "  → ATL 安装完成：$atlHeader" -ForegroundColor Green
}

Write-Host "[2/8] flutter pub get" -ForegroundColor Cyan
Push-Location $client
# 本机 flutter pub get 创建插件符号链接时会误报 errno 6（句柄无效），链接其实已经建好；
# 这里容忍它的非零退出码，下一步用 Dart 助手逐个补齐并校验。
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try { & $flutter pub get 2>&1 | Out-Null } finally { $ErrorActionPreference = $prevEap }

Write-Host "[3/8] 重建插件符号链接" -ForegroundColor Cyan
$linkDir = Join-Path $client 'windows\flutter\ephemeral\.plugin_symlinks'
$dart = Join-Path $FlutterRoot 'bin\dart.bat'
& $dart run (Join-Path $repo 'tools\fix_plugin_symlinks.dart') $client
if ($LASTEXITCODE -ne 0) { throw '插件符号链接修复失败' }

Write-Host "[4/8] 预置 media_kit 原生依赖（libmpv + ANGLE；当前依赖无 media_kit 时跳过）" -ForegroundColor Cyan
$mediaKitCmake = Join-Path $linkDir 'media_kit_libs_windows_video\windows\CMakeLists.txt'
if (-not (Test-Path -LiteralPath $mediaKitCmake)) {
  Write-Host "  → 未使用 media_kit（视频背景已切 video_player_win / Media Foundation），跳过 mpv+ANGLE 预置" -ForegroundColor DarkGray
}
if (Test-Path -LiteralPath $mediaKitCmake) {
  $mkCfg = Get-Content -LiteralPath $mediaKitCmake -Raw
  # 期望 MD5 优先取插件 CMakeLists 里的真实值，避免插件升级后硬编码失效
  $libmpvMd5 = if ($mkCfg -match 'set\(LIBMPV_MD5\s+"([0-9a-fA-F]{32})"') { $Matches[1] } else { 'a832ef24b3a6ff97cd2560b5b9d04cd8' }
  $angleMd5 = if ($mkCfg -match 'set\(ANGLE_MD5\s+"([0-9a-fA-F]{32})"') { $Matches[1] } else { 'e866f13e8d552348058afaafe869b1ed' }

  # 插件里 URL 常写成 ".../${LIBMPV}"，先取文件名变量再代入；仍有未解析变量时退回内置地址。
  $libmpvName = if ($mkCfg -match 'set\(LIBMPV\s+"([^"]+)"') { $Matches[1] } else { 'mpv-dev-x86_64-20230924-git-652a1dd.7z' }
  $angleName = if ($mkCfg -match 'set\(ANGLE\s+"([^"]+)"') { $Matches[1] } else { 'ANGLE.7z' }

  $libmpvUrl = if ($mkCfg -match 'set\(LIBMPV_URL\s+"([^"]+)"') { $Matches[1] } else { '' }
  $angleUrl = if ($mkCfg -match 'set\(ANGLE_URL\s+"([^"]+)"') { $Matches[1] } else { '' }
  if ($libmpvUrl) {
    $libmpvUrl = $libmpvUrl.Replace('${LIBMPV}', $libmpvName).Replace('${ANGLE}', $angleName)
    if ($libmpvUrl -match '\$\{') { $libmpvUrl = '' }
  }
  if ($angleUrl) {
    $angleUrl = $angleUrl.Replace('${ANGLE}', $angleName).Replace('${LIBMPV}', $libmpvName)
    if ($angleUrl -match '\$\{') { $angleUrl = '' }
  }
  if (-not $libmpvUrl) { $libmpvUrl = 'https://github.com/media-kit/libmpv-win32-video-build/releases/download/2023-09-24/mpv-dev-x86_64-20230924-git-652a1dd.7z' }
  if (-not $angleUrl) { $angleUrl = 'https://github.com/alexmercerind/flutter-windows-ANGLE-OpenGL-ES/releases/download/v1.0.1/ANGLE.7z' }

  New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
  $libmpvArchive = Join-Path $buildDir (Split-Path -Leaf $libmpvUrl)
  $angleArchive = Join-Path $buildDir (Split-Path -Leaf $angleUrl)

  Get-RemoteVerifiedFile -Url $libmpvUrl -Dest $libmpvArchive -Md5 $libmpvMd5 -ProxyUrl $Proxy
  Get-RemoteVerifiedFile -Url $angleUrl -Dest $angleArchive -Md5 $angleMd5 -ProxyUrl $Proxy

  $libmpvDir = Join-Path $buildDir 'libmpv'
  Expand-IfMissing -Archive $libmpvArchive -Target $libmpvDir -Probe (Join-Path $libmpvDir 'libmpv.dll.a')
  # 部分 libmpv 发行包把头文件放在 include/mpv/，而 media_kit_video 直接 #include <client.h>
  $mpvInc = Join-Path $libmpvDir 'include'
  $mpvIncMpv = Join-Path $mpvInc 'mpv'
  if ((Test-Path $mpvIncMpv) -and -not (Test-Path (Join-Path $mpvInc 'client.h'))) {
    Copy-Item -Path (Join-Path $mpvIncMpv '*.h') -Destination $mpvInc -Force
    Write-Host '  → 已把 include/mpv/*.h 补齐到 include/（media_kit_video 需要）' -ForegroundColor DarkGray
  }
  Expand-IfMissing -Archive $angleArchive -Target (Join-Path $buildDir 'ANGLE') -Probe (Join-Path $buildDir 'ANGLE\lib\libEGL.dll.lib')
} else {
  Write-Host '  → 未使用 media_kit_libs_windows_video，跳过' -ForegroundColor DarkGray
}

Write-Host "[5/8] 预置 WIL（audioplayers_windows / video_player_win 依赖）并修正其 CMake" -ForegroundColor Cyan
$wilTarget = Join-Path $buildDir 'packages\Microsoft.Windows.ImplementationLibrary'
$wilVersions = @('1.0.220914.1', '1.0.210803.1')
if (-not (Test-Path -LiteralPath (Join-Path $wilTarget 'include\wil'))) {
  foreach ($v in $wilVersions) {
    $cached = Join-Path $env:USERPROFILE ".nuget\packages\microsoft.windows.implementationlibrary\$v"
    if (Test-Path -LiteralPath (Join-Path $cached 'include\wil')) {
      New-Item -ItemType Directory -Force -Path $wilTarget | Out-Null
      Copy-Item -Path (Join-Path $cached '*') -Destination $wilTarget -Recurse -Force
      Write-Host "  → 已从 NuGet 全局缓存铺开 WIL $v（免联网）" -ForegroundColor DarkGray
      break
    }
  }
  if (-not (Test-Path -LiteralPath (Join-Path $wilTarget 'include\wil'))) {
    Write-Host '  → 本地无 WIL 缓存，将回落到 nuget install（需要能访问 api.nuget.org）' -ForegroundColor DarkYellow
  }
}

foreach ($pluginName in @('audioplayers_windows', 'video_player_win')) {
  $pluginCmake = Join-Path $linkDir "$pluginName\windows\CMakeLists.txt"
  if (-not (Test-Path -LiteralPath $pluginCmake)) { continue }

  # WIL 在 Ninja 下不能用 MSBuild 的 .targets，统一换成 include 目录；并跳过 nuget 联网安装
  $text = (Get-Content -LiteralPath $pluginCmake -Raw) -replace "`r`n", "`n"
  $orig = $text

  $oldTargets = 'target_link_libraries(${PLUGIN_NAME} PRIVATE ${CMAKE_BINARY_DIR}/packages/Microsoft.Windows.ImplementationLibrary/build/native/Microsoft.Windows.ImplementationLibrary.targets)'
  $newInclude = 'target_include_directories(${PLUGIN_NAME} PRIVATE ${CMAKE_BINARY_DIR}/packages/Microsoft.Windows.ImplementationLibrary/include)'
  if ($text.Contains($oldTargets)) { $text = $text.Replace($oldTargets, $newInclude) }

  $text = $text.Replace(@'
find_program(NUGET nuget)
if (NOT NUGET)
    message(STATUS "Nuget.exe not found, trying to download or use cached version.")
    FetchContent_MakeAvailable(nuget)
    set(NUGET ${nuget_SOURCE_DIR}/nuget.exe)
endif()
'@, @'
find_program(NUGET nuget)
if (NOT NUGET AND NOT EXISTS "${CMAKE_BINARY_DIR}/packages/Microsoft.Windows.ImplementationLibrary/include")
    message(STATUS "Nuget.exe not found, trying to download or use cached version.")
    FetchContent_MakeAvailable(nuget)
    set(NUGET ${nuget_SOURCE_DIR}/nuget.exe)
endif()
'@)

  $text = $text.Replace(@'
execute_process(COMMAND
    ${NUGET} install Microsoft.Windows.ImplementationLibrary -Version ${WIL_VERSION} -ExcludeVersion -OutputDirectory ${CMAKE_BINARY_DIR}/packages
    WORKING_DIRECTORY ${CMAKE_BINARY_DIR}
    RESULT_VARIABLE ret)
if (NOT ret EQUAL 0)
'@, @'
if (NOT EXISTS "${CMAKE_BINARY_DIR}/packages/Microsoft.Windows.ImplementationLibrary/include")
    execute_process(COMMAND
        ${NUGET} install Microsoft.Windows.ImplementationLibrary -Version ${WIL_VERSION} -ExcludeVersion -OutputDirectory ${CMAKE_BINARY_DIR}/packages
        WORKING_DIRECTORY ${CMAKE_BINARY_DIR}
        RESULT_VARIABLE ret)
else()
    set(ret 0)
endif()
if (NOT ret EQUAL 0)
'@)

  if ($text -ne $orig) {
    Set-Content -LiteralPath $pluginCmake -Value $text -NoNewline -Encoding utf8
    Write-Host "  → 已应用 $pluginName 的 WIL/NuGet 补丁" -ForegroundColor DarkGray
  }
}

# video_player_win 走 add_custom_command 安装 WIL：WIL 已就位时用 stamp 文件跳过联网步骤
$vpwCmake = Join-Path $linkDir 'video_player_win\windows\CMakeLists.txt'
if (Test-Path -LiteralPath $vpwCmake) {
  $stamp = Join-Path $buildDir 'wil_download.stamp'
  if ((Test-Path -LiteralPath (Join-Path $wilTarget 'include\wil')) -and -not (Test-Path -LiteralPath $stamp)) {
    New-Item -ItemType File -Path $stamp -Force | Out-Null
    Write-Host '  → 已预置 video_player_win 的 WIL stamp（跳过运行时 nuget 下载）' -ForegroundColor DarkGray
  }
}

Write-Host "[6/8] 规范化 generated_config.cmake（目标/宏/地址）" -ForegroundColor Cyan
$generated = Join-Path $client 'windows\flutter\ephemeral\generated_config.cmake'
if (-not (Test-Path $generated)) {
  throw "缺少 $generated。请先执行一次 `flutter build windows --config-only`（或任意一次 Flutter 构建）让它生成，再重跑本脚本。"
}
# 该文件会被 flutter test / flutter run 覆写（例如把 FLUTTER_TARGET 指到临时 listener.dart），
# 因此每次构建都强制改回正式入口，否则 assemble 会去读已被清理的临时文件。
$cfg = Get-Content -LiteralPath $generated -Raw
$dropKeys = @('FLUTTER_TARGET=', 'DART_DEFINES=', 'TRACK_WIDGET_CREATION=', 'TREE_SHAKE_ICONS=')
$lines = @($cfg -split "`r?`n" | Where-Object { $l = $_; -not ($dropKeys | Where-Object { $l -match [regex]::Escape($_) }) })
$mainDart = (Join-Path $client 'lib\main.dart') -replace '\\', '/'
$inject = @("  `"FLUTTER_TARGET=$mainDart`"", '  "TRACK_WIDGET_CREATION=false"', '  "TREE_SHAKE_ICONS=false"')
if ($ApiBaseUrl) {
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("ZFVOICE_API_BASE_URL=$ApiBaseUrl"))
  $inject += "  `"DART_DEFINES=$b64`""
}
$anchorIndex = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
  if ($lines[$i] -match 'PACKAGE_CONFIG=') { $anchorIndex = $i; break }
}
if ($anchorIndex -lt 0) { throw '生成配置缺少 PACKAGE_CONFIG 行，无法注入构建参数' }
$lines = @($lines[0..$anchorIndex]) + $inject + @($lines[($anchorIndex + 1)..($lines.Count - 1)])
Set-Content -LiteralPath $generated -Value ($lines -join "`r`n") -NoNewline -Encoding utf8
Write-Host ("  → FLUTTER_TARGET=lib/main.dart，宏 TRACK_WIDGET_CREATION=false，DART_DEFINES=" + ($(if ($ApiBaseUrl) { 'ZFVOICE_API_BASE_URL 已注入' } else { '沿用原值' }))) -ForegroundColor DarkGray

Write-Host "[7/8] CMake 配置 + flutter_assemble" -ForegroundColor Cyan
$configure = "call `"$vcvars`" >nul && `"$cmake`" -S `"$client\windows`" -B `"$buildDir`" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_MAKE_PROGRAM=`"$ninja`" -DCMAKE_CXX_COMPILER=cl -DCMAKE_C_COMPILER=cl"
cmd /c $configure
if ($LASTEXITCODE -ne 0) { throw 'CMake 配置失败' }
cmd /c "call `"$vcvars`" >nul && `"$cmake`" --build `"$buildDir`" --target flutter_assemble"
if ($LASTEXITCODE -ne 0) { throw 'flutter_assemble 失败' }

Write-Host "[8/8] 编译安装" -ForegroundColor Cyan
# Flutter 的 install 规则会无条件安装 ../native_assets/windows（部分依赖组合下该目录不会被创建），
# 先兜底建空目录，避免 file INSTALL cannot find 失败。
$nativeAssets = Join-Path $client 'build\native_assets\windows'
if (-not (Test-Path -LiteralPath $nativeAssets)) {
  New-Item -ItemType Directory -Force -Path $nativeAssets | Out-Null
}
cmd /c "call `"$vcvars`" >nul && `"$cmake`" --build `"$buildDir`" --target install -- -j $Jobs"
if ($LASTEXITCODE -ne 0) { throw '编译失败' }

Pop-Location

$exe = Join-Path $buildDir 'runner\zfvoice_client.exe'
Write-Host "编译完成：$exe" -ForegroundColor Green

if (-not $SkipDistSync) {
  $target = if ($DistDir) { $DistDir } else { Join-Path $repo 'dist\ZFVoice-Windows-Cloud' }
  if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $target | Out-Null
  Copy-Item -Path (Join-Path $buildDir 'runner\*') -Destination $target -Recurse -Force
  foreach ($junk in @('CMakeFiles', 'cmake_install.cmake')) {
    $p = Join-Path $target $junk
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force }
  }
  $stat = Get-ChildItem -LiteralPath $target -Recurse -File | Measure-Object -Property Length -Sum
  Write-Host ("产物已同步：{0}（{1} 个文件，{2:N1} MB）" -f $target, $stat.Count, ($stat.Sum / 1MB)) -ForegroundColor Green
}