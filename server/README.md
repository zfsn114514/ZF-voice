# ZFVoice Go Host Service

这是新项目的 Go 自托管主机服务基础工程，不是旧版 Node 启动器的直接移植。

## 当前实现

- 标准库 HTTP 服务。
- 仅监听本机回环地址，默认 `127.0.0.1:17890`；程序会拒绝公网或局域网绑定。
- `GET /healthz`：返回服务健康状态、版本和 UTC 时间。
- `GET /readyz`：返回当前就绪状态。
- 收到 SIGINT / SIGTERM 时执行优雅关闭。
- 无第三方 Go 依赖。

## 本地运行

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

**安全边界：** 当前只实现不包含敏感数据的本机健康检查。尚未实现管理 API、Windows Service 安装、LiveKit 进程管理或远程控制。公网/LAN 监听被程序主动拒绝。

## 后续实现顺序

1. Windows Service 生命周期与受控子进程管理。
2. 本机 IPC 身份验证和权限边界。
3. LiveKit 安装、配置、启动、停止、健康检查和崩溃恢复。
4. 服务器注册、心跳和服务端权限策略。
5. 资源指标、配额和运维面板接口。
