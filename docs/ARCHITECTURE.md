# ZFVoice — 目标架构

**状态：** 根据已确认的产品决策制定的目标架构。所有仍需验证的事项，必须在正式发布前通过原型或测试证明。

## 1. 系统概览

ZFVoice 由三个相互协作的平面组成：

1. **客户端平面：** Flutter Windows、Android 应用，以及可互通的 Web 客户端。
2. **控制平面：** Cloudflare Workers + D1，负责身份、授权、服务器发现和目录元数据。
3. **媒体与托管平面：** 每位服主的 Windows 服务器运行 Go 管理服务和 LiveKit SFU。

逻辑拓扑：

```
Web 客户端 ───────────────┐
Flutter Windows 客户端 ──┼── HTTPS 控制 API ── Cloudflare Workers ── D1
Flutter Android 客户端 ──┘

Web / Windows / Android 客户端
         │
         └──── 直接 WSS + 媒体连接 ──── LiveKit SFU
                                           │
                                      服主的 Windows 电脑
                                           │
                                      Go Windows 服务
                                           │
                                      本地配置与状态
```

该图展示的是逻辑边界。具体端点和认证握手流程仍需验证。

## 2. 控制平面与媒体平面

### 控制平面

Cloudflare Workers + D1 负责：

- 账户身份和 OAuth。
- 服务器注册、发现与目录。
- 频道目录和访问元数据。
- 服务器心跳与在线状态。
- 权限校验和短期 LiveKit 凭证签发。
- 跨服务器直播广场元数据。
- 用户资料同步。

Cloudflare 不承载实时媒体流量。

### 媒体平面

每个自托管服务器运行一个独立的 LiveKit SFU。Web、Windows 和 Android 客户端从控制平面获取服务器地址及短期凭证，然后直接连接对应 SFU。

旧版 Cloudflare SFU 和 Mesh 点对点媒体链路不属于新项目的目标生产架构。

## 3. Windows 主机进程

Windows 安装包包含：

- Flutter 桌面客户端及管理界面。
- 安装为 Windows Service 的 Go 控制与管理服务。
- LiveKit 服务端程序及受管理的配置。
- 必要的本地状态和配置目录。

Go 服务负责进程生命周期、健康检查、配置校验、服务器注册、心跳和资源上报。LiveKit 作为独立子进程运行，并由 Go 服务监管。

管理界面通过受限的本地接口与 Go 服务通信。默认不得将该接口暴露到公网。管理操作走仅允许 LocalSystem 与 Administrators（且令牌已提权）访问的 Windows Named Pipe IPC，HTTP 仅保留回环只读健康检查；详见 [ADR-0001](architecture/decisions/0001-local-management-ipc.md)。主机与 LiveKit 的五维状态通过受保护 IPC 的 `host.status`、`livekit.status` 上报，详见 [ADR-0002](architecture/decisions/0002-host-livekit-status-api.md)。

Windows 服务必须满足：

- 随 Windows 自动启动。
- 不依赖交互式用户会话。
- 关闭管理界面后仍持续运行。
- 支持受控启动、停止、重启和卸载。
- 子进程异常退出后，按照有上限的恢复策略重新启动。
- 软件升级时保留配置和用户数据。

IPC 身份验证与权限边界已确定（见 [ADR-0001](architecture/decisions/0001-local-management-ipc.md)）：Named Pipe 受保护 DACL + 令牌模拟核验 + 每连接会话/序列号/时间戳防重放。Windows 安装程序、非提权管理界面的 UAC 提权交互及升级回滚机制仍待实现与验证。

## 4. 直连网络策略

当前网络策略：

- UDP 优先。
- 使用 ICE/STUN 进行候选地址发现和连通性检查。
- 在支持的情况下提供 TCP 回退。
- 当前版本不使用 TURN。

该策略无法保证所有 NAT 和防火墙环境都能连接。对称型 NAT、部分运营商级 NAT（CGNAT）以及限制严格的企业网络可能阻止直连。客户端应尽可能区分服务器发现、信令和媒体连接失败。

不要假设 Cloudflare Tunnel 可以转发普通 UDP 媒体流量。除非明确验证了特定传输方式，否则不要将需要直接承载 LiveKit 媒体的域名设置为 Cloudflare 代理模式。

## 5. LiveKit 部署拓扑

每位服主拥有独立的 LiveKit 部署和凭证。控制平面签发与对应服务器、房间和权限范围绑定的短期客户端凭证。

生产配置必须验证：

- WSS/API 端点和 TLS 终止方式。
- UDP 媒体端口配置。
- ICE/TCP 回退配置。
- 直连媒体所需的 DNS 和公网解析行为。
- IPv4、IPv6 可达性。
- 路由器端口转发和防火墙规则。
- 凭证轮换与服务器身份。

历史讨论中的端口建议不能作为最终依据。必须根据实际选定的 LiveKit 版本及集成测试确定端口映射。

## 6. 授权边界

所有权限必须由服务端执行校验。

- 一个用户最多拥有一个服务器。
- 服主只能管理自己的服务器。
- 服务器管理员只能拥有明确授予的服务器级权限。
- 频道权限必须隶属于其所属服务器。
- 访客可以加入公开频道，但不能管理服务器或频道。
- LiveKit Token 必须短期有效，并遵循最小权限原则。

控制平面的目录信息本身不代表用户拥有访问权限。所有敏感操作都必须重新验证身份和权限。

## 7. 数据归属

最终存储划分、唯一约束与字段映射见 [DATA_MODEL.md](DATA_MODEL.md)（ADR-0004）；D1 远端执行、服务器本地存储与文件存储的联调及保留/删除验收仍待后续任务验证。

预计分类如下：

- **D1：** 全局账户身份、OAuth 关联、服务器目录、公开元数据、心跳状态和跨服务器直播目录。
- **服务器本地存储：** 服务器配置、本地运行状态，以及必须由服主掌控的数据。
- **文件/对象存储：** 上传附件和其他大型二进制对象，具体方案需结合旧版行为审计和新存储设计确定。

实现前必须明确每类数据的保留、备份、删除、迁移和离线行为。不能把旧版内存消息缓冲区描述成持久化聊天记录。

### 大型聊天附件

单个附件的目标上限为 **5 GB（5,000,000,000 字节）**。新项目不再沿用旧版 8 MiB 限制。

- 默认由服主自托管服务器承担附件数据面；文件字节写入服主配置的数据卷，不存入 D1 或 KV。
- 客户端从控制平面获取短期、单用途上传授权，然后通过 HTTPS 直接上传到所属服务器。控制平面不得代理文件正文。
- 使用可断点续传的分块上传会话，限制分块大小，逐块校验，最终校验文件总大小和完整文件 SHA-256。
- 分块必须流式写入临时文件，不得将 5 GB 文件整体载入内存。只有校验成功后才能通过原子移动/提交完成文件。
- 支持中断后续传、过期临时文件清理、HTTP Range 下载，以及逐文件权限校验。
- 在服务器权威聊天数据中保存附件元数据，包括服务器、频道、上传者、文件名、MIME 类型、大小、校验和、存储键及时间戳。
- 实施服务器存储配额和可配置的上传/下载带宽限制。向用户展示剩余空间，并提供明确的配额错误提示。
- 不得通过 Cloudflare Workers、Cloudflare Tunnel 或 Cloudflare KV 中转数 GB 的请求正文。如果本版本无法直连服主主机，必须明确报告上传失败，不得静默切换到不兼容的中继方案。
- 每次上传、续传和下载都必须重新检查频道成员关系、可见性及服务器级权限。

具体分块大小、默认存储配额，以及是否支持可选的 S3 兼容后端，仍需在实现阶段验证。

## 8. 客户端互通

所有客户端必须统一以下协议：

- 账户与身份模型。
- 服务器发现响应。
- 频道标识符和授权语义。
- LiveKit 房间命名及 Token 权限。
- 聊天和文件元数据格式。
- 直播目录结构。
- 版本与能力协商机制。

Flutter 和 Web 可以使用不同的 UI 实现，但必须共享有文档记录的协议契约。跨平台 API 契约 v1 已冻结于 [API_CONTRACT.md](API_CONTRACT.md)（机器可读定义位于 `docs/contracts/`，见 ADR-0003）；现有 Web 客户端必须有计划地迁移，不能继续悄悄使用旧媒体链路。

## 9. 可观测性与运维

Go 服务应提供经过身份验证的本地健康和指标数据，包括：

- 进程状态。
- 在线用户和活动房间。
- CPU、内存和网络吞吐量。
- LiveKit 进程健康状态。
- 服务器注册和心跳状态。

控制平面应将心跳过期的服务器标记为离线，并允许服务器恢复后重新上线。不得向未认证用户暴露服主的私有主机指标或本地管理 API。

## 10. 架构决策记录

重要技术决策记录在 `docs/architecture/decisions/`：

- [ADR-0001：本机管理接口认证与 IPC 安全边界](architecture/decisions/0001-local-management-ipc.md)（已接受，A-01）
- [ADR-0002：主机与 LiveKit 状态通过受保护 IPC 按五个独立维度上报](architecture/decisions/0002-host-livekit-status-api.md)（已接受，A-02）
- [ADR-0003：跨平台 API 契约冻结与兼容策略](architecture/decisions/0003-api-contract.md)（已接受，B-01；权威契约见 [API_CONTRACT.md](API_CONTRACT.md)）
- [ADR-0004：D1 控制平面数据归属与跨服务器约束](architecture/decisions/0004-d1-data-model.md)（已接受，B-02）
- [ADR-0005：Windows 服务运行基础（事件日志、SCM 恢复、有序停止与防火墙清单）](architecture/decisions/0005-windows-service-runtime.md)（已接受，A-03 工程化部分）
- [ADR-0006：服主主机侧 5 GB 分块上传与 Range 下载引擎](architecture/decisions/0006-host-file-transfer.md)（已接受，E-01/E-02）
- [ADR-0007：Go 主机的控制平面注册、心跳客户端与凭据持久化](architecture/decisions/0007-host-controlplane-registration.md)（已接受，C-03）
- [ADR-0008：Flutter 客户端实时语音集成与 LiveKit SDK 版本锁定](architecture/decisions/0008-flutter-livekit-client.md)（已接受，D-01/D-03 客户端连接层）

后续需要记录的领域包括：

- Windows 服务封装方式与 IPC。
- LiveKit 端口和 TLS 拓扑。
- D1 与服务器本地数据的归属。
- OAuth 账户关联与迁移。
- 聊天历史和附件持久化。
- Android 后台媒体行为。
