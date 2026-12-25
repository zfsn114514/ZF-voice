# ZFVoice Go 自托管主机服务

这是新项目的 Go 自托管主机服务，不是旧版 Node 启动器的直接移植。

## 当前已实现

- 基于 Go 标准库的本机 HTTP 管理服务。
- 默认只监听本机回环地址 `127.0.0.1:17890`，拒绝公网或局域网监听。
- `GET /healthz`：返回健康状态、版本和 UTC 时间。
- `GET /readyz`：返回本机管理 API 的就绪状态；当前不代表 LiveKit 媒体服务已经就绪，LiveKit 独立状态接口仍待实现。
- 收到停止信号时执行优雅关闭。
- Windows Service 基础集成：安装、卸载、启动、停止、重启和状态查询。
- Windows 服务默认配置为自动启动。
- Windows Service 收到停止请求时，会取消服务上下文并等待 HTTP 服务优雅关闭。
- Windows 服务异常退出恢复策略：依次延迟 10 秒、30 秒、60 秒重启，后续不再自动重启；手动停止不会触发恢复。
- LiveKit v1.14.1 Windows AMD64 官方发行资产已固定版本与 SHA-256；安装器会先校验整个 ZIP，再安全提取指定可执行文件。
- LiveKit 子进程管理器已实现：启动、状态查询、停止、日志输出和单备份日志轮转；Windows 使用 Job Object 管理进程树，关闭 Job 时自动清理其子进程。
- LiveKit supervisor 已接入 Windows 主机服务：服务启动时检查固定版本，缺失时下载并校验官方发行包；读取或首次生成 DPAPI 保护的 API 凭据，写入受限目录中的配置文件，启动 LiveKit 并等待健康探测，异常退出后按上限执行指数退避重启。
- LiveKit 配置生成器可生成随机 API key/secret，并渲染当前单节点、无 TURN 的端口配置；它只返回配置内容，不会擅自将密钥写入磁盘。
- Windows DPAPI 加解密与密钥持久化已实现并接入服务启动：密钥使用 LocalSystem 用户范围 DPAPI 保护，密文原子写入 ProgramData 下的专用目录；目录创建时显式设置仅 SYSTEM 与 Administrators 可访问的受保护 DACL，读取时会核验目录所有者、DACL、ACE 类型、SID 和权限掩码。LiveKit YAML 与日志也保存在该受限目录内。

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
.\\zfvoice-server.exe service install
.zfvoice-server.exe service start
.zfvoice-server.exe service status
.zfvoice-server.exe service stop
.zfvoice-server.exe service restart
.zfvoice-server.exe service uninstall
```

服务名称为 `ZFVoiceHost`，显示名称为“ZFVoice 主机服务”，安装后默认随 Windows 自动启动。

## 当前安全边界与限制

- 管理 HTTP API 仅监听本机回环地址，尚未实现管理 API 的身份验证和 IPC 授权协议。
- LiveKit 安装、进程监管和健康探测已接入 Windows 主机服务生命周期；首次启动需要访问 GitHub 下载固定版本的 LiveKit。
- Windows 已使用 Job Object 终止 LiveKit 进程树；尚未实现 LiveKit 应用层优雅关闭。若宿主环境不允许将子进程加入 Job Object，LiveKit 启动将失败，而不会降级为可能遗留进程的模式。
- LiveKit v1.14.1 `GET /` 就绪探测（HTTP 200 表示节点就绪，非 200 视为未就绪）已接入 supervisor；服务启动和真实网络环境仍需在目标 Windows 主机验收。
- LiveKit supervisor 在应用内最多执行 5 次指数退避重启；Windows 服务管理器另有 3 次递增延迟恢复，随后停止自动重启。两层策略仍需在真实 Windows 主机验收。
- 尚未实现 Windows 事件日志、安装包提权界面和升级回滚。
- 服务管理命令需要管理员权限；目前没有图形化服务管理 UI。
- 不要将本机监听地址改为公网或局域网地址。

## 后续实现顺序

1. 本机 IPC 身份验证、请求授权和防重放。
2. 为 LiveKit 启动状态增加服务 API 状态上报，并验证 Windows 服务恢复策略。
3. 在真实 Windows 主机验证 DPAPI/ACL、LiveKit 首次下载、端口放行和公网连通性。
4. 完善并验收 Windows 服务恢复策略、事件日志、图形化安装器和升级回滚。
5. 服务器注册、心跳和服务器级权限策略。
6. CPU、内存、磁盘、带宽指标、配额和服主仪表盘接口。


Windows 服务身份：安装时显式配置为 `LocalSystem`。DPAPI 当前使用用户范围保护，因此密钥只能由该服务身份解密；管理 UI 不应直接读取或解密服务密钥，后续通过受认证的本机 IPC 请求服务完成配置操作。


### LiveKit 发行版安装器

- 已加入 LiveKit Server `v1.14.1` Windows AMD64 固定版本安装器：下载官方 ZIP 后先验证 SHA-256，再仅提取 `livekit-server.exe` 到独立版本目录。
- 下载体积、可执行文件解压体积均有限制；拒绝非 HTTPS 地址、摘要不匹配、重复版本目录和重复可执行文件条目。
- Windows Service runtime 会在首次启动时调用安装器下载并部署固定版本；目前尚无图形化安装向导，也尚未完成真实 Windows 主机的网络/防火墙端到端部署验证。
