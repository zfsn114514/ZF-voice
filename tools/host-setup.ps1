#Requires -Version 5.1
<#
.SYNOPSIS
  一次性把 ZFVoice 主机接上控制平面：登录 → 创建/复用服务器 → 绑定 LiveKit 地址 → 建默认频道 → 可选安装 Windows 服务。

.DESCRIPTION
  需要 Node 或系统自带 PowerShell 即可运行，不依赖额外模块。
  服务器创建后返回的一次性 enrollment token 会写入 -StateFile，供主机服务首次注册使用。

.EXAMPLE
  .\tools\host-setup.ps1 -Username zfsn -InstallService
#>
[CmdletBinding()]
param(
  [string]$ControlPlane = 'https://zfvoice-control-plane.zfsn114514.workers.dev',
  [Parameter(Mandatory = $true)][string]$Username,
  [string]$Password,
  [string]$LiveKitUrl = 'wss://voice.zfsnnb.dpdns.org',
  [string]$ServerName = 'ZF Voice 主机',
  [string]$ChannelName = '大厅',
  [string]$StateFile,
  [switch]$InstallService,
  [string]$ServerExe
)

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $StateFile) { $StateFile = Join-Path $scriptRoot '..\dist\host-setup.json' }
if (-not $ServerExe) { $ServerExe = Join-Path $scriptRoot '..\dist\zfvoice-server.exe' }

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function New-UuidV7 {
  $ms = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $bytes = New-Object byte[] 16
  $msBytes = [BitConverter]::GetBytes([int64]$ms)
  [Array]::Reverse($msBytes)
  [Array]::Copy($msBytes, 2, $bytes, 0, 6)
  $rand = New-Object byte[] 10
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rand)
  [Array]::Copy($rand, 0, $bytes, 6, 10)
  $bytes[6] = ($bytes[6] -band 0x0F) -bor 0x70
  $bytes[8] = ($bytes[8] -band 0x3F) -bor 0x80
  $hex = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''
  return "$($hex.Substring(0,8))-$($hex.Substring(8,4))-$($hex.Substring(12,4))-$($hex.Substring(16,4))-$($hex.Substring(20,12))"
}

function Invoke-Api {
  param(
    [string]$Method,
    [string]$Path,
    $Body,
    [string]$Token,
    [switch]$Idempotent
  )
  $headers = @{ 'Content-Type' = 'application/json' }
  if ($Token) { $headers['Authorization'] = "Bearer $Token" }
  if ($Idempotent) { $headers['Idempotency-Key'] = New-UuidV7 }
  $args = @{
    Uri         = "$ControlPlane$Path"
    Method      = $Method
    Headers     = $headers
    TimeoutSec  = 30
  }
  if ($null -ne $Body) { $args['Body'] = ([Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 6 -Compress))) }
  try {
    return Invoke-RestMethod @args
  } catch {
    $detail = $_.ErrorDetails.Message
    throw ("$Method $Path 失败：HTTP " + [int]$_.Exception.Response.StatusCode + " $detail")
  }
}

$controlPlaneTrim = $ControlPlane.TrimEnd('/')
$ControlPlane = $controlPlaneTrim

if (-not $Password) {
  $secure = Read-Host -AsSecureString "请输入 $Username 的密码"
  $Password = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
}

Write-Host "→ 登录控制平面 $ControlPlane" -ForegroundColor Cyan
$login = Invoke-Api -Method POST -Path '/v1/auth/login' -Idempotent -Body @{ username = $Username; password = $Password }
$token = $login.sessionToken
if (-not $token) { throw '登录响应缺少 sessionToken' }
Write-Host ("  已登录：" + $login.user.displayName + " (" + $login.user.username + ")") -ForegroundColor Green

$state = $null
if (Test-Path -LiteralPath $StateFile) {
  try { $state = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } catch { $state = $null }
}

$serverId = $null
$enrollment = $null
if ($state -and $state.serverId) {
  $serverId = $state.serverId
  $enrollment = $state.enrollmentToken
  Write-Host "  复用已记录的服务器 $serverId" -ForegroundColor Yellow
}

if (-not $serverId) {
  Write-Host "→ 创建服务器「$ServerName」" -ForegroundColor Cyan
  try {
    $created = Invoke-Api -Method POST -Path '/v1/servers' -Token $token -Idempotent -Body @{ name = $ServerName; description = 'ZFVoice 自托管主机'; region = 'cn' }
  } catch {
    throw "创建服务器失败（一个账号只能拥有一个服务器；如果已在客户端创建过，请手动把 serverId 写入 $StateFile）：$($_.Exception.Message)"
  }
  $serverId = $created.server.serverId
  $enrollment = $created.enrollmentToken
  Write-Host "  服务器已创建：$serverId" -ForegroundColor Green
}

Write-Host "→ 绑定媒体节点 $LiveKitUrl" -ForegroundColor Cyan
Invoke-Api -Method PATCH -Path "/v1/servers/$serverId" -Token $token -Body @{ livekitUrl = $LiveKitUrl } | Out-Null

Write-Host "→ 检查频道" -ForegroundColor Cyan
$channels = Invoke-Api -Method GET -Path "/v1/servers/$serverId/channels" -Token $token
$list = @($channels.items)
$channelId = $null
if ($list.Count -gt 0) {
  $channelId = $list[0].channelId
  Write-Host ("  已有频道：" + ($list | ForEach-Object { $_.name }) -join ', ') -ForegroundColor Yellow
} else {
  $ch = Invoke-Api -Method POST -Path "/v1/servers/$serverId/channels" -Token $token -Idempotent -Body @{ name = $ChannelName }
  $channelId = $ch.channelId; if (-not $channelId -and $ch.channel) { $channelId = $ch.channel.channelId }
  Write-Host "  频道已创建：$ChannelName ($channelId)" -ForegroundColor Green
}

$stateDir = Split-Path -Parent $StateFile
if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
@{
  controlPlane    = $ControlPlane
  username        = $login.user.username
  accountId       = $login.user.userId
  serverId        = $serverId
  channelId       = $channelId
  livekitUrl      = $LiveKitUrl
  enrollmentToken = $enrollment
  savedAt         = (Get-Date).ToString('o')
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $StateFile -Encoding UTF8
Write-Host "  状态已写入 $StateFile" -ForegroundColor Green

if ($InstallService) {
  if (-not $enrollment) {
    throw '缺少 enrollment token：服务器此前已注册过。请先在控制台用「"zfvoice-server.exe service uninstall"」清除旧主机凭据，或在客户端轮换主机令牌后重试。'
  }
  if (-not (Test-Path -LiteralPath $ServerExe)) { throw "找不到主机服务程序：$ServerExe" }
  $svc = 'ZFVoiceHost'
  Write-Host "→ 安装 Windows 服务 $svc（LocalSystem，自动启动）" -ForegroundColor Cyan
  & $ServerExe service install
  if ($LASTEXITCODE -ne 0) { throw "service install 退出码 $LASTEXITCODE" }

  $envPairs = @(
    "ZFVOICE_CONTROL_PLANE_URL=$ControlPlane",
    "ZFVOICE_ENROLLMENT_TOKEN=$enrollment",
    "ZFVOICE_LIVEKIT_URL=$LiveKitUrl",
    'ZFVOICE_LIVEKIT_EXTERNAL=1'
  )
  New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$svc" -Name Environment -PropertyType MultiString -Value $envPairs -Force | Out-Null
  & $ServerExe service start
  Start-Sleep -Seconds 6
  Write-Host "→ 主机状态" -ForegroundColor Cyan
  & $ServerExe status
}

Write-Host ''
Write-Host '完成。媒体节点：' -NoNewline -ForegroundColor Green
Write-Host $LiveKitUrl
Write-Host '用交付的 zfvoice_client.exe 以同一个账号登录，即可看到服务器与频道。' -ForegroundColor Green