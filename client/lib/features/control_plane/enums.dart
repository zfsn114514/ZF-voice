/// 契约枚举。未知的未来枚举值统一映射到 [unknown]，不得导致解析崩溃
/// （docs/API_CONTRACT.md §1.11：客户端必须忽略未知枚举值）。
library;

T _fromWire<T extends Enum>(List<T> values, String wire, String Function(T) wireOf, T unknown) {
  for (final T value in values) {
    if (wireOf(value) == wire) {
      return value;
    }
  }
  return unknown;
}

enum AccountStatus {
  active('active'),
  suspended('suspended'),
  deleted('deleted'),
  unknown('unknown');

  const AccountStatus(this.wireValue);

  final String wireValue;

  static AccountStatus fromWire(String raw) =>
      _fromWire<AccountStatus>(values, raw, (AccountStatus v) => v.wireValue, unknown);
}

enum ServerStatus {
  online('online'),
  offline('offline'),
  unknown('unknown');

  const ServerStatus(this.wireValue);

  final String wireValue;

  static ServerStatus fromWire(String raw) =>
      _fromWire<ServerStatus>(values, raw, (ServerStatus v) => v.wireValue, unknown);
}

enum ChannelVisibility {
  public('public'),
  private('private'),
  unknown('unknown');

  const ChannelVisibility(this.wireValue);

  final String wireValue;

  static ChannelVisibility fromWire(String raw) =>
      _fromWire<ChannelVisibility>(values, raw, (ChannelVisibility v) => v.wireValue, unknown);
}

enum ServerRole {
  owner('owner'),
  admin('admin'),
  member('member'),
  guest('guest'),
  unknown('unknown');

  const ServerRole(this.wireValue);

  final String wireValue;

  static ServerRole fromWire(String raw) =>
      _fromWire<ServerRole>(values, raw, (ServerRole v) => v.wireValue, unknown);
}

enum OAuthProvider {
  google('google'),
  github('github'),
  steam('steam'),
  unknown('unknown');

  const OAuthProvider(this.wireValue);

  final String wireValue;

  static OAuthProvider fromWire(String raw) =>
      _fromWire<OAuthProvider>(values, raw, (OAuthProvider v) => v.wireValue, unknown);
}

enum LivestreamState {
  requested('requested'),
  approved('approved'),
  live('live'),
  ended('ended'),
  rejected('rejected'),
  offline('offline'),
  unknown('unknown');

  const LivestreamState(this.wireValue);

  final String wireValue;

  static LivestreamState fromWire(String raw) =>
      _fromWire<LivestreamState>(values, raw, (LivestreamState v) => v.wireValue, unknown);
}

enum LivestreamRequestStatus {
  pending('pending'),
  approved('approved'),
  rejected('rejected'),
  unknown('unknown');

  const LivestreamRequestStatus(this.wireValue);

  final String wireValue;

  static LivestreamRequestStatus fromWire(String raw) =>
      _fromWire<LivestreamRequestStatus>(
        values,
        raw,
        (LivestreamRequestStatus v) => v.wireValue,
        unknown,
      );
}

enum LivestreamReportStatus {
  pending('pending'),
  reviewed('reviewed'),
  dismissed('dismissed'),
  unknown('unknown');

  const LivestreamReportStatus(this.wireValue);

  final String wireValue;

  static LivestreamReportStatus fromWire(String raw) =>
      _fromWire<LivestreamReportStatus>(
        values,
        raw,
        (LivestreamReportStatus v) => v.wireValue,
        unknown,
      );
}

enum UploadSessionStatus {
  active('active'),
  completed('completed'),
  aborted('aborted'),
  expired('expired'),
  unknown('unknown');

  const UploadSessionStatus(this.wireValue);

  final String wireValue;

  static UploadSessionStatus fromWire(String raw) =>
      _fromWire<UploadSessionStatus>(values, raw, (UploadSessionStatus v) => v.wireValue, unknown);
}

enum ModerationAction {
  ban('ban'),
  mute('mute'),
  kick('kick'),
  unknown('unknown');

  const ModerationAction(this.wireValue);

  final String wireValue;

  static ModerationAction fromWire(String raw) =>
      _fromWire<ModerationAction>(values, raw, (ModerationAction v) => v.wireValue, unknown);
}
