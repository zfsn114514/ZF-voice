# ADR-0006：服主主机侧 5 GB 分块上传与 Range 下载引擎

- 状态：已提议（核心存储/策略引擎、主机 HTTPS 数据面、带宽整形、按维度请求级限流、启动存储对账与主机本地验签的下载/删除令牌、Flutter 下载/删除接入已落地并有单元测试；真实网络与真实 5 GB 传输验收仍待后续任务）
- 关联任务：E-02（5 GB 分块上传与续传）、E-03（附件下载、Range 与删除）
- 前置决策：[ADR-0001](0001-local-management-ipc.md)、[ADR-0002](0002-host-livekit-status-api.md)、[ADR-0003](0003-api-contract.md)、[ADR-0004](0004-d1-data-model.md)
- 实现位置：`server/internal/filetransfer`（Go 1.23，仅标准库）

## 背景

`docs/DEVELOPMENT_SPEC.md §8`、`docs/ARCHITECTURE.md §7` 与 `docs/MIGRATION_AUDIT.md §10.2/§12` 要求：单个聊天附件上限为十进制 **5,000,000,000 字节**（取代旧版 8 MiB）；附件字节由客户端直连服主主机 HTTPS 传输，不得经 Cloudflare Worker/Tunnel/KV 代理或整体载入内存；必须支持可续传分块、逐块与整文件 SHA-256 校验、原子提交、HTTP 单 Range 下载、过期清理与逐次权限/配额校验，且不得缩减旧版 MIME/扩展名白名单。

本任务仅交付可注入根目录、时钟、权限/配额回调与 MIME 校验器的核心引擎及单元测试；**不接入任何网络监听**。

## 决策

### 1. 错误与契约码映射

- 导出 `Error{Code, Message, cause}`、哨兵错误（`ErrForbidden`、`ErrNotFound`、`ErrConflict`、`ErrPayloadTooLarge`、`ErrPreconditionFailed`、`ErrExpired`、`ErrRangeNotSatisfiable`、`ErrQuotaExceeded`、`ErrUnsupportedMediaType`、`ErrValidationError`、`ErrInternal`）与 `CodeOf(err)`；`errors.Is` 按 `Code` 匹配。
- `Error()` 只输出固定脱敏消息，底层原因（磁盘路径、校验器细节）仅通过 `Unwrap` 供服务端日志使用，不进入客户端错误信封。
- 典型映射：权限回调拒绝 → `forbidden`；不存在/已删除/无效 ID → `not_found`；状态/重复块摘要冲突 → `conflict`；MIME/扩展名拒绝 → `unsupported_media_type`；文件名/索引/参数格式错误 → `validation_error`；单块超长、索引越界、超过 5 GB 或块数上限 → `payload_too_large`；未传完/总数或整文件摘要不匹配 → `precondition_failed`；过期会话 → `expired`；非法/多段 Range → `range_not_satisfiable`；配额回调拒绝 → `quota_exceeded`；磁盘/IO/状态损坏 → `internal_error`。

### 2. 存储布局与可恢复性

- `<root>/uploads/<uploadSessionId>/session.json`：自描述会话状态（`formatVersion: 1`、会话字段、状态、分块记录、已上传字节、预留配额、提交结果）；`<root>/uploads/<uploadSessionId>/chunks/<index>.chunk`：已验证分块；`assemble.tmp`：完成阶段暂存文件。
- `<root>/objects/<attachmentId>`：已提交附件字节；`<root>/metadata/<attachmentId>.json`：主机侧附件元数据（含内部 `storageKey`，不进入任何客户端结构体）。
- 所有 JSON 元数据通过同目录临时文件 + `os.Rename` 原子替换；`NewEngine` 启动时重新加载 `uploads/*/session.json` 与 `metadata/*.json`，因此重启后可继续缺失分块（缺 `session.json` 的中断创建目录被忽略）。
- 会话状态收敛为契约 4 值：`active|completed|aborted|expired`；`maxBytes` 固定为 `5,000,000,000`；`chunkSize` 默认 8 MiB、允许 1 MiB..16 MiB；`expiresAt` 默认 24 h 可配置；分块索引硬限制 `0..596`（最多 597 块）。

### 3. 分块写入、幂等与并发

- `WriteChunk` 在每会话互斥锁下执行；不同会话/下载互不阻塞。每次操作重新调用注入的 `Authorize` 回调（创建、每个分块、查询、完成、中止、下载、删除）。
- 使用固定 32 KiB 缓冲区边读边写临时 `<index>.part` 并增量 SHA-256；单块读取上限受 `min(chunkSize, 剩余总量, 5 GB 上限)` 约束，绝不整体读入内存。校验通过后 `Rename` 为 `.chunk`，再原子重写 `session.json`；任一步失败回滚内存状态并清理临时文件。
- 重复块：与已记录摘要一致则幂等成功且不重复计数；不一致返回 `conflict`。允许乱序块。已知 `totalBytes` 时严格校验每块期望长度；未知时只允许最后一块短于 `chunkSize`，且 `totalBytes` 在客户端于创建时声明为 null 的情况下保持 null，完成阶段必须显式提供。
- 5 GB 封印在写入阶段即生效：未知总数且 `chunkSize` 较大（如 16 MiB）时，接近上限的分块可写长度被截断到剩余额度；超出即 `payload_too_large`，磁盘上不会接受超过 5,000,000,000 字节的数据。
- 创建时若已知总数需满足 `ceil(totalBytes/chunkSize) ≤ 597`，否则 `payload_too_large`。

### 4. 完成与原子提交

- `Complete` 重新鉴权并复核配额（`AdditionalBytes=0` 的复核调用），校验 `totalBytes ≤ 5,000,000,000`、`uploadedBytes == totalBytes`、分块索引从 0 连续且长度与总数一致，并将分块按索引顺序流式拼接到会话目录内的 `assemble.tmp`，同时增量计算全文件 SHA-256；内存占用恒定。
- 摘要匹配后 `os.Rename(assemble.tmp, objects/<attachmentId>)` 原子落位，随后原子写附件元数据与会话完成状态；若元数据/会话持久化失败则尽力回滚对象与元数据并保持会话 `active`，分块保留可重试。同一会话重复完成且参数一致时幂等返回原结果，参数不同返回 `conflict`。
- 提交后删除临时分块，但保留会话完成状态与分块记录以便续查与幂等重试。
- 崩溃窗口说明：进程若恰在对象重命名与元数据/会话持久化之间崩溃，可能留下孤儿对象或未反映提交的会话；由启动时的 `Engine.Reconcile` 对账处理（见 §10），不作周期性全盘 fsck。

### 5. 配额、过期与删除

- `QuotaChecker` 在创建（预留已知 `totalBytes`，未知时按 5,000,000,000 最坏情况预留）与完成（复核）时调用，任何拒绝映射为 `quota_exceeded`；`OnQuotaRelease` 在以下情形同步通知：中止/过期释放全部预留、删除附件释放已提交字节、未知总数会话完成后把最坏预留缩减为实际提交大小（`completed`），以及启动对账墓碑化缺失对象的附件（`deleted`）或删除未被已完成会话引用的孤儿附件（`reconciled`，见 §10）。
- `Abort`（幂等）与惰性/扫描过期（`CleanupExpired`）删除临时分块、清空分块记录与已上传字节、持久化终态并释放配额。完成态不因 TTL 转为过期。
- `DeleteAttachment` 鉴权后删除对象、持久化 `deletedAt` 并释放配额；之后下载/删除均返回 `not_found`。

### 6. 下载与 Range

- `OpenDownload` 每次重新鉴权；返回 `Download{Attachment, Status, Offset, Length, ContentType, ETag, AcceptRanges, ContentDisposition, ContentLength, ContentRange, Body}` 与 `ApplyHeaders`。`Body` 始终是 `*os.File` 上的流式 `io.SectionReader`，无 Range 时也不预读文件。
- `ParseRange` 仅接受单段 `bytes` 范围：`start-end`、`start-`、`-suffix`；末端越界截断；起点越界、反向、`-0`、空值、非 `bytes` 单位、多段（含多个 Range 头以逗号合并）与空文件上的任何 Range 均返回 `range_not_satisfiable`（HTTP 416）。
- `ETag` 为带引号的全文件 SHA-256；`Content-Disposition` 使用 `attachment; filename="<ASCII 回退名>"; filename*=UTF-8''<RFC 5987 编码显示名>`。

### 7. 文件名与 MIME 安全

- `SanitizeFilename` 拒绝空/空白、首尾空白、结尾点、`.`/`..`、任意 `..` 序列、`/`、`\`、盘符与 `:`、Windows 禁用字符 `<>:"\|?*`、控制字符与 DEL、Windows 保留设备名（`CON/PRN/AUX/NUL/COM0-9/LPT0-9/CONIN$/CONOUT$`，含扩展名形式且不区分大小写）、非法 UTF-8 与超过 255 字符；不做局部改写。
- 返回 `SafeFilename{DisplayName, StorageName}`：`DisplayName` 为原样显示名；`StorageName` 仅为 ASCII 回退名，用于 `Content-Disposition` 与日志。实际对象路径只由服务端生成的 UUIDv7 `attachmentId` 决定，从不使用用户文件名。
- `DefaultMIMEValidator` 保留旧版白名单并校验规范小写 MIME 与扩展名一致：JPEG、PNG、WebP、GIF、PDF、`text/plain`（`.txt/.text/.log/.csv/.md`）、ZIP、旧版 Word/Excel/PowerPoint、DOCX/XLSX/PPTX、MP3、MP4。通过 `Config.MIME` 可注入更严格策略，默认不缩减格式。
- `DefaultContentValidator`（`Config.Content` 可替换）执行旧版二进制文件签名校验：JPEG `FF D8 FF`；PNG 8 字节魔数；WebP `RIFF....WEBP`；GIF `GIF87a`/`GIF89a`；PDF `%PDF-`；ZIP `PK 03 04`/`PK 05 06`/`PK 07 08`；OOXML 要求非空 ZIP 本地文件头 `PK 03 04`；旧版 Word/Excel/PowerPoint 要求 OLE 复合文档 `D0 CF 11 E0 A1 B1 1A E1`；MP3 `ID3` 或合法 MPEG 帧同步（保留版本/层位拒绝）；MP4 要求 `ftyp` 盒且盒大小合法；`text/plain` 仅按 MIME/扩展名接受。仅读取前 16 字节探测前缀，在写入块 0 时立即拒绝（`unsupported_media_type`/HTTP 415，不改变会话进度）并在完成时重新校验（含 0 字节二进制上传拒绝），因此旧会话或乱序写入也无法绕过。错误消息只包含 MIME 类型，不包含文件字节。

### 8. 带宽限制（`internal/bandwidth` + `internal/hostdata`）

- `bandwidth.Limiter` 为按字节计费的令牌桶：并发安全、`Wait(ctx, n)` 在令牌不足时等待且可被上下文取消；桶容量为 `min(BytesPerSecond, 64 MiB)`（初始满桶，即至多突发一秒流量或 64 MiB），超过容量的请求按桶容量分段等待；`BytesPerSecond == 0` 返回 `nil` 限制器表示不限速，负值在配置与 `NewHandler` 两处拒绝。
- `hostdata.Config.UploadBytesPerSecond` / `DownloadBytesPerSecond` 分别创建独立的令牌桶，由该主机的所有并发分块 PUT 与所有并发附件 GET 共享；`ZFVOICE_DATA_UPLOAD_BPS` / `ZFVOICE_DATA_DOWNLOAD_BPS` 经 `config.Load` 解析（必须为非负十进制整数，非法值使启动失败；仅设置带宽而数据面未启用也视为配置错误）。
- 分块 PUT 将请求体包在 `bandwidth.Reader` 中再交给引擎（32 KiB 粒度读取，等待到令牌后把字节交给引擎写盘）；下载在写出 `Content-Length`/状态行后将响应体包在 `bandwidth.Reader` 中流式复制到响应。两处都不缓存整块或整文件，等待期间持有一个 32 KiB 缓冲，超出带宽表现为背压/节流而非 429。客户端断开或请求取消时等待立即返回上下文错误：上传分块被丢弃且会话进度不变，下载停止写出。JSON 控制请求不经过带宽整形。
- 确定性测试：`bandwidth` 包用假时钟/假休眠验证初始突发、跨桶容量拆分、令牌上限、取消、时钟回拨与并发不超额；`hostdata` 用假时钟 + 注入 `BandwidthWait` 验证 1 MiB/256 KiB 上传与 1.25 MiB 下载的精确等待次数与总时长、跨请求共享令牌桶、上传/下载桶独立、取消后会话不变与下载只输出已付费前缀。
- 请求级限流见 §9（与带宽整形相互独立，429 先于带宽等待判定）。

### 9. 请求级速率限制（`internal/ratelimit` + `internal/hostdata`）

- `ratelimit.Limiter` 为固定窗口内存计数桶：可注入时钟、窗口与上限，键空间有界（默认 10000，满时按插入顺序淘汰最旧桶），`Check(keys...)` 一次加锁原子地对所有维度计数并返回最紧桶的 `Allowed/Limit/Remaining/ResetUnix/RetryAfterSeconds`；被拒请求仍计入全部维度，避免切换维度绕过；窗口从 Unix 纪元对齐向下取整，跨窗口自动重置，时钟回拨视为新窗口，4096/10000 级并发下不超额（`server/internal/ratelimit/ratelimit_test.go`）。
- 上传（创建/查询/写块/完成/中止）与下载/删除两个方向各有三个独立桶：服务器、频道、用户。上传维度取自 upload token 的 `serverId/channelId/userId`；下载维度取自 `AttachmentPolicy` 返回的 `AccessRequest`（`serverId` 为空时回退主机绑定 `serverID`，`channelId`/`uploaderId` 非空时分别启用对应维度）。
- `hostdata.Config` 新增六个字段 `UploadServer/Channel/UserRequestsPerMinute` 与 `DownloadServer/Channel/UserRequestsPerMinute`；`ZFVOICE_DATA_{UPLOAD,DOWNLOAD}_{SERVER,CHANNEL,USER}_REQUESTS_PER_MINUTE` 经 `config.Load` 解析（非负整数，非法/负值启动失败，仅设限流而数据面未启用也视为配置错误）。数据面启用且变量未设置时应用分层默认值：上传 `6000/2400/1200`，下载 `3000/1200/600`；显式 `0` 关闭该维度。
- 判定顺序：路由/方法（405）→ 路径 UUID 校验 → 鉴权（upload token / `AttachmentPolicy`）→ 限流（429）→ 幂等键/会话归属/读请求体/带宽整形/引擎。429 使用统一错误信封（`code: rate_limited`，消息 `Rate limit exceeded`）与 `Retry-After`（整数秒，向上取整且至少 1），不读取请求体、不写幂等缓存、不推进会话、不触发 `BandwidthWait`。
- `X-RateLimit-Limit/Remaining/Reset`（Unix 秒）出现在**所有**响应上：未经过限流桶的响应（未认证/鉴权失败、协议版本不支持、未知路由、405、非法路径、未启用维度）返回 `0/0/0` 哨兵且不消耗额度；已认证请求上报生效桶中最紧的一组值（拒绝优先，再取更大 `RetryAfter`、更小 `Remaining/Limit`、更大 `Reset`）；非 429 响应不携带 `Retry-After`；直接调用 `writeHTTPError` 的测试/内部错误路径同样补齐哨兵头。
- 未验证：计数为进程内内存状态，不跨重启/多实例共享，未做真实网络压测（并发与精确 `Retry-After` 由注入时钟的单元测试验证）。

### 10. 启动存储对账（`filetransfer.Engine.Reconcile`）

- `Reconcile(ctx) (ReconcileReport, error)` 遍历数据卷并修复崩溃残留；`host.Run` 在创建引擎后、绑定任何监听前调用一次，把非空报告与错误以结构化日志记录（错误只告警，不掩盖失败，也不阻止其余附件继续可访问）。方法要求调用时没有并发的写操作（仅启动期），单条失败继续处理并返回合并错误，重复执行幂等且一致存储返回空报告。
- 清理动作与对应报告字段：
  - 无 `session.json` 的 `uploads/<id>` 目录 → 删除整个目录（`StrayUploadDirsRemoved`）；
  - `.part`、`assemble.tmp`、`session.json.tmp`、`metadata/*.json.tmp`、活跃会话中未记录的分块文件（含崩溃在重命名与 `session.json` 落盘之间的文件）以及终态（completed/aborted/expired）会话残留的临时文件 → 删除（`TempFilesRemoved`）；活跃会话已记录且大小一致的分块保留；
  - 无元数据记录的 `objects/<uuid>` → 删除（`OrphanObjectsRemoved`）；
  - 元数据已标记 `deletedAt` 却仍存在的对象文件 → 删除（`DeletedObjectsRemoved`）；
  - 活元数据 + 对象未被任何 `completed` 会话引用（崩溃在元数据落盘与会话完成之间）→ 对象与元数据删除，配额按 `ReleaseReasonReconciled`（`"reconciled"`）释放（`OrphanAttachmentsRemoved`、`QuotaBytesReleased`）；
  - 活元数据但对象缺失（删除对象后崩溃于墓碑落盘前，或外部丢失）→ 写入删除墓碑并持久化，配额按 `ReleaseReasonDeleted` 释放（`MetadataMarkedDeleted`、`QuotaBytesReleased`）；
  - `objects/` 中非 UUID 文件、`uploads/` 根下散落文件、`metadata/` 中非 `.json(.tmp)` 文件不属于存储布局，保守忽略不删除。
- 只报告不自动修改的不一致项：活跃会话记录的分块文件缺失或大小不符（`InconsistentSessions`，保留现场，完成会失败直到人工处理）；已完成会话引用的活附件对象不是普通文件或大小与元数据不符（`InconsistentAttachments`）。对账不会把损坏会话重置为可续传，也不会丢弃仍被记录的分块文件。
- 对账只作用于本机数据卷，不访问 Worker/D1；不取代运行期每 10 分钟的 `CleanupExpired`。运行期崩溃残留要等下次启动对账清理（暂无周期性孤儿对账）。

### 11. 下载与删除授权令牌（Worker 签发 + 主机本地验签）

- 冻结契约声明 `GET /v1/host/attachments/{attachmentId}` 为 `authenticated-or-download-token`、`DELETE` 为 `uploader-or-admin`，但未规定令牌线格式；本仓库在不修改冻结契约的前提下，由 Worker 与 Go 主机共享 `UPLOAD_TOKEN_SECRET` 定义内部格式：
  - Worker `GET /v1/attachments/{attachmentId}` 每次先重新校验会话、服务器成员与频道访问（含私有频道），通过后用共享密钥签发 300 秒 TTL 的 `zfvoice-download-v1` 令牌并追加到 `Attachment.downloadUrl` 的 `download_token` 查询参数。令牌编码与上传令牌一致：`base64url(JSON payload) "." base64url(HMAC-SHA256(secret, payloadPart))`；payload 字段固定为 `typ, attachmentId, serverId, channelId, uploaderId, userId, iat, exp, jti`（`uploaderId` 为附件上传者，`userId` 为本次请求者，`jti` 为 UUIDv7）。缺少密钥时该路由返回 503 `service_unavailable`（fail closed），不输出不可用 URL。
  - 同一路由在请求者为附件上传者、或为服务器 `owner`/`admin` 成员时，额外通过响应头 `X-Attachment-Delete-Token` 返回 `typ = zfvoice-delete-v1` 删除令牌（同一 payload 结构，独立 `jti`，TTL 300 秒）；普通成员及非成员不获得删除令牌。删除令牌不进 `downloadUrl`，避免可分享下载链接携带删除权限；`userId` 为实际执行删除的账号（上传者本人或管理员）。
  - 主机默认装配 `hostdata.DownloadTokenPolicy`（`host.Run` 在未注入 `Options.AttachmentPolicy` 时创建；显式注入自定义策略仍可覆盖）：先常量时间校验 HMAC 再解析 payload（`DisallowUnknownFields` + 拒绝尾随 JSON），严格校验 `typ`、六个 UUIDv7 字段、`exp/iat`（`exp` 严格过期，`iat` 容忍 30 秒时钟偏移，TTL 上限 900 秒）、`serverId` 等于本机绑定服务器、`attachmentId` 等于请求路径，并要求令牌类型与操作匹配（下载只认 `zfvoice-download-v1`，删除只认 `zfvoice-delete-v1`，类型不匹配 403）。成功返回 `AccessRequest{Operation, AttachmentID, ServerID, ChannelID, UploaderID: userId}`，供下载/删除限流维度使用。
  - 凭据入口：下载可经 `?download_token=<token>` 或 `Authorization: Bearer <token>`（两者同时出现返回 400 `bad_request`；重复/空查询参数返回 400；空白/超长返回 401）；删除只接受 `Authorization: Bearer <delete token>`，`download_token` 查询参数出现在 DELETE 上返回 400 `bad_request`。缺少凭据 401 `unauthorized`，签名/格式/typ/字段非法 401 `unauthorized`，过期 401 `expired`，跨服务器/跨附件/令牌类型与操作不匹配（包括用下载令牌 DELETE、用删除令牌 GET）返回 403 `forbidden`。删除令牌只授权一次 DELETE 其绑定的附件；删除后下载与重复删除均返回 404 `not_found`。
  - 语义边界：成员/封禁/可见性变更在下一次元数据请求时生效，已签发令牌最多再存活 300 秒；没有逐令牌撤销列表（依赖短 TTL 与密钥轮换）；删除权限由 Worker 在签发时按成员角色判定，角色降级后最多在 TTL 内仍可删除。下载令牌位于 URL 查询参数，部署侧应避免在访问日志/第三方 Referer 中记录完整 `downloadUrl`；删除令牌只在响应头（且不在 CORS 暴露列表），不进入 URL。主机验签与限流均为本地操作，不回调控制平面。
- Flutter 下载：`AttachmentController.preview` 在重新获取附件元数据后，优先使用 `Attachment.downloadUrl` 中的 `download_token` 作为 `HostDataClient` 下载凭据，地址未携带令牌时回退会话令牌；下载地址缺失或形状不符时显示明确错误。`HostDataClient.downloadAttachment` 仍只发送 `Authorization: Bearer`（主机两种入口等价）。
- Flutter 删除：`sendJsonRequest`/`ApiCaller` 支持可选的 `onHeaders` 回调（小写键响应头，在判断状态码前调用）；`AttachmentsApi.getAttachmentAccess` 读取 `GET /v1/attachments/{id}` 的 `X-Attachment-Delete-Token`（头部名大小写不敏感，去除首尾空白；缺失、为空、超过 4096 字符或含空白/控制字符时按 null fail closed），`getAttachment` 保持只返回契约内 `Attachment`。`HostDataClient.deleteAttachment` 新增可选 `deleteToken` 覆盖默认凭据，本地拒绝含空白/控制字符或超长的令牌（`validation_error`，不发请求），只经 `Authorization: Bearer` 提交、不使用 `?download_token=`。`AttachmentController.delete` 先取元数据与删除令牌：下载地址缺失/形状不符返回 403 `forbidden`（不访问主机）；无删除令牌（非上传者且非 `owner`/`admin`，或响应头畸形）返回 403 `forbidden`「当前账号无权删除该附件」且不访问主机；有令牌时直连主机 `DELETE /v1/host/attachments/{id}`，204 后记录 `lastDeletedAttachmentId` 并清空预览状态，主机错误信封原样映射；频道页新增「删除附件」按钮。删除令牌不进入 `ResponseMeta`/日志/URL。

### 12. 创建/完成幂等响应的跨重启持久化（`hostdata.IdempotencyCache`）

- `IdempotencyCache` 以 `sha256(scope, serverId, token jti, resource, Idempotency-Key)` 作为内存索引键与磁盘文件名，原始缓存键（含上传令牌 `jti` 与 `Idempotency-Key`）不落盘；并发同键同体请求仍合并为一次执行，同键异体返回 `idempotency_conflict`。
- 当 `hostdata.Config.IdempotencyDir` 非空（`host.Run` 自动传入 `<ZFVOICE_DATA_ROOT>/idempotency/`；该目录不属于 `filetransfer` 存储布局，启动对账不触碰）时，`finish` 在唤醒等待者之前把成功响应写成 `0600` JSON 记录：`version/keyHash/requestHash/status/body(base64)/expiresAt`。写入经同目录临时文件 `.tmp-*`、`fsync` 与 `os.Rename` 原子替换；失败只降级为进程内重放，不影响在线响应；pending 执行不落盘，失败执行不写记录。
- 打开时（`OpenPersistentIdempotencyCache`）创建 `0700` 目录并加载未过期记录：过期或 `keyHash` 与文件名不符的记录删除；损坏 JSON、未知字段、超长（>128 KiB）、非 2xx、空 `expiresAt` 或请求体哈希非 64 位十六进制的记录忽略；`*.json` 之外的未知文件保留不动，`.tmp-*` 残留清除。加载后超过 `MaxIdempotencyEntries` 时按最接近过期优先淘汰并删除文件；运行期淘汰/过期同样删除对应文件。
- 语义边界：持久化记录仅本机单实例可重放，不跨主机/多实例共享；记录 TTL 为写入时的 `IdempotencyTTL`（默认 24 小时，与进程内一致）；缓存键包含上传令牌 `jti`，因此必须使用同一令牌（未重新签发）才会重放，新令牌会重新执行；重放出的创建/完成响应可能指向已过期或已中止的上传会话（与进程内缓存语义相同，客户端应以会话查询结果为准）。

## 验证证据

- 命令（工作目录 `server/`，Go 1.23.12 windows/amd64）：
  - `gofmt -l internal/filetransfer` → 空；
  - `go vet ./internal/filetransfer` → 通过；
  - `go test -count=1 ./internal/filetransfer` → `ok`（约 5 s）；
  - `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...` → 全部包 `ok`（该既有失败用例按任务说明跳过，未修改）。
- 请求级限流验证（同工作目录与 Go 版本，新增部分）：
  - `gofmt -l internal/ratelimit internal/hostdata internal/config internal/host` → 空；
  - `go vet ./...` → 通过；
  - `go test -count=1 ./internal/ratelimit ./internal/hostdata ./internal/config ./internal/host` → 全部 `ok`（ratelimit 约 0.06 s、hostdata 约 3.6 s、config 约 0.6 s、host 约 1.0 s）；
  - `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...` → 全部 17 包 `ok`；
  - 未运行 `go test -race`（本机无 gcc）。
- 验证覆盖（限流新增）：固定窗口/对齐/时钟回拨/`Retry-After` 向上取整（注入时钟）、多键原子与最紧桶、键独立、桶上限淘汰、100/500 并发不超额；`hostdata` 覆盖五个上传端点与下载/删除端点 429、未读请求体/不改会话状态/不写幂等缓存、上传与下载独立、三维度独立与跨频道/用户隔离、下载维度取自策略并可回退主机 `serverID`、窗口重置恢复、鉴权失败与 405/非法路径/未启用维度返回 `0/0/0` 且不消耗额度、200/206/416/400/413 响应头、40 并发仅放行剩余额度、429 优先于带宽整形（不增加 `BandwidthWait`）、六个配置变量的默认值/显式 0/非法与非数据面拒绝。
- 单元测试覆盖：0 字节（已知/未知总数）；恰好 `chunkSize` 与 `chunkSize+1`；5 GB 超限创建/完成、5 GB 恰好可创建、597 块边界、索引 596 接收/597 拒绝、16 MiB 分块下未知总数接近 5 GB 的写入封印（均不实际写入 5 GB）；重复块幂等与冲突；乱序块；未知总数由最后一块推断且完成必须显式提供总数；摘要不匹配重试；断点续传与重开 store（含完成态/中止态/过期态持久化与损坏状态拒绝）；模拟磁盘写失败（临时文件/重命名/会话持久化/暂存文件/附件元数据/会话提交后回滚）；权限撤销覆盖全部操作且不产生状态变更；配额预留/超限/完成复核/释放/未知总数完成缩减；并发同会话、多会话、重复块与同索引冲突；过期惰性转换与扫描清理；Range 各类单段边界与非法/多段/越界；文件名路径穿越/保留名/控制字符；MIME 白名单与扩展名不匹配拒绝；全部白名单二进制/文本类型的正反签名样例、MP3/MP4 边界、块 0 立即拒绝且不改变会话、乱序先写块 1、短文件与 0 字节二进制拒绝、重启后完成时复查旧会话、自定义 `ContentValidator` 注入；hostdata 测试覆盖 PUT 返回 415 统一错误信封且不泄露内容、会话不前进、随后合法块可完成，以及 0 字节二进制完成拒绝。
- 启动对账验证（新增部分）：`go test -count=1 -run 'TestReconcile' ./internal/filetransfer` 与 `go test -count=1 ./internal/filetransfer ./internal/host` 全部 `ok`（`reconcile_test.go` 覆盖残留上传目录与各类临时文件清理后会话仍可续传完成、终态会话清理、孤儿对象与已删除元数据残留对象清理、对象缺失时写墓碑并释放配额、未被已完成会话引用的孤儿附件删除并释放 `reconciled` 配额、分块缺失/大小不符与对象大小不一致仅报告且保留现场、一致存储空报告且忽略未知条目、取消上下文、二次对账幂等；`host/dataplane_test.go` 验证 `Run` 在监听前完成对账）。
- 流式内存证明：16 MiB 文件（16×1 MiB 分块）上传+提交、打开下载与流式读取期间 `runtime.ReadMemStats` 的 `HeapAlloc` 增量约数 KB（测试阈值 6 MiB，远小于 16 MiB 文件）；同时断言引擎向源 `io.Reader` 请求的最大缓冲区不超过 32 KiB 固定拷贝缓冲区。
- 下载/删除令牌验证（新增部分）：
  - `go test -count=1 -run 'TestNewDownloadTokenPolicy|TestDownloadToken|TestDeleteToken' ./internal/hostdata` → `ok`；`go test -count=1 -run 'TestRunInstallsDefaultDownloadTokenPolicy' ./internal/host` → `ok`；全量 `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...` → 全部包 `ok`。
  - 覆盖面：策略构造拒绝空密钥与非 UUIDv7 `serverId`、nil 策略 fail closed；验签矩阵覆盖合法下载令牌（Bearer 大小写与首尾空白）、过期 `expired`、`iat` 30 秒偏移边界、`typ`/未知字段/尾随 JSON/篡改或填充签名/超大 payload/TTL 上限、跨 `serverId`、跨附件、用下载令牌 DELETE 全部拒绝；HTTP 集成覆盖 `download_token` 查询参数与 `Authorization: Bearer` 两种入口、同时提供返回 400、重复/空/空白参数拒绝、无凭据 401、跨服务器/跨附件 403、过期 401 `expired`、错误密钥 401，以及下载限流用户维度取自令牌 `userId` 且不同用户互不影响；删除令牌集成覆盖 `X-Attachment-Delete-Token` 删除令牌经 Bearer 只授权一次 DELETE（204→后续 GET/重复 DELETE 404）、删除令牌不能下载（查询参数与 Bearer 均 403）、下载令牌 Bearer DELETE 403、`download_token` 查询参数用于 DELETE 返回 400、过期/跨服务器/跨附件/错误密钥删除令牌均拒绝且附件仍可下载；主机 `host.Run` 未注入 `AttachmentPolicy` 时用 Worker 编码的上传/下载/删除令牌完成端到端创建→PUT→完成→Range 206→Bearer 200→401/过期/错误密钥→下载令牌 DELETE 400/403→删除令牌 DELETE 204→GET 404→重复 DELETE 404。
  - Worker：`node --test`（`control-plane/worker`）→ 184/184 通过（`uploads.test.js` 新增下载令牌结构/签名/用户绑定/缺少密钥 503 用例，以及删除令牌仅签发给上传者或 `owner`/`admin`、普通成员无响应头、软删除附件 404 且不泄露令牌、令牌不进 `downloadUrl` 等用例）；`node --test docs/contracts` → 8/8 通过。
  - Flutter（删除流程新增，Flutter 3.24.5 / Dart 3.5.4）：`flutter analyze` → No issues found；`flutter test` → 192/192 通过（其中删除流程新增 9 项：`getAttachmentAccess` 读取响应头删除令牌且 `getAttachment` 不变、普通成员无头/空白/含空白/控制字符/超长按无权限处理、`parseAttachmentDeleteToken` 大小写与边界、失败响应不产生访问对象、`HostDataClient.deleteAttachment` 显式令牌覆盖默认凭据与非法令牌本地拒绝、控制器删除成功并清理预览状态/无删除令牌 403 不访问主机/下载地址形状不符/主机 404 如实返回）。
  - 未验证：真实 Worker→主机→Flutter 跨进程联调与真实网络下载/删除未做；未在真机/模拟器运行删除界面；令牌无逐令牌撤销（仅短 TTL 与密钥轮换）；未运行 `go test -race`（本机无 gcc）。
- 幂等响应持久化验证（新增部分）：
  - `gofmt -l internal/hostdata internal/host internal/filetransfer internal/config internal/ratelimit` → 空；`go vet ./...` → 通过；`go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...` → 16 个包全部 `ok`（hostdata 约 4.3 s、host 约 1.2 s）；未运行 `go test -race`（本机无 gcc）。
  - `hostdata/idempotency_store_test.go` 覆盖：创建响应跨处理器重启重放（`Idempotency-Replayed: true`、响应体与会话 ID 相同、同键异体仍 409、新键新建会话、无残留 `.tmp-*`）、完成响应跨重启重放与冲突、记录 TTL（1 分钟）过期后打开即删除文件并重新执行、损坏/未知字段/超长/键哈希不符/未知文件/残留临时文件共存时仍正常加载且只删除键哈希不符记录与临时文件、条数上限在写盘与重新打开时均淘汰并删文件、记录文件不含原始 `Idempotency-Key`/`jti`/上传令牌/共享密钥且仅含 `keyHash`、非 Windows 平台权限 `0600` 且文件名为 `sha256(缓存键)`、`IdempotencyDir` 指向普通文件时 `NewHandler` 失败而显式 `Idempotency` 缓存优先、写盘失败后仍在内存重放并释放等待者且失败执行不落盘；`host/dataplane_test.go` 的 `TestRunReplaysIdempotentCreateAcrossRestart` 启动两个真实主机进程（同一数据卷、不同监听地址）验证创建跨进程重启重放与冲突。
  - 未验证：多机共享数据卷的跨实例幂等共享未实现；重启后重放指向已过期/已中止会话时的客户端处理未做真实联调；写盘与并发淘汰的极端交错未做压力/模糊测试。

## 已知限制与未完成项

- **HTTP 路由边界**：`server/internal/hostdata` 与 `server/internal/host` 已实现 `/v1/host/*` 数据面路由（Bearer upload token、统一错误信封、416 `Content-Range: bytes */size`、幂等与过期清理）；带宽整形见 §8，按维度请求级限流、`X-RateLimit-*` 响应头与 429 `rate_limited` + `Retry-After` 见 §9，启动存储对账见 §10，下载/删除授权令牌见 §11，创建/完成幂等响应的跨重启持久化见 §12。
- **删除令牌仅覆盖内置策略路径**：Worker 仅在元数据读取响应头向附件上传者或服务器 `owner`/`admin` 签发 300 秒删除令牌，主机只接受 Bearer 删除令牌；Flutter 已接入 `X-Attachment-Delete-Token` 读取与删除调用（无令牌时本地 403 且不访问主机），若部署把主机 `AttachmentPolicy` 替换为接受会话令牌的自定义策略，删除令牌缺失时客户端仍会以 403 拒绝。角色降级/成员移除后已签发删除令牌最多在 TTL 内仍有效。Flutter 仍无完整下载界面（仅前 1 KB Range 预览）。
- **令牌为 bearer 凭据**：300 秒 TTL，无逐令牌撤销列表；成员/封禁变更最多在 TTL 内继续有效，密钥轮换同时废止所有上传、下载与删除令牌；下载令牌位于 URL 查询参数，部署侧需避免日志/Referer 泄露完整 `downloadUrl`。
- **未实测真实 5 GB 传输**：上限、块数、写入封印与完成阶段均以边界逻辑与拒绝路径验证，未在真实磁盘/网络写入 5 GB；真实带宽与并发最优分块大小仍待验证（E-02 契约中标注为工程参数待验证）。
- **未实现**多段 Range、S3 兼容后端、运行期周期性孤儿对账（仅启动时对账；不一致条目仅报告不自动修复）、跨重启/跨实例共享的请求限流计数、跨实例共享的幂等响应（幂等记录只在本机数据卷内跨重启有效）。
- 请求级限流与带宽整形均为进程内实现，未在真实网络环境做压力/吞吐验收。
- 二进制签名校验仅覆盖魔数/前缀，不解析 OOXML 包结构或 MP4 内部盒，不替代病毒扫描或更深层格式校验。
- 本机无 gcc，未运行 `go test -race`；并发正确性由每会话互斥锁、原子重命名与并发测试验证。
