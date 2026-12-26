/// 应用版本信息：更新检查与界面展示共用，避免多处硬编码。
library;

/// 当前客户端版本（与 `pubspec.yaml` 的 version 字段保持一致）。
const String kAppVersion = '0.1.0';

/// 更新来源仓库（GitHub Releases）。
const String kUpdateRepository = 'zfsn114514/ZF-voice';

/// 协议主版本；服务端与客户端主版本不一致时视为不兼容。
const int kProtocolMajorVersion = 1;