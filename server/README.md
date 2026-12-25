# ZFVoice Go 自托管主机服务

这是新项目的 Go 自托管主机服务，不是旧版 Node 启动器的直接移植。

## 当前已实现

- 基于 Go 标准库的本机 HTTP 管理服务。
- 默认只监听本机回环地址 `127.0.0.1:17890`，拒绝公网或局域网监听。
- `GET /healthz`：返回健康状态、版本和 UTC 时间。
- `GET /readyz`：返回当前就绪状态。
- 收到停止信号时执行优雅关闭。
- Windows Service 基础集成：安装、卸载、启动、停止、重启和状态查询。
- Windows 服务默认配置为自动启动。
- Windows Service 收到停止请求时，会取消服务上下文并等待 HTTP 服务优雅关闭。
- 已锁定并核验 LiveKit Server v1.14.1 Windows AMD64 官方发行资产的 SHA-256；下载和安全安装器正在实现中。

## 本地开发运行

需要 Go 1.23 或更新版本：

```bash
go test ./...
go run ./cmd/zfvoice-server
```

然后访问 `http://127.0.0.1:17890/healthz`。

可以更改端口，但必须继续绑定回环地址：

```bash
ZFVOICE_LISTEN_ADDR=127.0.0.1:17891 go run ./cmd/zfvoice-server
go run ./cmd/zfvoice-server -listen 127.0.0.1:17891
```

## Windows 服务操作

请先将程序构建为 Windows 可执行文件。安装和卸载服务需要管理员权限。

在程序所在目录打开终端，执行：

```powershell
.zfvoice-server.exe service install
.zfvoice-server.exe service start
.zfvoice-server.exe service status
.zfvoice-server.exe service stop
.zfvoice-server.exe service restart
.zfvoice-server.exe service uninstall
```

服务名称为 `ZFVoiceHost`，显示名称为“ZFVoice 主机服务”，安装后默认随 Windows 自动启动。

## 当前安全边界与限制

- 管理 HTTP API 仅监听本机回环地址，尚未实现管理 API 的身份验证和 IPC 授权协议。
- 当前 Windows Service 只托管 Go HTTP 服务，尚未接管 LiveKit 子进程。
- 尚未实现异常退出恢复策略、Windows 事件日志、DPAPI Secret 存储、安装包提权界面和升级回滚。
- 服务管理命令需要管理员权限；目前没有图形化服务管理 UI。
- 不要将本机监听地址改为公网或局域网地址。

## 后续实现顺序

1. 本机 IPC 身份验证、请求授权和防重放。
2. LiveKit 安全下载、版本校验、配置生成、进程托管、健康检查和崩溃恢复。
3. Windows 服务恢复策略、事件日志、受保护 Secret 存储和安装器。
4. 服务器注册、心跳和服务器级权限策略。
5. CPU、内存、磁盘、带宽指标、配额和服主仪表盘接口。
