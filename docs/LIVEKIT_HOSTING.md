# LiveKit 自托管节点运行规范

本文记录 ZFVoice 自托管节点采用的 LiveKit Server 版本、网络端口和当前部署边界。配置值以 LiveKit 官方 v1.14.1 配置样例和自托管文档为准；实际生成配置前仍需在目标 Windows 主机上做端到端验证。

## 版本与发行资产

当前锁定的首个 Windows x64 测试版本：

- LiveKit Server：`v1.14.1`
- 平台：Windows AMD64
- 官方资产：`livekit_1.14.1_windows_amd64.zip`
- 下载地址：`https://github.com/livekit/livekit/releases/download/v1.14.1/livekit_1.14.1_windows_amd64.zip`
- GitHub Release API 公布的资产 SHA-256：`e97e314cde8907ed0a99aebca43f569f9e1ddb0a04e995c37bd04c4acf202734`

安装器必须先校验整个发行压缩包的 SHA-256，再提取指定可执行文件。不得使用未固定版本的 latest 下载链接，也不得在原地覆盖正在运行的版本。版本升级应安装到新的版本目录，验证成功后再切换活动版本。

## 网络端口

| 用途 | 协议/端口 | 暴露方式 | 说明 |
|---|---|---|---|
| LiveKit API / WebSocket | TCP 7880 | 仅内网监听，由 TLS 反向代理对外提供 WSS | 不应直接把明文 API 端口暴露到公网 |
| WebRTC ICE 媒体 | UDP 50000–60000 | 公网入站并转发到主机 | 默认 UDP 媒体端口范围 |
| WebRTC ICE/TCP fallback | TCP 7881 | 公网入站并直接到达主机 | 不能放在 HTTP 负载均衡器或 TLS 终止代理后面 |
| TURN | 不启用 | 不开放 TURN 端口 | 当前版本明确不部署 TURN |

- UDP 是首选媒体传输。
- 当 UDP 不可用时，客户端可尝试 ICE/TCP。
- LiveKit 的连接文档还列出 TURN 作为其他部署方式的回退路径；ZFVoice 当前不配置 TURN，因此不能宣称在所有 NAT、防火墙和运营商网络下都能连接。
- 不要把 Cloudflare Tunnel 当作普通 UDP 媒体转发通道。
- 服主需要在路由器和主机防火墙中开放、转发相应端口。若主机处于 CGNAT 且没有可用公网入站路径，当前无 TURN 架构不能保证外部用户接入。

## 首版配置原则

- API 端口默认使用 7880，生产环境由 TLS 反向代理终止 TLS。
- RTC UDP 范围使用 50000–60000。
- RTC TCP fallback 使用 7881，并保持启用。
- TURN 明确关闭，不生成 TURN 地址或凭证。
- LiveKit API key/secret 必须由安装流程生成，禁止写入仓库、日志或前端资源。
- 配置文件及密钥需要限制为服务账户和管理员可读；在 Windows 上完成 ACL 设计之前，不应把生产密钥写入普通用户可读目录。
- LiveKit v1.14.1 自带健康检查：对 API 端口发送 `GET /`，节点统计数据足够新鲜时返回 HTTP 200；数据超过约 4 秒未更新时返回 HTTP 406。不能把 TCP 端口可连接或 Go 主机服务的 `/healthz` 当作 LiveKit 就绪。

## 进程托管要求

Go Windows Service 是 supervisor，LiveKit Server 作为独立子进程运行。实现时必须覆盖：

1. 安装前校验平台、版本和发行资产摘要。
2. 安装到版本隔离目录，校验压缩包后安全提取。
3. 使用受保护的配置文件和密钥。
4. 启动时记录 PID、启动时间和版本；避免重复启动。
5. Windows 进程管理器已将 LiveKit 进程加入 Job Object，并启用 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`；停止时终止整个 Job，避免正常情况下遗留子进程。若宿主进程受外层 Job 限制且系统不允许嵌套分配，启动会失败并清理已启动的 LiveKit 进程。当前尚未实现 LiveKit 应用层优雅关闭，停止策略仍为强制终止。
6. 监控进程退出，并通过 LiveKit `GET /` 健康接口确认节点就绪，区分“进程活着”与“服务已就绪”。
7. 崩溃后使用有上限的指数退避，避免快速重启风暴。
8. 保留可诊断日志并进行大小轮转。
9. 升级时保留旧版本；新版本启动失败时回滚到上一可用版本。

## 官方参考

- LiveKit 发行页：`https://github.com/livekit/livekit/releases`
- LiveKit 自托管端口说明：`https://docs.livekit.io/transport/self-hosting/ports-firewall/`
- LiveKit 官方配置样例：`https://github.com/livekit/livekit/blob/v1.14.1/config-sample.yaml`
- LiveKit v1.14.1 健康检查实现：`https://github.com/livekit/livekit/blob/v1.14.1/pkg/service/server.go`
- LiveKit 连接与传输回退说明：`https://docs.livekit.io/intro/basics/connect/`
