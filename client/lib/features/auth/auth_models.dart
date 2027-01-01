/// 认证域模型（spec 2.3 / 2.8）。
library;

/// 站点用户角色；guest 为临时访客。
enum AuthRole { user, admin, guest, unknown }

AuthRole _roleFromJson(Object? raw) {
  switch (raw) {
    case 'admin':
      return AuthRole.admin;
    case 'guest':
      return AuthRole.guest;
    case 'user':
      return AuthRole.user;
    default:
      return AuthRole.unknown;
  }
}

class AuthUser {
  const AuthUser({
    required this.id,
    required this.username,
    required this.displayName,
    required this.role,
    this.avatarUrl,
  });

  final String id;
  final String username;
  final String displayName;
  final AuthRole role;
  final String? avatarUrl;

  bool get isGuest => role == AuthRole.guest;

  factory AuthUser.fromJson(Map<String, Object?> json) => AuthUser(
        id: json['id']?.toString() ?? json['userId']?.toString() ?? '',
        username: json['username']?.toString() ?? '',
        displayName:
            json['displayName']?.toString() ?? json['name']?.toString() ?? '',
        role: _roleFromJson(json['role']),
        avatarUrl: json['avatarUrl']?.toString() ?? json['avatar']?.toString(),
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'username': username,
        'displayName': displayName,
        'role': role.name,
        'avatar': avatarUrl,
      };
}

/// 已建立的本地会话：令牌 + 用户。只在内存与安全存储中存在明文令牌。
///
/// [localSession] 是站点签发的「本机会话凭证」，仅用于向 127.0.0.1:7882
/// 换取 LiveKit 令牌；**只存内存、不参与序列化落盘**，退出/重启后需重新获取。
class AuthSession {
  const AuthSession({
    required this.token,
    required this.user,
    this.expiresAt,
    this.localSession,
  });

  final String token;
  final AuthUser user;
  final DateTime? expiresAt;
  final String? localSession;

  bool get isExpired {
    final DateTime? exp = expiresAt;
    if (exp == null) return false;
    return !exp.isAfter(DateTime.now().toUtc());
  }

  AuthSession copyWith({
    String? token,
    AuthUser? user,
    DateTime? expiresAt,
    String? localSession,
    bool clearLocalSession = false,
  }) =>
      AuthSession(
        token: token ?? this.token,
        user: user ?? this.user,
        expiresAt: expiresAt ?? this.expiresAt,
        localSession: clearLocalSession ? null : (localSession ?? this.localSession),
      );

  factory AuthSession.fromJson(Map<String, Object?> json) => AuthSession(
        token: json['token']?.toString() ?? '',
        expiresAt: json['expiresAt'] == null
            ? null
            : DateTime.tryParse(json['expiresAt']!.toString()),
        user: AuthUser.fromJson(
          (json['user'] is Map) ? json['user']! as Map<String, Object?> : const {},
        ),
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'token': token,
        'expiresAt': expiresAt?.toIso8601String(),
        'user': user.toJson(),
      };
}
